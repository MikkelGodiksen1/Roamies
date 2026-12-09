// No unverified success claims: when a request changed something and the final reply says it worked, but no
// read-only call after the change showed the new state, the model gets one push-back (per request) to check it.
import os from 'node:os';
import { READ_ONLY_TOOLS } from './claudecode.mjs';
import { SAFE, classifyCommand } from './safety.mjs';

// Tools whose result already states the new state (or that only change Roamies' own things): no check needed after.
// act_in_app returns the window as it is after its steps; open says whether it launched.
export const SELF_VERIFYING = new Set(['arrange_screen', 'remember_commitment', 'update_commitment', 'forget_fact', 'snooze_reminder',
  'schedule_job', 'update_job', 'start_focus', 'stop_focus', 'draw', 'plan_steps', 'show_list', 'transcribe_media', 'send_agent',
  'pin_avatar', 'write_file', 'save_skill', 'forget_skill', 'install_skill', 'act_in_app', 'open']);

export const VERIFY_NUDGE = 'Before you tell me it worked: you changed something in this request but no tool result since shows the new state. Make one read-only check (a command that only reads, list_windows, read_window or a screenshot) and say what it shows, or say plainly that you couldn\'t confirm it. If what I named isn\'t in the output, say it wasn\'t found and list what was found; never swap in a similar name.';

const home = os.homedir();
const readOnlyCommand = (cmd) => { try { return classifyCommand(cmd, home, {}).level === SAFE; } catch { return false; } };

export function isReadOnly(name, args = {}, ro = readOnlyCommand) {
  if (READ_ONLY_TOOLS.has(name)) return true;
  return name === 'run_command' && ro(String(args?.command ?? ''));
}
export const isChange = (name, args = {}, ro = readOnlyCommand) => !isReadOnly(name, args, ro) && !SELF_VERIFYING.has(name);

// Letters on both sides, so Danish words (æ, ø, å) get proper word edges.
const words = (list) => new RegExp(`(?<![\\p{L}\\p{N}])(?:${list.join('|')})(?![\\p{L}\\p{N}])`, 'iu');
const SUCCESS = words([
  'done', 'all set', 'it worked', 'worked', 'turned (?:it |them )?(?:off|on)', 'switched (?:it |them )?(?:off|on)', 'closed', 'moved', 'arranged',
  'fixed', 'set up', 'enabled', 'disabled', 'deleted', 'removed', 'updated', 'changed', 'installed', 'restarted', 'stopped', 'started', 'killed', 'tiled',
  'færdig', 'klaret', 'gjort', 'slukket', 'tændt', 'lukket', 'flyttet', 'arrangeret', 'ordnet', 'fikset', 'rettet', 'slettet', 'fjernet',
  'opdateret', 'ændret', 'installeret', 'genstartet', 'stoppet', 'startet', 'sat op', 'slået (?:fra|til)', 'aktiveret', 'deaktiveret', 'det virkede', 'virker nu',
]);
const FAILURE = words([
  "couldn't", 'could not', "can't", 'cannot', "didn't", 'did not', "wasn't", 'was not', "isn't", 'failed', 'not found', 'unable', "couldn’t", "didn’t", "can’t",
  'no (?:such|matching)', 'kunne ikke', 'kan ikke', 'fandt ikke', 'ikke fundet', 'lykkedes ikke', 'mislykkedes', 'fejlede', 'blev ikke', 'virkede ikke', 'findes ikke',
]);
export const claimsSuccess = (text) => { const t = String(text ?? ''); return SUCCESS.test(t) && !FAILURE.test(t); };

const textOf = (m) => (typeof m.content === 'string' ? m.content : (m.content ?? []).filter((p) => p.type === 'text').map((p) => p.text).join(''));

// messages: this request's messages (from its user message on).
export function needsVerify(messages, ro = readOnlyCommand) {
  const failed = new Set();
  for (const m of messages) if (m.role === 'tool') for (const r of m.content ?? []) if (r.isError) failed.add(r.toolCallId);
  let changed = false, checked = false;
  for (const m of messages) {
    if (m.role !== 'assistant' || typeof m.content === 'string') continue;
    for (const p of m.content ?? []) {
      if (p.type !== 'tool_call') continue;
      if (isChange(p.name, p.args, ro)) { changed = true; checked = false; }
      else if (changed && isReadOnly(p.name, p.args, ro) && !failed.has(p.id)) checked = true;
    }
  }
  const last = [...messages].reverse().find((m) => m.role === 'assistant');
  return changed && !checked && !!last && claimsSuccess(textOf(last));
}

// begin(start) before each request with the message count then; followUp(messages) when the model would stop.
export function createVerifyGuard({ ro = readOnlyCommand, onNudge = () => {} } = {}) {
  let start = 0, armed = false;
  return {
    begin(n) { start = n; armed = true; },
    followUp(messages) {
      if (!armed || !needsVerify(messages.slice(start), ro)) return null;
      armed = false;
      onNudge();
      return [{ role: 'user', content: VERIFY_NUDGE, provenance: { source: 'runtime', kind: 'completion_gate', visibility: 'hidden' } }];
    },
  };
}
