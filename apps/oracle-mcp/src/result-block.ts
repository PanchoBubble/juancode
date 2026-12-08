// The short RESULT block every dispatched child ends with. Notifications carry
// only this block instead of the child's whole last message.
// Every dispatch carries this, so the chain_ask line reaches role-less children too: a
// question asked only in prose never shows in the owner's Needs you panel.
export const RESULT_CONTRACT = `If you are blocked on a decision only the human can make (including one a session you dispatched passes up to you), call the chain_ask tool (question, 2-4 options, the one you recommend, what stays blocked), then stop; the answer arrives as your next input. A question asked only in your reply or RESULT block does not reach the human's Needs you list.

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
