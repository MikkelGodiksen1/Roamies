// arrange_screen (macOS): tiles the windows on the display under the mouse, then reads them back and checks the
// result. The hands helper only reads and sets frames (screens, ax_windows, ax_frames); every bit of maths is here.
// Rects are [x, y, w, h] in global points with a top-left origin (the primary display's top-left is 0,0).
import { z } from 'zod';

// Cocoa frames (bottom-left origin, y up) to top-left: primaryH is the primary display's height.
export const toTopLeft = ([x, y, w, h], primaryH) => [x, primaryH - (y + h), w, h];
export const pointToTopLeft = ([x, y], primaryH) => [x, primaryH - y];

const inside = ([px, py], [x, y, w, h]) => px >= x && px < x + w && py >= y && py < y + h;
const gap = (p, a, len) => (p < a ? a - p : p >= a + len ? p - (a + len) : 0);

// The screen containing the mouse, or the nearest one when the point is off every screen.
export function screenUnderMouse(screens, mouse) {
  const hit = screens.find((s) => inside(mouse, s.frame));
  if (hit) return hit;
  const dist = (s) => Math.hypot(gap(mouse[0], s.frame[0], s.frame[2]), gap(mouse[1], s.frame[1], s.frame[3]));
  return screens.reduce((best, s) => (dist(s) < dist(best) ? s : best));
}

// 1 = full, 2 = halves, 3 = columns, 4+ = a grid (cols = ceil(√n)); a short last row shares the full width.
export function layoutRects(n, visible, { margin = 20, gutter = 20 } = {}) {
  if (n < 1) return [];
  const [vx, vy, vw, vh] = visible;
  const cols = n <= 3 ? n : Math.ceil(Math.sqrt(n));
  const rows = Math.ceil(n / cols);
  const W = vw - 2 * margin, H = vh - 2 * margin;
  const ch = Math.floor((H - (rows - 1) * gutter) / rows);
  const out = [];
  for (let r = 0; r < rows; r++) {
    const k = Math.min(cols, n - r * cols);
    const cw = Math.floor((W - (k - 1) * gutter) / k);
    for (let c = 0; c < k; c++) out.push([vx + margin + c * (cw + gutter), vy + margin + r * (ch + gutter), cw, ch]);
  }
  return out;
}

// A window belongs to the screen its centre is on.
export const onScreen = (win, screenRect) => inside([win.rect[0] + win.rect[2] / 2, win.rect[1] + win.rect[3] / 2], screenRect);

const near = (a, b, tol) => a.every((v, i) => Math.abs(v - b[i]) <= tol);
const overlap = (a, b, tol) => Math.min(a[0] + a[2], b[0] + b[2]) - Math.max(a[0], b[0]) > tol && Math.min(a[1] + a[3], b[1] + b[3]) - Math.max(a[1], b[1]) > tol;
const within = (r, v, tol) => r[0] >= v[0] - tol && r[1] >= v[1] - tol && r[0] + r[2] <= v[0] + v[2] + tol && r[1] + r[3] <= v[1] + v[3] + tol;

// after: the read-back rects (null = the window is gone), wanted: the layout, same order. Indices in each list.
export function verifyRects(after, wanted, visible, tol = 4) {
  const refused = [], outside = [], overlaps = [];
  after.forEach((r, i) => {
    if (!r || !near(r, wanted[i], tol)) refused.push(i);
    if (r && !within(r, visible, tol)) outside.push(i);
  });
  for (let i = 0; i < after.length; i++) for (let j = i + 1; j < after.length; j++) if (after[i] && after[j] && overlap(after[i], after[j], tol)) overlaps.push([i, j]);
  return { ok: !refused.length && !outside.length && !overlaps.length, overlaps, outside, refused };
}

const key = (w) => `${w.pid}:${w.idx}:${w.title}`;
const fmt = (r) => (r ? `${Math.round(r[2])}×${Math.round(r[3])} at ${Math.round(r[0])},${Math.round(r[1])}` : 'gone');
const label = (w) => `${w.app}${w.title ? ` "${String(w.title).slice(0, 50)}"` : ''}`;

