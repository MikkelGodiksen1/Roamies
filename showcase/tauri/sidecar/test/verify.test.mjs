// No unverified success claims (verify.mjs): a real gg-agent Agent against a fake local (OpenAI-compatible) server.
// A change followed by "Done" with no read-only check gets exactly one push-back; a check, read-only work or a
// self-verifying tool gets none. Plus the head + tail cut of long tool output.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import http from 'node:http';
import { Agent } from '@kenkaiiii/gg-agent';
import { z } from 'zod';
import { agentEvents } from '../agentstream.mjs';
import { VERIFY_NUDGE, claimsSuccess, createVerifyGuard, isChange, needsVerify } from '../verify.mjs';
import { clipOutput } from '../tools.mjs';

assert.ok(claimsSuccess('Done, turned it off.'));
assert.ok(claimsSuccess('Jeg har slukket for Bluetooth.'));
assert.ok(claimsSuccess('Vinduerne er arrangeret.'));
assert.ok(claimsSuccess('Færdig! Det er ordnet.'));
assert.ok(!claimsSuccess('Jeg kunne ikke finde "Sonos" i listen. Fandt: Kitchen, Office.'));
assert.ok(!claimsSuccess("I couldn't turn it off: not found."));
assert.ok(!claimsSuccess('Here is the weather for Paris.'));
assert.ok(!isChange('run_command', { command: 'networksetup -getairportpower en0' }), 'a SAFE command is a read-only check');
assert.ok(isChange('run_command', { command: 'networksetup -setairportpower en0 off' }));
assert.ok(!isChange('arrange_screen', {}), 'arrange_screen checks itself');
assert.ok(!isChange('take_screenshot', {}));
{
  const call = (id, name, args) => ({ role: 'assistant', content: [{ type: 'tool_call', id, name, args }] });
  const res = (id, isError = false) => ({ role: 'tool', content: [{ type: 'tool_result', toolCallId: id, content: 'x', isError }] });
  const say = (t) => ({ role: 'assistant', content: [{ type: 'text', text: t }] });
  const set = call('1', 'run_command', { command: 'blueutil -p 0' });
  assert.ok(needsVerify([{ role: 'user', content: 'x' }, set, res('1'), say('Done.')]));
  assert.ok(!needsVerify([set, res('1'), call('2', 'run_command', { command: 'ls' }), res('2'), say('Done.')]));
  assert.ok(needsVerify([set, res('1'), call('2', 'run_command', { command: 'ls' }), res('2', true), say('Done.')]), 'a failed check is no check');
  assert.ok(needsVerify([call('0', 'run_command', { command: 'ls' }), res('0'), set, res('1'), say('Done.')]), 'a check before the change does not count');
}

// The fake server: a script of replies per request; the number of requests that carried the push-back is counted.
const script = [];
let requests = 0, nudged = 0;
const chunk = (delta, finish = null) => `data: ${JSON.stringify({ id: 'x', object: 'chat.completion.chunk', created: 0, model: 'm', choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
const server = http.createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    requests++;
    const body = JSON.parse(raw);
    const last = body.messages.at(-1);
    if (last?.role === 'user' && JSON.stringify(last.content).includes('Make one read-only check')) nudged++;
    const next = script.shift() ?? { text: 'ok' };
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    if (next.tool) {
      const tc = { index: 0, id: `c${requests}`, type: 'function', function: { name: next.tool, arguments: JSON.stringify(next.args ?? {}) } };
      res.end(chunk({ role: 'assistant', tool_calls: [tc] }) + chunk({}, 'tool_calls') + 'data: [DONE]\n\n');
    } else res.end(chunk({ role: 'assistant', content: next.text }) + chunk({}, 'stop') + 'data: [DONE]\n\n');
  });
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const baseUrl = `http://127.0.0.1:${server.address().port}/v1`;
const ran = [];
const tool = (name, out) => ({ name, description: name, parameters: z.object({ command: z.string().optional() }), execute: async (a) => { ran.push([name, a.command]); return out; } });
const tools = [tool('run_command', 'ok'), tool('take_screenshot', 'Screenshot of the whole screen.'), tool('arrange_screen', 'Arranged 2 windows on display 1 of 1. Read back and checked.')];

