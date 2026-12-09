// arrange_screen: coordinate conversion, the screen under the mouse, the layout, the read-back check, and the whole
// run against a fake hands helper (only the mouse's screen moves; a missed window gets one more pass; dry runs move nothing).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { arrangeScreen, arrangeTool, layoutRects, onScreen, pointToTopLeft, screenUnderMouse, toTopLeft, verifyRects } from '../arrange.mjs';
import { describe } from '../activity.mjs';
import { SCREEN_TOOLS } from '../agents.mjs';

// The real setup: a 1512×982 MacBook (primary) with a 3440×1440 display above it, shifted left.
const H = 982;
assert.deepEqual(toTopLeft([0, 0, 1512, 982], H), [0, 0, 1512, 982]);
assert.deepEqual(toTopLeft([-1179, 982, 3440, 1440], H), [-1179, -1440, 3440, 1440]);
assert.deepEqual(toTopLeft([0, 0, 1512, 949], H), [0, 33, 1512, 949], 'the menu bar comes off the top');
assert.deepEqual(pointToTopLeft([100, 900], H), [100, 82]);

const screens = [{ n: 1, frame: [0, 0, 1512, 982] }, { n: 2, frame: [-1179, -1440, 3440, 1440] }];
assert.equal(screenUnderMouse(screens, [700, 500]).n, 1);
assert.equal(screenUnderMouse(screens, [2000, -700]).n, 2);
assert.equal(screenUnderMouse(screens, [0, 0]).n, 1, 'the top-left corner of the primary is on it');
assert.equal(screenUnderMouse(screens, [0, -1]).n, 2, 'one point above is the big display');
assert.equal(screenUnderMouse(screens, [1600, 500]).n, 1, 'off every screen: the nearest');
assert.equal(screenUnderMouse(screens, [3000, -1500]).n, 2);

// Layouts: no overlap, inside the visible frame, 20 px margins and gutters.
const vis = [-1179, -1440, 3440, 1440];
for (const n of [1, 2, 3, 4, 5, 7]) {
  const rs = layoutRects(n, vis);
  assert.equal(rs.length, n);
  assert.ok(verifyRects(rs, rs, vis, 0).ok, `${n} windows: no overlap and inside`);
  assert.equal(Math.min(...rs.map((r) => r[0])), vis[0] + 20, `${n}: left margin`);
  assert.equal(Math.min(...rs.map((r) => r[1])), vis[1] + 20, `${n}: top margin`);
  assert.ok(Math.max(...rs.map((r) => r[0] + r[2])) <= vis[0] + vis[2] - 20, `${n}: right margin`);
  assert.ok(Math.max(...rs.map((r) => r[1] + r[3])) <= vis[1] + vis[3] - 20, `${n}: bottom margin`);
}
assert.deepEqual(layoutRects(1, vis), [[-1159, -1420, 3400, 1400]]);
assert.deepEqual(layoutRects(2, vis), [[-1159, -1420, 1690, 1400], [551, -1420, 1690, 1400]], '50/50 with a 20 px gutter');
assert.equal(new Set(layoutRects(3, vis).map((r) => r[1])).size, 1, 'three columns in one row');
assert.equal(new Set(layoutRects(4, vis).map((r) => r[1])).size, 2, '4: a 2×2 grid');
assert.equal(new Set(layoutRects(5, vis).map((r) => r[1])).size, 2, '5: 3 + 2');
assert.equal(new Set(layoutRects(7, vis).map((r) => r[1])).size, 3, '7: 3 + 3 + 1');
const two = layoutRects(2, vis);
assert.equal(two[1][0] - (two[0][0] + two[0][2]), 20);

assert.ok(onScreen({ rect: [100, -800, 600, 400] }, screens[1].frame));
assert.ok(!onScreen({ rect: [100, 100, 600, 400] }, screens[1].frame));

// verifyRects: overlap, outside and refused sizes are each caught.
{
  const want = layoutRects(2, vis);
  assert.deepEqual(verifyRects(want, want, vis), { ok: true, overlaps: [], outside: [], refused: [] });
  const wide = [[want[0][0], want[0][1], want[0][2] + 300, want[0][3]], want[1]];
  const v = verifyRects(wide, want, vis);
  assert.ok(!v.ok);
  assert.deepEqual(v.overlaps, [[0, 1]]);
  assert.deepEqual(v.refused, [0], 'an app keeping a bigger minimum size');
  assert.deepEqual(verifyRects([[vis[0] - 50, want[0][1], want[0][2], want[0][3]], want[1]], want, vis).outside, [0]);
  assert.deepEqual(verifyRects([null, want[1]], want, vis).refused, [0], 'a window that went away');
  assert.ok(verifyRects([[want[0][0] + 3, want[0][1], want[0][2], want[0][3]], want[1]], want, vis).ok, 'within 4 px is fine');
}

