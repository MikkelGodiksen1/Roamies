import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { mediaTool, transcribeMedia } from '../media.mjs';

// transcribe_media with a fake Groq and a stub yt-dlp (its behaviour picked by YTDLP_MODE, its argv logged).
const KEY = 'gsk_testkey_abcdefghijklmnopqrstuvwxyz0123';
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'media-test-'));
const tmpRoot = path.join(work, 'tmp'); fs.mkdirSync(tmpRoot);
const argvLog = path.join(work, 'argv.log');
const ytdlp = path.join(work, 'yt-dlp');
fs.writeFileSync(ytdlp, `#!/bin/sh
echo "$@" >> "${argvLog}"
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
file=$(echo "$out" | sed 's/%(ext)s/m4a/')
case "$YTDLP_MODE" in
  ok) printf 'fake audio' > "$file" ;;
  login) case "$*" in *"--cookies-from-browser firefox"*) printf 'fake audio' > "$file"; exit 0;; esac
         echo "ERROR: [Instagram] x: Requested content is not available, rate-limit reached or login required. Use --cookies-from-browser" >&2; exit 1 ;;
  big) head -c 26300000 /dev/zero > "$file" ;;
  broken) echo "ERROR: Unsupported URL: https://example.com/?token=secret123456789" >&2; exit 1 ;;
esac
`, { mode: 0o755 });

let groq = { status: 200, body: { text: 'Hej med dig', language: 'danish', duration: 12.4 } }, seen = [];
const server = http.createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    seen.push({ auth: req.headers.authorization, body: Buffer.concat(chunks).toString('latin1') });
    if (groq.hang) return;
    res.writeHead(groq.status, { 'content-type': 'application/json' }).end(JSON.stringify(groq.body));
  });
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const groqUrl = `http://127.0.0.1:${server.address().port}/openai/v1/audio/transcriptions`;
const opts = (o = {}) => ({ key: KEY, ytdlp, groqUrl, tmpRoot, cookieBrowsers: ['chrome', 'safari', 'firefox'], ...o });
const reel = 'https://www.instagram.com/reel/DgtByk_oNXH/';
const codeOf = async (p) => { try { await p; return 'ok'; } catch (e) { assert.ok(!e.message.includes(KEY), 'no key in the message'); return e.code; } };
const empty = () => fs.readdirSync(tmpRoot).length === 0;

// Success: text, language, the temp folder gone, the key only in the header.
process.env.YTDLP_MODE = 'ok';
const t = await transcribeMedia(reel, opts());
assert.equal(t.text, 'Hej med dig'); assert.equal(t.language, 'danish'); assert.equal(t.host, 'instagram.com');
assert.equal(seen.at(-1).auth, `Bearer ${KEY}`);
assert.match(seen.at(-1).body, /name="model"\r\n\r\nwhisper-large-v3\r\n/);
assert.match(seen.at(-1).body, /name="response_format"\r\n\r\nverbose_json/);
assert.ok(!/name="language"/.test(seen.at(-1).body), 'language is auto-detected');
assert.match(seen.at(-1).body, /filename="audio\.m4a"/);
assert.ok(!fs.readFileSync(argvLog, 'utf8').includes(KEY), 'no key in argv');
assert.ok(empty(), 'temp folder removed');

// The tool: its line, lite, and a description that steers away from web_fetch.
const tool = mediaTool({ groqKey: () => KEY, ytdlp, groqUrl, tmpRoot });
assert.equal(tool.name, 'transcribe_media'); assert.equal(tool.lite, true); assert.equal(tool.timeoutMs, 300_000);
assert.match(tool.description, /not web_fetch or open/);
assert.equal(await tool.execute({ url: reel }, {}), 'Transcript (danish, 12 s, from instagram.com):\nHej med dig');

// yt-dlp missing, no key, not a web link.
assert.equal(await codeOf(transcribeMedia(reel, opts({ ytdlp: path.join(work, 'nope') }))), 'media_ytdlp_missing');
assert.equal(await codeOf(transcribeMedia(reel, opts({ key: '' }))), 'groq_key_missing');
assert.equal(await codeOf(transcribeMedia('file:///etc/passwd', opts())), 'media_bad_url');

// Login wall: retried with each browser's cookies, in order, until one works.
fs.writeFileSync(argvLog, '');
process.env.YTDLP_MODE = 'login';
assert.equal((await transcribeMedia(reel, opts())).text, 'Hej med dig');
assert.deepEqual(fs.readFileSync(argvLog, 'utf8').trim().split('\n').map((l) => l.match(/--cookies-from-browser (\w+)/)?.[1] ?? '-'), ['-', 'chrome', 'safari', 'firefox']);
let err = await transcribeMedia(reel, opts({ cookieBrowsers: ['chrome', 'safari'] })).catch((e) => e);
assert.equal(err.code, 'media_login_required'); assert.match(err.message, /chrome, safari/);
assert.ok(empty());

// Other failures, too large, and a token in yt-dlp's output kept out of the message.
process.env.YTDLP_MODE = 'broken';
err = await transcribeMedia(reel, opts()).catch((e) => e);
assert.equal(err.code, 'media_download_failed'); assert.match(err.message, /Unsupported URL/); assert.ok(!err.message.includes('secret123456789'));
process.env.YTDLP_MODE = 'big';
err = await transcribeMedia(reel, opts()).catch((e) => e);
assert.equal(err.code, 'media_too_large'); assert.match(err.message, /25\.1 MB/);
assert.ok(empty());

// Groq's answers: the existing codes, and never an empty transcript.
process.env.YTDLP_MODE = 'ok';
for (const [status, code] of [[401, 'groq_key_invalid'], [403, 'groq_key_invalid'], [429, 'groq_rate_limited'], [500, 'groq_server'], [400, 'groq_failed']]) {
  groq = { status, body: { error: { message: 'nope' } } };
  assert.equal(await codeOf(transcribeMedia(reel, opts())), code, `HTTP ${status}`);
}
groq = { status: 200, body: { text: '  ', language: 'english', duration: 3 } };
assert.equal(await codeOf(transcribeMedia(reel, opts())), 'media_no_speech');
assert.equal(await codeOf(transcribeMedia(reel, opts({ groqUrl: 'http://127.0.0.1:1/x' }))), 'groq_offline');
const realTimeout = AbortSignal.timeout;
AbortSignal.timeout = () => realTimeout(300);
groq = { hang: true };
assert.equal(await codeOf(transcribeMedia(reel, opts())), 'groq_timeout');
AbortSignal.timeout = realTimeout;
assert.ok(empty());

server.closeAllConnections(); server.close();
fs.rmSync(work, { recursive: true, force: true });
console.log('media tests: passed');
