// Holding ⌘ alone freezes the sidekick so the cursor can reach its bubble (agent.js, voice/buddy.swift). Run: npm test
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = (f) => readFileSync(new URL(`../../${f}`, import.meta.url), 'utf8');
const agent = readFileSync(new URL('../../../roamies/agent.js', import.meta.url), 'utf8');
const src = agent.match(/const freezeNext = (\(on, cmd, over\) => [^;]+);/);
assert.ok(src, 'agent.js has freezeNext');
const freezeNext = new Function(`return ${src[1]}`)();

// The rule, step by step: [⌘ down, cursor over bubble or body] -> frozen after this frame.
const run = (steps, on = false) => steps.map(([cmd, over]) => (on = freezeNext(on, cmd, over)));
assert.deepEqual(run([[true, false], [true, false]]), [true, true], 'held: frozen wherever the cursor is');
assert.deepEqual(run([[true, false], [true, true], [false, true], [false, true]]), [true, true, true, true], 'let go over the bubble: stays, so it can be clicked and selected');
assert.deepEqual(run([[true, true], [false, true], [false, false], [false, true]]), [true, true, false, false], 'then leaving it: follows again, and coming back over it doesn\'t freeze it');
assert.deepEqual(run([[true, false], [false, false]]), [true, false], 'let go outside: follows again at once');
assert.deepEqual(run([[false, true], [false, true]]), [false, false], 'without ⌘, passing over it never freezes it');

// The write box open freezes it like ⌘ (cmd || bar): [⌘, box open, cursor over it].
const runBar = (steps, on = false) => steps.map(([cmd, bar, over]) => (on = freezeNext(on, cmd || bar, over)));
assert.deepEqual(runBar([[false, true, false], [false, true, false]]), [true, true], 'box open: frozen wherever the cursor is');
assert.deepEqual(runBar([[true, true, false], [false, true, false], [false, true, false]]), [true, true, true], '⌘ let go with the box still open: still frozen');
assert.deepEqual(runBar([[false, true, false], [false, false, false]]), [true, false], 'box closed, cursor away: follows again');

// Wiring: frozen means standing still in place, never following, fleeing or starting the native follower; a pin wins.
assert.match(agent, /if \(e\.state === 'freeze'\) \{ frz\.cmd = !!e\.on; return; \}/, 'the helper\'s ⌘ news sets it');
assert.match(agent, /frz\.bar = !!R\.askBar\?\.isOpen;\n\s+frz\.on = !pinSpot && !pen\.held && freezeNext\(frz\.on, frz\.cmd \|\| frz\.bar, overIt\);/, 'a pin or a drawing\'s pen is never overridden; the write box counts as ⌘');
assert.match(agent, /!pen\.held && !station\.moving && !frz\.bar\n/, 'the native follower (which only knows ⌘) lets go while the write box is open');
assert.match(agent, /else if \(frz\.on && !held\) \{ fol\.on = false; m\.drive = holdDrive; station\.flee = 0; \}\n\s+else if \(!held && !pinSpot && station\.byCursor/, 'frozen comes before following');
assert.match(agent, /const holdDrive = \(\) => \{ m\.vx = m\.vy = 0; m\.tx = m\.x; m\.ty = m\.y;/, 'held exactly where it is');
assert.match(agent, /!station\.byCursor && !frz\.on\) \{/, 'no fleeing while frozen');
assert.match(agent, /if \(nat\.on \|\| frz\.on\) return;/, 'the native follower isn\'t started while frozen');
assert.doesNotMatch(agent.slice(agent.indexOf('const frz = '), agent.indexOf('const holdDrive')), /pinSpot =/, 'freezing never sets a pin');

// The helper reads ⌘ where it reads ⌃⌥ (no new permission) and the Rust side keeps the native follower on.
const swift = read('src-tauri/voice/main.swift'), buddy = read('src-tauri/voice/buddy.swift'), rs = read('src-tauri/src/main.rs');
assert.match(swift, /let f = CGEventSource\.flagsState\(\.combinedSessionState\)[^]*let cmdAlone = Self\.cmdAlone\(f,/, '⌘ comes from the same flags as the talk chord');
assert.match(swift, /f == \.maskCommand && !isShortcut\(extra: false, heldAtArm: heldAtCmd, now: keys\)/, 'a phantom key already down at ⌘ doesn\'t stop it (as for ⌃⌥)');
assert.match(swift, /emit\(\["type": "buddy", "state": "freeze", "on": cmdAlone\]\)/);
assert.match(buddy, /static func freezeNext\(_ frozen: Bool, cmd: Bool, over: Bool\) -> Bool \{ cmd \|\| \(frozen && over\) \}/, 'the same rule natively');
assert.match(rs, /Some\("shown" \| "freeze"\)/, 'a freeze doesn\'t mark the native follower as gone');
console.log('freeze tests: passed');
