// Speech languages and Danish through Groq: the list, the failure messages, and the key kept out of logs. Run: npm test
import assert from 'node:assert/strict';
import { SPEECH_LANGS, GROQ_SECRET, langInfoFrom, isGroqError, groqMessage } from '../speechlang.mjs';

assert.ok(SPEECH_LANGS.includes('da-DK'), 'Danish can be picked');
assert.equal(SPEECH_LANGS[0], 'auto');
assert.equal(new Set(SPEECH_LANGS).size, SPEECH_LANGS.length);
assert.equal(GROQ_SECRET, 'groq');

// Every failure the helper can report has its own words, and none of them is the generic one but groq_failed.
const codes = ['groq_key_missing', 'groq_key_invalid', 'groq_offline', 'groq_timeout', 'groq_rate_limited', 'groq_server', 'groq_failed'];
for (const c of codes) {
  assert.ok(isGroqError(c));
  assert.ok(groqMessage(c).length > 20, c);
}
assert.equal(new Set(codes.map(groqMessage)).size, codes.length, 'each failure says something different');
assert.match(groqMessage('groq_offline'), /internet/);
assert.match(groqMessage('groq_timeout'), /20 seconds/);
assert.match(groqMessage('groq_rate_limited'), /too many/);
assert.match(groqMessage('groq_server'), /trouble/);
assert.match(groqMessage('groq_key_missing'), /no Groq key/);
assert.equal(groqMessage('groq_something_new'), groqMessage('groq_failed'));
assert.ok(!isGroqError('nothing_heard') && !isGroqError(undefined));

// The key never reaches the log: what's kept from the helper's lang line is a fixed set of fields.
const secret = 'gsk_THIS_MUST_NOT_BE_LOGGED';
const info = langInfoFrom({ type: 'lang', id: 'da-DK', engine: 'groq', online: true, groqKey: true, key: secret, cmd: 'groq_key' });
assert.deepEqual(info, { id: 'da-DK', engine: 'groq', online: true, groqKey: true });
assert.ok(!JSON.stringify(info).includes(secret));
assert.deepEqual(langInfoFrom({}), { id: '', engine: '', online: false, groqKey: false });
console.log('speech language tests: passed');
