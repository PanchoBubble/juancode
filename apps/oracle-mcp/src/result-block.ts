// The short RESULT block every dispatched child ends with. Notifications carry
// only this block instead of the child's whole last message.
// Every dispatch carries this, so the chain_ask line reaches role-less children too.
// The app also lists a reply ending in a "Questions for you:" list in Needs you
// (juancode-245v), but only chain_ask carries options and pings the phone.
export const RESULT_CONTRACT = `Every question for the human goes through the chain_ask tool (question, 2-4 options, the one you recommend, what stays blocked), including one a session you dispatched passes up to you; then stop, and the answer arrives as your next input. If chain_ask refuses because you are not in a chain, end your reply with a "Questions for you:" heading followed by a numbered list of the questions, so it still reaches the human's Needs you list. The human reads each question apart from your reply, often while busy elsewhere: never refer to items by number ("do 1, 2 and 4?"), name them; make every option say what happens if picked; give a ticket id with what the work is, a PR with its title.

Wherever you mention a ticket id (RESULT, chain notes, commit body), follow it with a few words saying what it is about, e.g. "juancode-slz1 (cleanup of resurrected sessions)"; the owner cannot decode bare ids.

When you finish, end your final message with exactly this block (max 15 lines):
RESULT
status: done|blocked|question
changed: what changed (files, commit sha)
verified: how you verified it
ticket: <ticket id or none>`;

const MAX_LINES = 15;
const MAX_CHARS = 1500;

/** The last `RESULT` block in `text` (a line of just `RESULT`, followed by a
 *  `status:` line), capped; null when the child did not follow the contract. */
export function extractResultBlock(text: string): string | null {
  const lines = text.split("\n");
  const start = lines.findLastIndex((l) => /^[\s*#]*RESULT[\s*:]*$/.test(l));
  if (start < 0) return null;
  const block = lines
    .slice(start, start + MAX_LINES)
    .map((l) => l.trimEnd())
    .join("\n")
    .trim();
  return /^status:/im.test(block) ? block.slice(0, MAX_CHARS) : null;
}
