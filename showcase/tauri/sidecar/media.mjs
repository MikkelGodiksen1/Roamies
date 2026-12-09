// transcribe_media: the words spoken in a video or audio link (a reel, YouTube, TikTok, a podcast …). yt-dlp fetches
// only the audio into a temp folder, Groq's Whisper turns it into text with the user's own key (Keychain, "groq"),
// and the folder is removed again. Web pages for videos have no text, so web_fetch can't do this.
import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { z } from 'zod';
import { redact } from './diagnostics.mjs';

export const GROQ_TRANSCRIBE_URL = 'https://api.groq.com/openai/v1/audio/transcriptions';
export const MEDIA_MODEL = 'whisper-large-v3';
export const MEDIA_MAX_BYTES = 25 * 1024 * 1024; // Groq's attachment limit (console.groq.com/docs/speech-to-text)
const YTDLP_MS = 120_000, GROQ_MS = 90_000;
const BIN_DIRS = ['/opt/homebrew/bin', '/usr/local/bin']; // an app started from Finder has a short PATH
const LOGIN_WALL = /login required|--cookies-from-browser|use --cookies|rate-limit reached|sign in to confirm|empty media response/i;
const COOKIE_APPS = { chrome: '/Applications/Google Chrome.app', safari: '/Applications/Safari.app', firefox: '/Applications/Firefox.app' };

const SAYS = {
  media_bad_url: 'That isn\'t a web link (http or https), so there\'s nothing to transcribe.',
  media_ytdlp_missing: 'Transcribing a video link needs yt-dlp, and it isn\'t installed. Install it with `brew install yt-dlp` and ask again.',
  groq_key_missing: 'Transcribing a video link uses Groq, and there\'s no Groq key on this Mac. Save one on the Listening page and ask again.',
  media_login_required: 'The site wants a login before it gives out this video.',
  media_download_failed: 'yt-dlp couldn\'t get the audio from that link.',
  media_too_large: 'The audio is bigger than the 25 MB Groq takes in one go, so it wasn\'t transcribed. A shorter clip works.',
  groq_key_invalid: 'Groq turned down the saved key, so the video wasn\'t transcribed. Check your Groq key.',
  groq_offline: 'I couldn\'t reach Groq to transcribe the video. Check your internet and try again.',
  groq_timeout: 'Groq didn\'t answer within 90 seconds, so the video wasn\'t transcribed. Try again.',
  groq_rate_limited: 'Groq says too many requests right now. Wait a moment and try again.',
  groq_server: 'Groq is having trouble right now, so the video wasn\'t transcribed. Try again in a moment.',
  groq_failed: 'Groq couldn\'t transcribe the video. Try again.',
  media_no_speech: 'I got the audio, but no speech was heard in it.',
};

const fail = (code, extra = '') => Object.assign(new Error(redact(`${SAYS[code]}${extra ? ' ' + extra : ''} (${code})`)), { code });
const lastLine = (s) => {
  const lines = String(s).split('\n').map((l) => l.trim()).filter(Boolean);
  const l = lines.findLast((x) => x.startsWith('ERROR:')) ?? lines.at(-1) ?? '';
  return redact(l.replace(/^ERROR:\s*/, '')).slice(0, 200);
};

async function isExe(p) {
  try { await fs.access(p, fs.constants.X_OK); return (await fs.stat(p)).isFile(); } catch { return false; }
}
export async function findYtdlp(given, envPath = process.env.PATH ?? '') {
  if (given) return (await isExe(given)) ? given : null;
  for (const d of [...envPath.split(path.delimiter).filter(Boolean), ...BIN_DIRS]) {
    const p = path.join(d, 'yt-dlp');
    if (await isExe(p)) return p;
  }
  return null;
}

const installedBrowsers = () => (process.platform === 'darwin' ? Object.keys(COOKIE_APPS).filter((b) => existsSync(COOKIE_APPS[b])) : ['chrome', 'firefox']);

function ytdlp(bin, args, signal) {
  const env = { ...process.env, PATH: [path.dirname(bin), ...BIN_DIRS, process.env.PATH ?? ''].join(path.delimiter) }; // so it finds ffmpeg
  return new Promise((resolve) => {
    execFile(bin, args, { timeout: YTDLP_MS, maxBuffer: 4 * 1024 * 1024, env, signal }, (err, stdout, stderr) => resolve({ err, out: `${stdout}\n${stderr}` }));
  });
}

