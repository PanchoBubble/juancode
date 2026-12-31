# Architecture section: plan (juancode-mwep, 2026-12-31)

**Status: a plan.** The owner decided on 2026-12-31 that Architecture is its own tab, and the empty tab is
already on main (juancode-mwep.1, tab with project picker and empty state). Nothing else here is approved
to build.

The goal is a section for planning how systems are built: diagrams stored per project, different
approaches to the same problem, comments, and changes made by hand or by an agent, as in Designs.
Diagrams follow the [C4 model](https://c4model.com/): the same system seen as a whole (context),
then its running parts (containers), then what is inside one part (components).

## Recommendation

**Use LikeC4, shown on our own page inside the Architecture tab, reusing the Designs list, chat and
session links.**

- The architecture is a text file in the project. One model gives every level, so a box renamed once
  is renamed everywhere, and agents edit it with their normal file tools.
- Hand edits survive. Moving a box is built in. Adding, renaming, connecting and deleting are not in
  LikeC4's editor, but its library can do the file changes, and we tried each one.
- Approaches are built in too: each is a named change to the model, and LikeC4 draws it over today's
  picture, green for added and red for removed.

| Scope                                                             | Size (estimate)      |
| ----------------------------------------------------------------- | -------------------- |
| First slice: view, zoom, all hand edits, ask an agent in the chat | **about 5 sessions** |
| Full: plus comments on boxes, approaches, juancode's own model    | **8 to 9 sessions**  |

![An approach over today's model: the queue is added, the direct relation to Telegram is removed](design/architecture-section/approach-compare.png)

_From the trial: the approach "a durable queue" over a small model of juancode, drawn by LikeC4 on a
throwaway page of ours._

## What a hand edit means in each option

This was the deciding question. "Tried" means we did it and checked the file afterwards.

|                        | LikeC4 (recommended)                                      | Structurizr                                      | C4 shapes in a `.fig`                          |
| ---------------------- | --------------------------------------------------------- | ------------------------------------------------ | ---------------------------------------------- |
| Move a box             | Tried: saved beside the model, one file per view          | Tried: saved to `workspace.json`, not the source | Works today in Designs                         |
| Rename a box           | Tried through its library: one text change                | Its editor has layout tools only                 | Works, in that picture only                    |
| Add a box or relation  | Tried through its library: inserted in the right place    | Its editor has layout tools only                 | Works, in that picture only                    |
| Delete a box           | Tried: removes its relations too, and can list them first | Its editor has layout tools only                 | Works, in that picture only                    |
| Relations follow boxes | Yes                                                       | Yes                                              | Tried through the sidecar: the line stayed put |
| One model, many levels | Yes                                                       | Yes                                              | No, each level is a separate drawing           |

How a moved box in LikeC4 holds up when the model changes later (tried, positions read back from disk):

| Later change               | The box you placed                                                                     |
| -------------------------- | -------------------------------------------------------------------------------------- |
| Its title changes          | Stays                                                                                  |
| Another box is added       | Stays. **The new box is hidden until you press "Sync with latest"**, which keeps yours |
| Another box is removed     | Stays; the removed one is marked                                                       |
| Its id changes in the text | **Position lost.** So we only ever rename titles, and agents are told the same         |

## Why the others lose

- **Structurizr**: the owner could move boxes and nothing else. It is also a separate Java server
  (about 370 to 450 MB in Docker here) with its own pages, not a component for ours.
- **`.fig` shapes**: the cheapest start, and everything about commenting already works. But there is no
  model behind the drawing. Renaming a part means finding it on every level, and nothing can say what
  differs between two approaches.
- **Others, read about only**: [tlDiagram](https://github.com/Mertcikla/tld) (Apache-2.0) and
  [Scryer](https://github.com/aklos/scryer) (alpha, derives its map from code and tests) are whole apps
  of their own. [Bausteinsicht](https://github.com/docToolchain/Bausteinsicht) syncs a model with
  draw.io, which would be a second editor. None fits inside juancode better than LikeC4.

## How it works for the owner

- **Browse**: the Architecture tab lists each project's topics, like Designs lists files.
- **Zoom**: click into a box to open its level; a trail at the top goes back.
- **Edit by hand**: drag, add, connect, rename, delete.
- **Ask an agent**: the same chat as Designs. The agent edits the file and the picture updates.
- **Comment**: on a box or a relation. It follows the box when it moves or is renamed.
- **Compare**: switch between Today and each approach, and mark one as chosen.

## Files

```text
<project>/architecture/<topic>/
  model.c4              what the system is today
  approaches/<name>.c4  one file per approach: title, why, what it adds and removes
  .likec4/*.snap        positions of boxes placed by hand, one file per view
  review.json           comment threads, and which approach is chosen
  decisions.md          written when an approach is merged: the options and the reason
```

- All of it is committed with the project and lands on main the way designs do.
- **Chosen is a mark.** Merging the approach into `model.c4` is a separate step, for when it is built.
  LikeC4 deletes the approach's title and description when it merges, so we copy them to
  `decisions.md` first.
- Two approaches that touch the same boxes get a warning from LikeC4. For alternatives that is normal.
- An approach can add and remove. It cannot change an existing relation, only remove and add one. For
  a completely different system, use a second topic.
- Comments use the element's id (`juancode.sidecar`), never coordinates.

## How agents work on it

They edit the `.c4` files directly. We add one tool, `architecture_check`, that returns errors with file
and line and links the session to the doc, plus a short skill. LikeC4's own MCP server is not needed.
LikeC4's command-line check cannot be used as it is: it fails whenever a view arranged by hand is
missing a new box.

## Its own tab, on shared parts

The owner chose a separate tab. It should still share the code behind Designs: showing architecture docs
through the same list, chat and web view costs about one session, while a second copy of those would cost
3 or more and have to be maintained twice. A group inside the Designs list would have saved about half a
session.

## What is reused and what is new

| Part of Designs                             | For Architecture                                                                                                  |
| ------------------------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| Project list, unseen marks, live events     | Reused. The sidecar answers the same routes, with views in place of frames                                        |
| Session links, chat log, delivery, hand off | Reused as they are                                                                                                |
| Chat turn text, comment storage             | Tied to `.fig` in `design-chat.ts` (`turnPrompt`, `addFrameComments`, `answerComments`); needs a version per kind |
| Web view host (`DesignCanvasHost.swift`)    | Reused; its page address is fixed today and becomes a setting                                                     |
| Canvas page (`apps/design-canvas`)          | Not reusable: it is OpenPencil's editor. A new small React page                                                   |
| Live room, picture view, components, states | Not used                                                                                                          |
| Old chain graph (`ChainGraphView.swift`)    | Not used; LikeC4 already lays out and draws                                                                       |

## Memory and load time

Trial page in an off-screen `WKWebView` on this Mac, with a six-box view. The live canvas figures are
from `designs-live-canvas-evaluation.md`, for its 633-layer design.

|                                | Architecture trial                                   | Live design canvas   |
| ------------------------------ | ---------------------------------------------------- | -------------------- |
| Page load to picture shown     | 0.3 to 0.6 s                                         | 1.0 to 1.7 s         |
| Web process memory             | 182 to 188 MB                                        | about 0.4 GB         |
| Built page on disk             | 2.8 MB                                               | 34 MB                |
| Node process with a model open | about 250 MB in all; 316 MB with a 260-element model | sidecar about 0.5 GB |

A 260-element model with 11 views opened and laid out in 0.4 s in Node. That size was not tried in the
web view, and graphics memory was not measured.

## Phases and tickets

None of these is approved to build yet.

**First slice (about 5 sessions).** Done when the owner opens juancode's model, rearranges and edits it by
hand, asks an agent for a change in the chat, and sees both survive a restart.

1. juancode-mwep.2: the sidecar opens architecture folders and serves them through the design routes
2. juancode-mwep.3: the canvas page, with views, zoom between levels and moving boxes
3. juancode-mwep.4: the Architecture tab shows the docs, with list, canvas and chat
4. juancode-mwep.5: agents edit the files (check tool, chat instructions, skill)
5. juancode-mwep.6: add, rename, connect and delete by hand

**Then (3 to 4 sessions).**

- juancode-mwep.7: comments attached to boxes and relations
- juancode-mwep.8: approaches (compare, mark as chosen, merge)
- juancode-mwep.10: juancode's own architecture as the first real model
- juancode-mwep.9: edit inside an approach by hand. Untested, so it starts with a short trial

## Risks

- **LikeC4 moves fast**: 1.59.2 to 1.62.0 took five months. The calls we need for adding, renaming and
  deleting are public in the package but are not its main advertised use. Pin the exact version and
  keep tests on those edits. The files stay plain text whatever happens.
- **Owner and agent editing the same file at once.** There is no shared live copy as in Designs. The
  sidecar must re-read the file before every hand edit. Two edits in the same instant were not tried.
- **Position files are large** (about 8 KB for a six-box view) and will conflict if two branches
  rearrange the same view. The positions can be thrown away and laid out again.
- **Uncommitted hand edits** sit in the main checkout until someone commits them, as with designs.
- **LikeC4's own dev server is not used**: with `OLLAMA_HOST` set, it tried to install an npm package by
  itself. The library did not.
- LikeC4 needs Node 22.24 or later; the repo asks for 22 or later.

## Left out

- Drawing diagrams from code automatically, or checking that code matches the diagram.
- Live cursors and two people editing at once.
- PNG export and phone screens. LikeC4's image export needs a separate browser install.
- LikeC4's deployment and step-by-step views. They work in the files; we add no controls for them.
- Converting `.fig` diagrams.

## Tried, and only read

**Tried** (LikeC4 1.62.0, scratch folder, a small model of juancode; nothing added to the repo):

- Moving a box in LikeC4's app and on our own page, then reading the position back from disk.
- Adding, renaming and deleting through the library. Comments and formatting in the file were kept, and
  a bad edit was refused with the file restored.
- Later model changes against saved positions, "Sync with latest", comparing and applying an approach,
  and two approaches that overlap.
- Our page under a policy that allows only our own server.
- Structurizr's editor in Docker: a saved layout left the source file unchanged.
- A connector in a `.fig` through the sidecar's code, before and after moving its box. Dragging the box
  on the live canvas was not tried, and may behave differently.

**Not tried**: the page inside juancode itself, trackpad feel, undo of hand edits, comments on the
page, editing inside an approach, and views with many boxes on screen.

## Questions for the owner

1. Should the first version include all hand edits, or only moving boxes? Recommended: all of them,
   since editing by hand was part of the request. Leaving them out saves about one session.
2. When an approach is marked as chosen, should the main diagram change at once? Recommended: no. It
   keeps showing what exists, and the approach is merged when it is built.