// The whole run with a fake helper that keeps window frames in memory.
function fakeHands({ mouse = [1000, 1800], lazy = null } = {}) {
  const wins = [
    { pid: 1, app: 'Comet', idx: 0, title: 'Docs', rect: [200, -1300, 900, 700] },
    { pid: 2, app: 'Ghostty', idx: 0, title: 'zsh', rect: [-1000, -1200, 800, 600] },
    { pid: 3, app: 'Notes', idx: 0, title: 'n', rect: [1500, -900, 700, 500] },
    { pid: 4, app: 'Mail', idx: 0, title: 'Inbox', rect: [0, 33, 1512, 949] }, // on the MacBook
  ];
  const calls = [];
  let missedOnce = false;
  const fn = async (cmd, arg) => {
    calls.push(cmd === 'ax_frames' ? [cmd, JSON.parse(arg)] : [cmd]);
    if (cmd === 'screens') return { ok: true, mouse, screens: [{ id: 0, frame: [0, 0, 1512, 982], visible: [0, 0, 1512, 949] }, { id: 1, frame: [-1179, 982, 3440, 1440], visible: [-1179, 982, 3440, 1440] }] };
    if (cmd === 'ax_windows') return { ok: true, windows: wins.map((w) => ({ ...w, rect: [...w.rect] })) };
    if (cmd === 'ax_frames') {
      return { ok: true, windows: JSON.parse(arg).map((o) => {
        const w = wins.find((x) => x.pid === o.pid && x.idx === o.idx);
        if (lazy === o.pid && !missedOnce) { missedOnce = true; return { pid: o.pid, idx: o.idx, title: o.title, rect: [...w.rect] }; }
        w.rect = [...o.rect];
        return { pid: o.pid, idx: o.idx, title: o.title, rect: [...w.rect] };
      }) };
    }
    throw new Error(`unexpected ${cmd}`);
  };
  return { fn, calls, wins };
}
{
  // Cocoa mouse (1000, 1800) is top-left (1000, -818): on the big display.
  const f = fakeHands();
  const r = await arrangeScreen({ hands: f.fn });
  assert.ok(r.ok, r.text);
  assert.equal(r.screen.n, 2);
  const sent = f.calls.filter((c) => c[0] === 'ax_frames');
  assert.equal(sent.length, 1, 'one pass when everything took');
  assert.deepEqual(sent[0][1].map((o) => o.pid), [2, 1, 3], 'only that screen, left to right');
  assert.deepEqual(f.wins.find((w) => w.pid === 4).rect, [0, 33, 1512, 949], 'the MacBook window is untouched');
  assert.ok(r.othersUnchanged);
  assert.match(r.text, /Arranged 3 windows on display 2 of 2/);
  assert.match(r.text, /Ghostty "zsh": was 800×600 at -1000,-1200, wanted 1120×1400 at -1159,-1420, now 1120×1400 at -1159,-1420 ✓/);
  assert.match(r.text, /Windows on other displays: 1, untouched/);
}
{
  const f = fakeHands({ lazy: 1 });
  const r = await arrangeScreen({ hands: f.fn });
  const sent = f.calls.filter((c) => c[0] === 'ax_frames');
  assert.equal(sent.length, 2, 'a window that missed gets one more pass');
  assert.deepEqual(sent[1][1].map((o) => o.pid), [1], 'only the one that missed');
  assert.ok(r.ok, r.text);
}
{
  const f = fakeHands({ mouse: [700, 400] });
  const before = JSON.stringify(f.wins);
  const r = await arrangeScreen({ hands: f.fn, dryRun: true });
  assert.ok(r.dryRun);
  assert.equal(r.screen.n, 1);
  assert.equal(f.calls.filter((c) => c[0] === 'ax_frames').length, 0, 'a dry run moves nothing');
  assert.equal(JSON.stringify(f.wins), before);
  assert.deepEqual(r.wanted, [[20, 53, 1472, 909]]);
}
{
  // An app that won't shrink: reported, not claimed as done.
  const f = fakeHands();
  const stubborn = async (cmd, arg) => {
    const res = await f.fn(cmd, arg);
    if (cmd === 'ax_frames') for (const w of res.windows) if (w.pid === 3) w.rect = [w.rect[0], w.rect[1], w.rect[2] + 400, w.rect[3]];
    return res;
  };
  const r = await arrangeScreen({ hands: stubborn });
  assert.ok(!r.ok);
  assert.match(r.text, /^Tried to arrange 3 windows/);
  assert.match(r.text, /Notes "n".*✗/);
}
// Off unless actions are allowed, like the other tools that change things.
{
  const t = arrangeTool({ hands: async () => { throw new Error('should not run'); }, allowActions: () => false, actionsOff: 'off' });
  assert.equal(t.executionMode, 'sequential');
  await assert.rejects(t.execute({}), /off/);
}

// Wiring.
const src = (f) => readFileSync(fileURLToPath(new URL(`../${f}`, import.meta.url)), 'utf8');
assert.deepEqual(describe('arrange_screen', {}), ['Arranging your screen', 'Arranged your screen']);
assert.ok(SCREEN_TOOLS.includes('arrange_screen'), 'background agents never get it');
assert.match(src('tools.mjs'), /\.\.\.\(process\.platform === 'darwin' \? \[arrangeTool\(\{ hands, allowActions, actionsOff \}\)\] : \[\]\)/);
assert.match(src('route.mjs'), /arrange_screen: 'computer'/);
assert.match(src('sidekick.mjs'), /'list_windows', 'arrange_screen'\]\);/, 'SLOW_TOOLS');
assert.match(src('sidekick.mjs'), /case 'arrange_screen': return \{ tool: 'write'/);
assert.match(src('sidekick.mjs'), /MAC && HANDS_OK \? 'Arranging windows .*call arrange_screen at once/);
assert.ok(!/arrange_screen/.test(src('lite.mjs')), 'not in Lite');
assert.ok(!src('claudecode.mjs').match(/READ_ONLY_TOOLS = new Set\([^)]*arrange_screen/), 'not read-only');
{
  const { createTools } = await import('../tools.mjs');
  const noop = () => {};
  const { tools } = createTools({ allowActions: () => true, ui: noop, ask: async () => false, openUrl: noop, onCommitments: noop, showList: noop, fmtWhen: String, commitmentsText: () => '', userName: 'Test' });
  assert.equal(tools.some((t) => t.name === 'arrange_screen'), process.platform === 'darwin', 'registered on macOS only');
}
console.log('arrange ok');
