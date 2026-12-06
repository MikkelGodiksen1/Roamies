#!/usr/bin/env bash
# Sync the fork with upstream: fast-forward the default branch, push it, merge it into custom.
# Never force-pushes. Stops on anything that is not a clean fast-forward or a clean merge.
set -euo pipefail

UPSTREAM_REMOTE="upstream"
ORIGIN_REMOTE="origin"
CUSTOM_BRANCH="custom"

die() { echo "STOP: $*" >&2; exit 1; }

cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1 || die "remote '$UPSTREAM_REMOTE' is missing."
git remote get-url "$ORIGIN_REMOTE" >/dev/null 2>&1 || die "remote '$ORIGIN_REMOTE' is missing."
git show-ref --verify --quiet "refs/heads/$CUSTOM_BRANCH" || die "branch '$CUSTOM_BRANCH' does not exist."

if [ -n "$(git status --porcelain)" ]; then
  die "the working tree has uncommitted changes. Commit or stash them, then run this again."
fi
if [ -f "$(git rev-parse --git-dir)/MERGE_HEAD" ]; then
  die "a merge is already in progress. Finish it (git commit) or drop it (git merge --abort) first."
fi

echo "==> Fetching $UPSTREAM_REMOTE"
git fetch --prune "$UPSTREAM_REMOTE"

DEFAULT_BRANCH="$(git symbolic-ref --quiet --short "refs/remotes/$UPSTREAM_REMOTE/HEAD" 2>/dev/null | sed "s|^$UPSTREAM_REMOTE/||")" || true
if [ -z "${DEFAULT_BRANCH:-}" ]; then
  git remote set-head "$UPSTREAM_REMOTE" --auto >/dev/null
  DEFAULT_BRANCH="$(git symbolic-ref --short "refs/remotes/$UPSTREAM_REMOTE/HEAD" | sed "s|^$UPSTREAM_REMOTE/||")"
fi
[ "$DEFAULT_BRANCH" != "$CUSTOM_BRANCH" ] || die "default branch and custom branch are the same ('$CUSTOM_BRANCH')."

# Work from custom so the default branch can be moved without checking it out.
git switch --quiet "$CUSTOM_BRANCH"

echo "==> Fast-forwarding $DEFAULT_BRANCH to $UPSTREAM_REMOTE/$DEFAULT_BRANCH"
# Without a leading '+', git refuses this update unless it is a fast-forward.
if ! git fetch . "refs/remotes/$UPSTREAM_REMOTE/$DEFAULT_BRANCH:refs/heads/$DEFAULT_BRANCH"; then
  die "'$DEFAULT_BRANCH' has commits that are not in $UPSTREAM_REMOTE/$DEFAULT_BRANCH, so it cannot fast-forward. It should be a pure mirror: move those commits to '$CUSTOM_BRANCH' and reset '$DEFAULT_BRANCH' by hand."
fi

echo "==> Pushing $DEFAULT_BRANCH to $ORIGIN_REMOTE (no force)"
if ! git push "$ORIGIN_REMOTE" "refs/heads/$DEFAULT_BRANCH:refs/heads/$DEFAULT_BRANCH"; then
  die "push of '$DEFAULT_BRANCH' to $ORIGIN_REMOTE was rejected. Nothing was force-pushed; check $ORIGIN_REMOTE/$DEFAULT_BRANCH."
fi

echo "==> Merging $DEFAULT_BRANCH into $CUSTOM_BRANCH"
if ! git merge --no-edit "$DEFAULT_BRANCH"; then
  echo >&2
  echo "STOP: merge conflicts between '$DEFAULT_BRANCH' and '$CUSTOM_BRANCH'." >&2
  echo "Conflicted files:" >&2
  git diff --name-only --diff-filter=U | sed 's/^/  /' >&2
  echo "Fix them, then: git add <files> && git commit && git push $ORIGIN_REMOTE $CUSTOM_BRANCH" >&2
  echo "Or undo the merge: git merge --abort" >&2
  exit 2
fi

echo "==> Done. $DEFAULT_BRANCH mirrors $UPSTREAM_REMOTE; $CUSTOM_BRANCH contains it."
if [ -n "$(git rev-list "$ORIGIN_REMOTE/$CUSTOM_BRANCH..$CUSTOM_BRANCH" 2>/dev/null)" ]; then
  echo "    $CUSTOM_BRANCH has unpushed commits: git push $ORIGIN_REMOTE $CUSTOM_BRANCH"
fi
