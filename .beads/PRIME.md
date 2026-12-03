# Beads workflow

Track all work in `bd`, not TodoWrite or markdown TODOs. Never `bd edit` (opens $EDITOR).
Commit/push/merge authority: follow the repo CLAUDE.md, not bd defaults.

- `bd ready` / `bd show <id>` / `bd list --status=open`: find and read work
- `bd create --title=… --description=… --type=task|bug|feature --priority=0-4 [--parent=<id>]` (priority is a number: 0 critical, 2 medium, 4 backlog)
- `bd update <id> --claim`, `bd update <id> --notes=…`
- `bd close <id>... [--reason=…]`
- `bd dep add <issue> <depends-on>`
- `bd remember "…"` / `bd memories <kw>` / `bd forget <key>`: persistent notes (not MEMORY.md)
- `bd human <id>`: flag for a human decision

Create the issue before coding; close it when done. `bd prime` re-prints this.
