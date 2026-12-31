// The chain_* MCP tools (juancode-dbo.10): the Oracle lists, reads, creates, tags into,
// untags from and closes chains — named cross-project groups of sessions, tracked PRs,
// beads issues and Linear tickets. The daemon keeps the book; every body here is a
// chains.ts call, the same one Telegram's /chains makes.

import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import {
  chainAdd,
  chainClose,
  chainCreate,
  chainCreateNamed,
  chainListText,
  chainRemove,
  chainShowText,
  defaultChainDeps,
  readBook,
  type ChainDeps,
} from "./chains.ts";
import { ok, tool, type ToolResult } from "./tool-result.ts";
import { chainSetEpic } from "./chain-epic.ts";
import { setChainEpic } from "./native-events.ts";
import { issueTypeIn } from "./oracle.ts";
import {
  ATTACHMENT_KINDS,
  CHAIN_NOTE_KINDS,
  chainBriefFor,
  chainNotesFor,
  postChainNote,
} from "./chain-notes.ts";

const slug = z.string().min(1).describe("The chain UUID (or a legacy slug)");

const member = {
  kind: z
    .enum(["session", "tracked_pr", "beads", "linear", "note"])
    .describe(
      "What the item is: an agent or Oracle session, a tracked PR, a beads issue, a Linear ticket, or a standalone note (note_create), not an entry in the chain's own notes log",
    ),
  ref: z
    .string()
    .min(1)
    .describe(
      "The item's id: a session id (or unique prefix, from oracle_list_sessions), a PR's tracked key '<absolute repo path>#<number>' (or just the number with prCwd), a beads id like 'juancode-dbo.10', a Linear identifier like 'ENG-123', or an exact note id from note_search",
    ),
  prCwd: z
    .string()
    .optional()
    .describe(
      "For kind tracked_pr given by number: the absolute path of the repo checkout it is tracked under",
    ),
};

/** A tool body that answers in words, with a refusal or a thrown error as `isError`. */
function answer<A>(body: (args: A) => Promise<string>): (args: A) => Promise<ToolResult> {
  return (args) => tool(async () => ok(await body(args)))();
}