async function groqTranscribe({ file, key, groqUrl, signal }) {
  const form = new FormData();
  form.append('file', new Blob([await fs.readFile(file)]), path.basename(file));
  form.append('model', MEDIA_MODEL);
  form.append('response_format', 'verbose_json');
  const timeout = AbortSignal.timeout(GROQ_MS);
  let res;
  try {
    res = await fetch(groqUrl, { method: 'POST', headers: { Authorization: `Bearer ${key}` }, body: form, signal: signal ? AbortSignal.any([signal, timeout]) : timeout });
  } catch (e) {
    if (signal?.aborted) throw e;
    throw fail(timeout.aborted ? 'groq_timeout' : 'groq_offline');
  }
  if (!res.ok) {
    await res.text().catch(() => '');
    const s = res.status;
    throw fail(s === 401 || s === 403 ? 'groq_key_invalid' : s === 429 ? 'groq_rate_limited' : s >= 500 ? 'groq_server' : 'groq_failed', s === 401 || s === 403 || s === 429 || s >= 500 ? '' : `(HTTP ${s})`);
  }
  try { return await res.json(); } catch { throw fail(timeout.aborted ? 'groq_timeout' : 'groq_failed'); }
}

export async function transcribeMedia(url, { key, ytdlp: given, groqUrl = GROQ_TRANSCRIBE_URL, tmpRoot = os.tmpdir(), signal, cookieBrowsers } = {}) {
  let u;
  try { u = new URL(String(url)); } catch { throw fail('media_bad_url'); }
  if (u.protocol !== 'http:' && u.protocol !== 'https:') throw fail('media_bad_url');
  const bin = await findYtdlp(given);
  if (!bin) throw fail('media_ytdlp_missing');
  if (!key) throw fail('groq_key_missing');
  const dir = await fs.mkdtemp(path.join(tmpRoot, 'roamies-media-'));
  try {
    const base = ['-f', 'bestaudio/best', '--no-playlist', '--max-filesize', String(MEDIA_MAX_BYTES), '-o', path.join(dir, 'audio.%(ext)s')];
    let r = await ytdlp(bin, [...base, '--', u.href], signal);
    const tried = [];
    if (r.err && LOGIN_WALL.test(r.out)) {
      for (const b of cookieBrowsers ?? installedBrowsers()) {
        tried.push(b);
        r = await ytdlp(bin, [...base, '--cookies-from-browser', b, '--', u.href], signal);
        if (!r.err || !LOGIN_WALL.test(r.out)) break;
      }
      if (r.err && LOGIN_WALL.test(r.out)) {
        throw fail('media_login_required', tried.length
          ? `Tried the cookies from ${tried.join(', ')}; log in to the site in Chrome or Firefox and ask again (Safari's cookies need Full Disk Access for Roamies).`
          : 'Log in to the site in Chrome or Firefox and ask again.');
      }
    }
    if (signal?.aborted) throw signal.reason ?? new Error('aborted');
    const files = (await fs.readdir(dir)).filter((f) => f.startsWith('audio.') && !f.endsWith('.part'));
    if (r.err || !files.length) {
      if (/max-filesize|larger than max/i.test(r.out)) throw fail('media_too_large');
      throw fail('media_download_failed', r.err?.killed ? 'It took over 2 minutes.' : lastLine(r.out) || 'It gave no reason.');
    }
    const file = path.join(dir, files[0]);
    const { size } = await fs.stat(file);
    if (size > MEDIA_MAX_BYTES) throw fail('media_too_large', `(it's ${(size / 1024 / 1024).toFixed(1)} MB)`);
    const j = await groqTranscribe({ file, key, groqUrl, signal });
    const text = String(j?.text ?? '').trim();
    if (!text) throw fail('media_no_speech');
    return { text, language: String(j?.language ?? '') || 'unknown', duration: Number(j?.duration) || 0, host: u.hostname.replace(/^www\./, '') };
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
}

export const MEDIA_DESCRIPTION = 'Get the words spoken in a video or audio link (Instagram reels, YouTube, TikTok, X, podcasts …) as text. Use this, not web_fetch or open, whenever the user asks for a transcript, what is said, a summary or the content of a video/reel/clip link: web pages for videos have no text to read. Audio is sent to Groq with the user\'s own key.';

export const mediaTool = ({ groqKey, ...opts }) => ({
  name: 'transcribe_media',
  lite: true,
  description: MEDIA_DESCRIPTION,
  parameters: z.object({ url: z.string().describe('The video or audio link') }),
  executionMode: 'sequential',
  timeoutMs: 300_000,
  execute: async ({ url }, ctx) => {
    const t = await transcribeMedia(url, { ...opts, key: groqKey(), signal: ctx?.signal });
    return `Transcript (${t.language}, ${Math.round(t.duration)} s, from ${t.host}):\n${t.text}`;
  },
});
