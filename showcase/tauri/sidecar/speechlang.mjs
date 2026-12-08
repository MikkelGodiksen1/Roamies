// The languages talking can be recognised in (macOS), and Danish's trip to Groq: Apple won't install a Danish
// speech model (#227), so Danish takes are sent to Groq's Whisper with the user's own key (Keychain, account "groq").

// 'auto' follows the Mac's own language list (and goes to Groq too when Danish is first there).
export const SPEECH_LANGS = ['auto', 'en-US', 'da-DK', 'ar-SA', 'he-IL', 'es-ES', 'fr-FR', 'de-DE', 'it-IT', 'pt-BR', 'ja-JP', 'ko-KR', 'zh-CN', 'hi-IN'];

// The Keychain account the key is kept under.
export const GROQ_SECRET = 'groq';

// What the helper settled on, as kept and logged: only these fields, so nothing else it sends can reach the log.
export const langInfoFrom = (m) => ({ id: String(m?.id ?? ''), engine: String(m?.engine ?? ''), online: !!m?.online, groqKey: !!m?.groqKey });

// Each Groq failure, said plainly. A take never falls back to English and never hangs: one of these is said instead.
const GROQ_SAYS = {
  groq_key_missing: 'Danish speech is turned into text by Groq, and there\'s no Groq key on this Mac. Save one, or pick another language on the Listening page.',
  groq_key_invalid: 'Groq turned down the saved key, so I couldn\'t turn your Danish into text. Check your Groq key.',
  groq_offline: 'I couldn\'t reach Groq to turn your Danish into text. Check your internet and try again.',
  groq_timeout: 'Groq didn\'t answer within 20 seconds, so your Danish wasn\'t turned into text. Try again.',
  groq_rate_limited: 'Groq says too many requests right now. Wait a moment and try again.',
  groq_server: 'Groq is having trouble right now, so your Danish wasn\'t turned into text. Try again in a moment.',
  groq_failed: 'Groq couldn\'t turn your Danish into text. Try again.',
};
export const isGroqError = (code) => typeof code === 'string' && code.startsWith('groq_');
export const groqMessage = (code) => GROQ_SAYS[code] ?? GROQ_SAYS.groq_failed;
