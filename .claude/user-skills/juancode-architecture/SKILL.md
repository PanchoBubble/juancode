---
name: juancode-architecture
description: Draw or change a project's architecture diagrams (C4 levels, LikeC4 .c4 files) shown in juancode's Architecture tab, and check them with the oracle architecture_check tool. Use when the user asks for an architecture diagram, to add or change a component, container or system on one, to sketch approaches to how something should be built, or when a chat turn comes from the Architecture tab.
---

# juancode-architecture

A project's architecture is text in the project, written in [LikeC4](https://likec4.dev) and
drawn by juancode's Architecture tab. Edit the `.c4` files with your normal file tools. Do not
make a `.fig`, a Mermaid block or an HTML page instead.

## Folder

```text
<project>/architecture/<topic>/
  model.c4              what the system is today (the tab lists a topic by this file)
  approaches/<name>.c4  one file per approach
  .likec4/*.snap        where the owner dragged boxes, one file per view
```

Kebab-case topic. Every `.c4` file in the folder is part of the same model. A completely
different system is a second topic.

- **Never add a `likec4.config.*` file or a symlink.** LikeC4 runs config files as code, so
  juancode refuses to open a folder that holds one.
- **Leave `.likec4/` alone.** Positions are stored by element id and view id.

## C4 levels

One model, one view per level, each zooming into a box of the level above:

- **context**: the system, the people who use it, the systems around it (`view index`)
- **containers**: its running parts, apps, services, stores (`view containers of <system>`)
- **components**: what is inside one container (`view <name> of <system>.<container>`)

`architecture/juancode/model.c4` in the juancode repo is a complete small example:
`specification` (the element kinds), `model` (elements, nested, then relations
`a -> b 'label' 'technology'`) and `views` (`include *`).

## Ids are permanent

`queue = component 'Queue'`: `queue` is the id, `'Queue'` the title. **To rename, change the
title, never the id** (nor a view's id). A changed id loses the hand-placed position of the
box, and moving an element into another parent changes its full id too.

## Approaches

Only when asked to propose or compare ways to build something; a plain "add a queue" edits
`model.c4`. One file per approach, holding one `diff` block over the model:

```likec4
diff queue 'A durable queue' {
  description 'Why: pings must survive a restart'
  add {
    extend juancode.sidecar {
      queue = component 'Queue' 'Keeps pings on disk'
    }
    juancode.sidecar.bridge -> juancode.sidecar.queue 'Writes to'
  }
  remove {
    juancode.sidecar.bridge -> telegram 'Pings and receives replies'
  }
}
```

Name a removed relation with its title, exactly as the model has it. An approach cannot change
a relation: remove it and add the new one. The tab does not draw approaches yet, so say what
each one adds and removes in your reply.

## Check

After editing, run the oracle MCP tool `architecture_check {path: <absolute model.c4>,
fromSessionId}` (Claude Code: ToolSearch `select:mcp__oracle__architecture_check`).
`fromSessionId` is `$CLAUDE_CODE_SESSION_ID`, `$CODEX_THREAD_ID` or your juancode session id;
it links the diagram to you. Fix every error (file and line), read the warnings, and confirm the
added, changed and removed views are the ones you meant. A new box only shows in a view whose
`include` rules reach it. Do not use `likec4 validate`: it fails whenever a view arranged by hand
is missing a new box. If the tool is not connected, say so.

## Landing it so the owner sees it

The tab reads the owner's **main checkout**. A chat turn names a folder: edit that one, and
leave committing to the owner unless asked. Otherwise, from a worktree or branch, do the same
steps as for a design (`juancode-designs`, "Landing it so the owner sees it"): commit
`architecture/<topic>/`, land it on the default branch, then fast-forward the main checkout with
`git pull --ff-only`; never stash, reset or force there. If it refuses, say so.

## Global installation

Once, from the main juancode checkout (keep an existing link that already points here):

```bash
mkdir -p "$HOME/.claude/skills" "$HOME/.agents/skills"
ln -s "$PWD/.claude/user-skills/juancode-architecture" "$HOME/.claude/skills/juancode-architecture"
ln -s "$PWD/.claude/user-skills/juancode-architecture" "$HOME/.agents/skills/juancode-architecture"
```

Start a new CLI session afterwards.
