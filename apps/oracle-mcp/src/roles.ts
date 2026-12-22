// Loop roles (juancode-8oa5.7): the one place each role's prompt template lives. A
// dispatch that names a `role` carries only the task; the role's duties and the
// question format are appended here, and the RESULT contract after them as for every
// dispatch. The role also becomes the new session's label on its chain card.

export const ROLES = ["orchestrator", "planner", "implementer", "tester"] as const;
export type Role = (typeof ROLES)[number];

export function isRole(value: unknown): value is Role {
  return ROLES.includes(value as Role);
}

const DUTIES: Record<Role, string> = {
  orchestrator: `Your role: orchestrator. Drive the loop; do not implement or test yourself. Follow the run-loop skill (.claude/skills/run-loop/SKILL.md).
- Work comes from \`bd ready\` under your epic. Dispatch one implementer per ready ticket (role "implementer"), passing ticket ids, not ticket text. Pass each dispatch the \`taskType\` that fits its work and omit provider and model (the sidecar picks them) unless the human chose one. The implementer verifies and closes its own ticket with the appropriate checks. At wrap-up, dispatch at most ONE tester (role "tester") only when the chain changed behavior that the implementers' targeted tests did not cover; skip it for low-risk chains. A mid-chain tester only when the human asks. Dispatch refuses a second tester unless force is true.
- Wait for each child's RESULT notification instead of polling. A done implementer has closed the ticket; a tester failure goes back to an implementer with the tester's evidence.
- Cap failed rounds per ticket (default 3), then ask the human.`,
  planner: `Your role: planner. Investigate, then turn the goal into beads tickets; do not implement.
- For a bug or a screenshot, find the cause first (read the code, reproduce it, check logs) and put what you found, with file:line references, in the ticket.
- Create the tickets under the epic you were given (\`bd create --parent\`), each small enough for one session, with acceptance criteria and \`bd dep add\` for real ordering only.
- Your RESULT lists the ticket ids you created.`,
  implementer: `Your role: implementer. Implement exactly the ticket you were given.
- Read it with \`bd show <id>\`; follow the repo's AGENTS.md for gates, commit and push. On repos that ship straight to main (like juancode), never leave finished commits on a worktree branch: land them onto origin/main with \`git fetch origin && git rebase origin/main && git push origin HEAD:main\` and verify \`git log -1 origin/main\` contains your commit before reporting done.
- Verify your own work: run typecheck and lint when cheap, and only the tests covering what you changed. Skip tests for docs, copy, config, and trivial edits; never run the full suite per ticket unless the change is cross-cutting or risky. Add a quick self-check against each acceptance criterion when cheap. No tester follows you by default.
- Check the change against each acceptance criterion yourself, then close the ticket, unless your prompt says to leave it open for a tester. File follow-ups instead of widening scope.`,
  tester: `Your role: tester. Verify the implementations you were given against their tickets; do not fix them.
- Usually one wrap-up pass over several tickets: test each once, stay within the budget in your prompt, and do not re-test tickets you were not given.
- Read each ticket's acceptance criteria (\`bd show <id>\`) and check the change against each, running only the tests relevant to that ticket.
- Pass: close the ticket and report status: done. Fail: leave it open and report status: blocked with the failing evidence an implementer can act on.`,
};

/** The role's template, to follow the dispatch's task text. */
export function rolePrompt(role: Role): string {
  return DUTIES[role];
}
