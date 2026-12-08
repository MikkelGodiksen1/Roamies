// Local models never think: the chat sends reasoning_effort "none" (sidekick.mjs thinkingFor, effort.mjs). Run: npm test
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import http from 'node:http';
import { stream } from '@kenkaiiii/gg-ai';
import { LOCAL_THINKING } from '../effort.mjs';

assert.equal(LOCAL_THINKING, 'none', 'Ollama only skips thinking when told "none"');
const src = readFileSync(new URL('../sidekick.mjs', import.meta.url), 'utf8');
assert.match(src, /function thinkingFor\(slot, provider, model\) \{\n  if \(provider === 'local'\) return LOCAL_THINKING;/, 'thinkingFor answers local first');

// What actually goes over the wire to a local server, and that no thinking comes back out.
let body;
const server = http.createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    body = JSON.parse(raw);
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const chunk = (delta, finish = null) => `data: ${JSON.stringify({ id: 'x', object: 'chat.completion.chunk', created: 0, model: 'm', choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    res.end(chunk({ role: 'assistant', content: 'Hej!' }) + chunk({}, 'stop') + 'data: [DONE]\n\n');
  });
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const events = [];
const s = stream({ provider: 'local', model: 'qwen3', baseUrl: `http://127.0.0.1:${server.address().port}/v1`, apiKey: 'local', thinking: LOCAL_THINKING, messages: [{ role: 'user', content: 'hej' }] });
for await (const e of s) events.push(e.type);
server.close();
assert.equal(body.reasoning_effort, 'none', 'the request tells the local model not to think');
assert.ok(!events.includes('thinking_delta'), 'no thinking events');
assert.ok(events.includes('text_delta'), `the reply still streams (${events})`);
console.log('localthink: ok');