export async function arrangeScreen({ hands, dryRun = false }) {
  const s = await hands('screens');
  const H = s.screens[0].frame[3];
  const screens = s.screens.map((sc, i) => ({ n: i + 1, frame: toTopLeft(sc.frame, H), visible: toTopLeft(sc.visible, H) }));
  const mouse = pointToTopLeft(s.mouse, H);
  const screen = screenUnderMouse(screens, mouse);
  const before = (await hands('ax_windows')).windows ?? [];
  const mine = before.filter((w) => onScreen(w, screen.frame)).sort((a, b) => a.rect[0] - b.rect[0] || a.rect[1] - b.rect[1]);
  const others = before.filter((w) => !mine.includes(w));
  const wanted = layoutRects(mine.length, screen.visible);
  const where = `display ${screen.n} of ${screens.length} (${fmt(screen.frame)}), the one under the mouse`;
  const base = { mouse, screen, screens, windows: mine, wanted };
  if (!mine.length) return { ...base, ok: true, text: `No windows to arrange on ${where}.` };
  if (dryRun) return { ...base, ok: true, dryRun: true, text: `Plan for ${where}:\n${mine.map((w, i) => `- ${label(w)}: ${fmt(w.rect)} → ${fmt(wanted[i])}`).join('\n')}` };

  const send = (idx) => hands('ax_frames', JSON.stringify(idx.map((i) => ({ pid: mine[i].pid, idx: mine[i].idx, title: mine[i].title, rect: wanted[i] }))));
  const all = mine.map((_, i) => i);
  const after = new Array(mine.length).fill(null);
  const take = (idx, res) => idx.forEach((i, k) => { const r = res.windows?.[k]; after[i] = r && !r.missing && Array.isArray(r.rect) ? r.rect : null; });
  take(all, await send(all));
  let verdict = verifyRects(after, wanted, screen.visible);
  // Some apps settle a moment late or need the move before the size: one more pass for those that missed.
  if (verdict.refused.length) {
    const again = verdict.refused.slice();
    take(again, await send(again));
    verdict = verifyRects(after, wanted, screen.visible);
  }
  const now = (await hands('ax_windows')).windows ?? [];
  const byKey = new Map(now.map((w) => [key(w), w]));
  const moved = others.filter((w) => { const n = byKey.get(key(w)); return n && !near(n.rect, w.rect, 1); });
  const othersUnchanged = !moved.length;

  const lines = mine.map((w, i) => `- ${label(w)}: was ${fmt(w.rect)}, wanted ${fmt(wanted[i])}, now ${fmt(after[i])}${verdict.refused.includes(i) ? (after[i] ? ' ✗ (the app kept another size or place, likely its minimum size)' : ' ✗ (closed or not found)') : ' ✓'}`);
  const problems = [
    ...verdict.overlaps.map(([i, j]) => `${label(mine[i])} overlaps ${label(mine[j])}`),
    ...verdict.outside.map((i) => `${label(mine[i])} reaches past the screen's edge`),
    ...(othersUnchanged ? [] : moved.map((w) => `${label(w)} on another display moved`)),
  ];
  const ok = verdict.ok && othersUnchanged;
  const head = ok ? `Arranged ${mine.length} window${mine.length === 1 ? '' : 's'} on ${where}. Read back and checked: no overlaps, all inside the screen.`
    : `Tried to arrange ${mine.length} window${mine.length === 1 ? '' : 's'} on ${where}, but the read-back doesn't match: ${problems.length ? problems.join('; ') : `${verdict.refused.length} window(s) didn't take their place`}.`;
  const tail = `Windows on other displays: ${others.length}, ${othersUnchanged ? 'untouched' : 'some moved'}.`;
  return { ...base, ok, after, verdict, othersUnchanged, text: `${head}\n${lines.join('\n')}\n${tail}` };
}

export function arrangeTool({ hands, allowActions, actionsOff }) {
  return {
    name: 'arrange_screen',
    description: "Tile the windows on the display the mouse is on, side by side with no overlap (1 = full, 2 = halves, 3 = columns, 4+ = grid, 20 px gaps), then read every window back and check it. Use it right away for 'arrange my screen', 'arranger skærmen', 'tile my windows'; never ask about the layout first. Windows on other displays are left alone. Answer from its result: it says which windows moved where and any that didn't fit.",
    parameters: z.object({}),
    executionMode: 'sequential',
    execute: async () => {
      if (!allowActions()) throw new Error(actionsOff);
      return (await arrangeScreen({ hands })).text;
    },
  };
}