async function run(steps, text = 'turn off bluetooth') {
  script.length = 0; script.push(...steps);
  requests = 0; nudged = 0;
  const guard = createVerifyGuard();
  let agent;
  agent = new Agent({ provider: 'local', model: 'm', baseUrl, apiKey: 'local', system: 'test', tools, maxTurns: 8, getFollowUpMessages: () => guard.followUp(agent.getMessages()) });
  guard.begin(agent.getMessages().length);
  let reply = '';
  for await (const e of agentEvents(agent.prompt(text))) if (e.type === 'text_delta') reply += e.text;
  return { requests, nudged, reply, left: script.length };
}

// (a) a change, then "Done": one push-back; the model checks and the next claim stands (never a second push-back).
{
  const r = await run([{ tool: 'run_command', args: { command: 'blueutil -p 0' } }, { text: 'Done, turned it off.' },
    { tool: 'run_command', args: { command: 'blueutil -p 0' } }, { text: 'Done.' }]);
  assert.equal(r.nudged, 1, 'exactly one push-back');
  assert.equal(r.requests, 4, 'and the run stops after the next claim, not pushed back again');
}
// (b) a change, a read-only check, then a claim: none.
{
  const r = await run([{ tool: 'run_command', args: { command: 'blueutil -p 0' } }, { tool: 'run_command', args: { command: 'ls /tmp' } }, { text: 'Done: it shows off now.' }]);
  assert.equal(r.nudged, 0);
  assert.equal(r.requests, 3);
}
// (c) read-only work only: none.
{
  const r = await run([{ tool: 'take_screenshot', args: {} }, { text: 'Done, your screen shows Safari.' }], 'what is on my screen');
  assert.equal(r.nudged, 0);
  assert.equal(r.requests, 2);
}
// (d) arrange_screen reports its own read-back: none.
{
  const r = await run([{ tool: 'arrange_screen', args: {} }, { text: 'Arranged, done.' }], 'arranger skærmen');
  assert.equal(r.nudged, 0);
  assert.equal(r.requests, 2);
}
server.close();
assert.match(VERIFY_NUDGE, /never swap in a similar name/);

// (e) long output keeps its start, its end and says how many lines were cut.
{
  const lines = Array.from({ length: 2000 }, (_, i) => `line ${i}`);
  const out = clipOutput(lines.join('\n'), 2000);
  assert.ok(out.startsWith('line 0\nline 1\n'));
  assert.ok(out.endsWith('line 1999'));
  const m = out.match(/\n\[(\d+) lines truncated\]\n/);
  assert.ok(m, 'the marker');
  const kept = out.replace(m[0], '\n').split('\n');
  assert.equal(kept.length + Number(m[1]), 2000, 'kept + truncated = every line');
  assert.ok(kept.every((l) => /^line \d+$/.test(l)), 'cut at line breaks, no half lines');
  assert.ok(out.length <= 2000 + 40);
  assert.equal(clipOutput('short', 100), 'short');
}

// Wiring: the guard rides on gg-agent's own follow-up hook, armed before each request, on the Agent path only.
const side = readFileSync(new URL('../sidekick.mjs', import.meta.url), 'utf8');
assert.match(side, /getFollowUpMessages: \(\) => verifyGuard\.followUp\(agent\?\.getMessages\?\.\(\) \?\? \[\]\)/);
assert.match(side, /if \(agent instanceof Agent\) verifyGuard\.begin\(agent\.getMessages\(\)\.length\);\n    for await \(const e of agentEvents\(agent\.prompt\(content\)\)\)/);
assert.match(side, /logLine\('verify_nudge'/);
assert.match(side, /Never say an action worked unless a tool result in this request shows it/);
console.log('verify: ok');
