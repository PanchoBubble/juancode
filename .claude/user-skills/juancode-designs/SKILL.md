---
name: juancode-designs
description: Make UI designs, mockups, wireframes or design variants as .fig docs in juancode's Designs panel, through the oracle design_* MCP tools. Use whenever the user asks for a design, mockup, variants, "show me what X could look like", or to change an existing design, in any project. Never a claude.ai artifact/canvas or an HTML page.
---

# juancode-designs

A design for the owner is a `.fig` file under `<project>/designs/`, made and edited with
the oracle sidecar's `design_*` MCP tools. The owner reviews it in juancode's Designs panel,
which lists `<main checkout>/designs/**/*.fig`, and comments there. Do not make a claude.ai
artifact, a Design canvas, an HTML/SVG mockup, or an image file instead. If you are unsure
whether the request is a design, ask rather than reaching for another medium.

## Tools

`design_docs {project}`, `design_frames {path}`, `design_tools {name?}`,
`design_call {path, tool, args, fromSessionId}`, `design_comments {path, frame}`
(server `oracle`, `http://127.0.0.1:4281/mcp`; Claude Code: load them with ToolSearch
`select:mcp__oracle__design_docs,mcp__oracle__design_frames,mcp__oracle__design_tools,mcp__oracle__design_call,mcp__oracle__design_comments`).
Paths are absolute. If the tools are not connected, say so and ask; do not fall back to
another medium. Full reference: juancode `apps/oracle-mcp/README.md`, "Design docs".

Pass `fromSessionId` on every edit (`$CLAUDE_CODE_SESSION_ID`, `$CODEX_THREAD_ID`, or your
juancode session id): the panel links the doc to you and routes the owner's comments to you.

## Where the file goes

- `<checkout>/designs/<topic>.fig`, where `<checkout>` is the git root you are working in
  (`git rev-parse --show-toplevel`). Kebab-case topic, e.g. `designs/agent-map-dense-list.fig`.
- Change an existing design in place rather than forking a new file; `design_docs` lists them.
- New doc: copy this skill's empty seed and edit it:
  `cp ~/.agents/skills/juancode-designs/blank.fig <checkout>/designs/<topic>.fig`
  (same file under `~/.claude/skills/juancode-designs/`). Do not clone another design and
  delete its frames. Never copy a `*.fig.regions.json` (comment regions of another doc).
- Do not write into the owner's main checkout from a worktree: an untracked or modified
  copy there makes their next `git pull` fail. Land it instead (below).

## Naming frames and variants

- One design per file; one top-level frame per screen or variant.
- States/variants of one screen go in one top-level Section, or are named
  `Screen / Variant` (`Dense list / A · compact`, `Header / now`, `Header / proposed`):
  the panel shows them as one screen with switchable states.
- Name variants for what differs, not just A/B/C. Use real content from the product.

## Verify

Export every frame you made or changed with `design_call` `export_image` and look at it:
clipped text, overlaps, empty frames, wrong fonts. Fix what you see before reporting.

## Landing it so the owner sees it

The panel reads the owner's **main checkout**, not your worktree. In the main checkout
itself you are done once the file is saved. From a worktree or branch:

1. Commit `designs/<topic>.fig` (and its `.fig.regions.json` if the doc has comments)
   and land it on the default branch the way the project ships (juancode: push to `main`).
2. Fast-forward the owner's main checkout so the panel shows it without a manual pull:

   ```sh
   main=$(dirname "$(cd "$(git rev-parse --git-common-dir)" && pwd)")
   def=$(git -C "$main" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##'); def=${def:-main}
   [ "$(git -C "$main" branch --show-current)" = "$def" ] \
     && git -C "$main" pull --ff-only --no-rebase -q origin "$def"
   ```

   `--ff-only` changes nothing if the owner's checkout is on another branch, has diverged,
   or has local edits to the same files. Never stash, reset or force there; if it refuses,
   say so in your report ("run `git pull` in <main>").

3. If the owner asked for the design but not to land it, ask before pushing; until it
   lands the panel cannot show it.

## Report

Name the file (`designs/<topic>.fig`), each frame/variant by name with a line on what it
tries, the commit, and whether the main checkout was fast-forwarded. Say "open it in the
Designs panel"; do not paste exported images as the deliverable.

## Global installation

Once, from the main juancode checkout (keep an existing link that already points here):

```bash
mkdir -p "$HOME/.claude/skills" "$HOME/.agents/skills"
ln -s "$PWD/.claude/user-skills/juancode-designs" "$HOME/.claude/skills/juancode-designs"
ln -s "$PWD/.claude/user-skills/juancode-designs" "$HOME/.agents/skills/juancode-designs"
```

`~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md` point design asks at this skill (OpenCode
reads `~/.claude/CLAUDE.md` when it has no `~/.config/opencode/AGENTS.md`). OpenCode also
needs the `oracle` MCP server in `~/.config/opencode/opencode.jsonc` for the `design_*`
tools. Start a new CLI session after changing global instructions.