/** Bind the chain tools. `deps` is resolved per call, so a test can hand in a fake. */
export function registerChainTools(
  server: McpServer,
  deps: () => ChainDeps = defaultChainDeps,
): void {
  server.registerTool(
    "chain_list",
    {
      title: "List chains",
      description:
        "List the chains — named groups that tag related sessions, PRs, beads issues and Linear tickets across projects — with a member count per kind and the id that chain_show and chain_add take as slug. Active ones by default.",
      inputSchema: {
        state: z
          .enum(["active", "inactive", "all"])
          .optional()
          .describe("Which chains: active (default), inactive (closed), or all"),
      },
    },
    answer(async (args) => chainListText(await readBook(deps()), args.state ?? "active", true)),
  );

  server.registerTool(
    "chain_show",
    {
      title: "Show one chain",
      description:
        "Everything in one chain, grouped by kind: its sessions with project, provider and live status (working, waiting for input, idle, exited), its PRs, beads issues and Linear tickets; then its open handoffs as next actions (owner, issue, summary, evidence, and whether the owner is working, stalled, on hold or unknown) and how many are closed. Use for 'what's going on in <chain>'.",
      inputSchema: { slug },
    },
    answer((args) => chainShowText(deps(), args.slug)),
  );

  server.registerTool(
    "chain_create",
    {
      title: "Create a chain",
      description:
        "Create an empty active chain with a display name and generated UUID. Use name for new chains; slug is accepted for legacy callers. Use the returned ID with chain_add.",
      inputSchema: { name: z.string().trim().min(1).max(200).optional(), slug: slug.optional() },
    },
    answer((args) => {
      if (args.name) return chainCreateNamed(deps(), args.name);
      if (args.slug) return chainCreate(deps(), args.slug);
      throw new Error("Provide a chain name.");
    }),
  );

  server.registerTool(
    "chain_add",
    {
      title: "Tag an item into a chain",
      description:
        "Put a session (your own Oracle session included), tracked PR, beads issue or Linear ticket into a chain. An item is in at most one chain, so this MOVES it out of any other chain it was in. title/url are a snapshot shown beside the item — worth giving for beads and Linear refs, which the daemon cannot look up.",
      inputSchema: {
        slug,
        ...member,
        title: z.string().optional().describe("A short human title to show for the item"),
        url: z.string().optional().describe("A link to the item"),
      },
    },
    answer(({ slug, ...item }) => chainAdd(deps(), slug, item)),
  );

  server.registerTool(
    "chain_remove",
    {
      title: "Untag an item from its chain",
      description:
        "Take a session, tracked PR, beads issue or Linear ticket out of its chain. The item itself is untouched. Pass slug to remove it only if it is still in that chain.",
      inputSchema: {
        ...member,
        slug: slug.optional().describe("Only remove it if it is in this chain"),
      },
    },
    answer((args) => chainRemove(deps(), args)),
  );

  server.registerTool(
    "chain_close",
    {
      title: "Close a chain",
      description:
        "Mark a chain inactive once its work is done. Members stay tagged and nothing is deleted; it drops out of chain_list's default view.",
      inputSchema: { slug },
    },
    answer((args) => chainClose(deps(), args.slug)),
  );

  const noteTarget = {
    chain: z.string().optional().describe("The chain's UUID, slug or name"),
    fromSessionId: z
      .string()
      .optional()
      .describe(
        "Or the session writing/reading: its juancode id, a unique prefix, or your CLI session id (CLAUDE_CODE_SESSION_ID / CODEX_THREAD_ID). The chain is the one that session is in.",
      ),
  };

  server.registerTool(
    "chain_note",
    {
      title: "Add a note to a chain",
      description:
        "Append to a chain's notes (not the standalone notes of note_create), the running log the user reads beside the chain graph. kind 'note' (default) records a request, decision or finding so it is not lost while the swarm works; kind 'summary' replaces the chain's headline status — keep it short and current; kind 'context' is shared context every new member reads first; kind 'handoff' is what you leave the next session. attachments point at files, tickets, PRs, URLs or images. asHuman marks it as written by the user (for relaying their words).",
      inputSchema: {
        ...noteTarget,
        text: z.string().trim().min(1).max(8000),
        kind: z.enum(CHAIN_NOTE_KINDS).optional(),
        asHuman: z.boolean().optional(),
        attachments: z
          .array(z.object({ kind: z.enum(ATTACHMENT_KINDS), ref: z.string().trim().min(1) }))
          .max(20)
          .optional(),
      },
    },
    answer(async (args) => {
      const { chain, note } = await postChainNote(deps(), args);
      return `Added ${note.kind} to "${chain.name ?? chain.slug}".`;
    }),
  );

  server.registerTool(
    "chain_notes",
    {
      title: "Read a chain's notes",
      description:
        "The chain's latest summary and its recent notes, oldest first. Read before starting or handing off work in a chain so the user's requests are seen. kind narrows to one kind, e.g. 'context' for the chain's shared context.",
      inputSchema: {
        ...noteTarget,
        limit: z.number().int().min(1).max(200).optional(),
        kind: z.enum(CHAIN_NOTE_KINDS).optional(),
      },
    },
    answer((args) => chainNotesFor(deps(), args, args.limit, undefined, args.kind)),
  );

  server.registerTool(
    "chain_set_epic",
    {
      title: "Link the epic you created to your chain",
      description:
        "For an orchestrator started from a goal: once you have created the beads epic for that goal, link it to your own chain so the app shows its tickets and progress. Only the chain's orchestrator can, the epic must exist in your project, retrying with the same epic is harmless, and a chain that already has a different epic is never changed.",
      inputSchema: {
        epic: z.string().trim().min(1).describe("The epic's beads id, e.g. 'juancode-hd99'"),
        fromSessionId: z
          .string()
          .trim()
          .min(1)
          .describe(
            "Your session id: juancode id, unique prefix, or CLI session id (CLAUDE_CODE_SESSION_ID / CODEX_THREAD_ID)",
          ),
      },
    },
    answer((args) =>
      chainSetEpic(
        { sessions: deps().sessions, issueType: issueTypeIn, setEpic: setChainEpic },
        args,
      ),
    ),
  );

  server.registerTool(
    "chain_brief",
    {
      title: "Read a chain's brief",
      description:
        "The chain's name and the brief the user wrote for it: what the chain is for. Read it when you start work in a chain. Pass fromSessionId (your session id) to get your own chain.",
      inputSchema: noteTarget,
    },
    answer((args) => chainBriefFor(deps(), args)),
  );
}
