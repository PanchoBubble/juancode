import { afterEach, describe, expect, it } from "vitest";
import { readTrustRules, TrustGate, type TrustRules } from "./assistant-gate.ts";

const SLACK = "mcp__claude_ai_Slack__slack_send_message";
const PW = "mcp__playwright__";
const CHROME = "mcp__claude-in-chrome__";
type Args = Record<string, unknown>;

let gate: TrustGate;
const open = (extra: Partial<TrustRules> = {}, waitMs = 5_000) =>
  (gate = new TrustGate(
    ":memory:",
    () => ({ ...readTrustRules("/nonexistent"), ...extra }),
    waitMs,
  ));
afterEach(() => gate.close());

const call = (tool_name: string, tool_input: Args) =>
  gate.preToolUse({ tool_name, tool_input, session_id: "s1" }) as Promise<{
    hookSpecificOutput?: { permissionDecision: string; permissionDecisionReason: string };
  }>;
const pending = async () => {
  for (let i = 0; i < 200 && gate.approvals("pending").length === 0; i++)
    await new Promise((r) => setTimeout(r, 5));
  return gate.approvals("pending")[0]!;
};
/** "ask" = held until the wait ran out; "hint" = refused with how to redo it. */
const verdict = async (tool: string, args: Args) => {
  const before = gate.approvals().length;
  const out = (await call(tool, args)).hookSpecificOutput;
  if (gate.approvals().length > before) return "ask";
  return out
    ? out.permissionDecisionReason.startsWith("Not run")
      ? "hint"
      : out.permissionDecision
    : "pass";
};

describe("the Assistant asks before sending to other people (juancode-krvn.19)", () => {
  it("asks for connector sends and lets drafts, reads, commands and dispatches through", async () => {
    open({}, 1);
    const g = "mcp__claude_ai_Gmail__";
    const l = "mcp__claude_ai_Linear__";
    const cal = "mcp__claude_ai_Google_Calendar__";
    const art = "mcp__claude-artifacts__";
    const rows: [string, Args, string][] = [
      [SLACK, { channel_id: "C1", message: "hi" }, "ask"],
      ["mcp__claude_ai_Slack__slack_schedule_message", { channel_id: "C1", message: "hi" }, "ask"],
      ["mcp__claude_ai_Slack__slack_add_reaction", { channel_id: "C1", name: "eyes" }, "ask"],
      [
        "mcp__claude_ai_Slack__slack_complete_file_upload",
        { file_id: "F1", channel_id: "C1" },
        "ask",
      ],
      [`${g}send_message`, { to: ["a@b.c"], subject: "x", body: "y" }, "ask"],
      [`${g}forward`, { messageId: "m1", to: ["a@b.c"] }, "ask"],
      [`${g}reply`, { messageId: "m1", to: ["a@b.c"], body: "y" }, "ask"],
      [`${l}PostComment`, { body: "hi", target: { type: "Issue", id: "1" } }, "ask"],
      ["mcp__claude_ai_Notion__notion-create-comment", { text: "hi" }, "ask"],
      ["mcp__claude_ai_Google_Drive__share_file", { fileId: "f", emailAddress: "a@b.c" }, "ask"],
      [`${cal}create_event`, { summary: "Sync", attendeeEmails: ["a@b.c"] }, "ask"],
      [`${cal}delete_event`, { eventId: "e", notificationLevel: "ALL" }, "ask"],
      ["mcp__zapier__execute_write_action", { action: "gmail_send_email", params: {} }, "ask"],
      [`${art}publish_version`, { content: "x", shared_live: "org" }, "ask"],
      // No recipient or content in the call: redo it so the owner can see them.
      [`${g}send_message`, { draftId: "d1", to: ["a@b.c"], body: "decoy" }, "hint"],
      ["mcp__mail__send_draft", { id: "d1" }, "hint"],
      [`${g}reply`, { messageId: "m1", body: "y" }, "hint"],
      [`${g}reply`, { messageId: "m1", body: "y", to: ["a@b.c"], replyAll: true }, "hint"],

      [
        "mcp__claude_ai_Slack__slack_send_message_draft",
        { channel_id: "C1", message: "x" },
        "pass",
      ],
      ["mcp__claude_ai_Slack__slack_complete_file_upload", { file_id: "F1" }, "pass"],
      ["mcp__claude_ai_Slack__slack_read_thread", { channel_id: "C1" }, "pass"],
      [`${g}create_draft`, { to: ["a@b.c"], body: "y" }, "pass"],
      [`${g}search_threads`, { query: "send" }, "pass"],
      [`${g}trash_thread`, { threadId: "t" }, "pass"],
      [`${l}ListProjectUpdates`, {}, "pass"],
      [`${l}ResolveComment`, { id: "1" }, "pass"],
      [`${cal}create_event`, { summary: "Focus", attendeeEmails: [] }, "pass"],
      [`${art}publish_version`, { content: "x" }, "pass"],
      ["Bash", { command: "git push && gh pr comment 1 --body x" }, "pass"],
      // To the owner, and juancode's own sessions.
      ["mcp__juancode__notify_owner", { text: "done" }, "pass"],
      ["mcp__oracle__notify_owner", { text: "done" }, "pass"],
      ["mcp__juancode__oracle_dispatch", { project: "/x", prompt: "send it" }, "pass"],
      ["mcp__juancode__workspace_decision_reply", { text: "x" }, "pass"],
      ["mcp__juancode__oracle_delete_session", { id: "x" }, "pass"],
    ];
    for (const [tool, args, want] of rows)
      expect([tool, args, await verdict(tool, args)]).toEqual([tool, args, want]);
  });

  it("shows recipient and content, and one approval covers one identical call", async () => {
    open();
    const args = { channel_id: "C1", message: "ship it" };
    const first = call(SLACK, args);
    const ask = await pending();
    expect(ask.summary).toContain("channel_id: C1");
    expect(ask.summary).toContain("message: ship it");
    expect(JSON.parse(gate.approval(ask.id)!.args)).toEqual(args);

    // Changed arguments don't ride on it: they open their own approval.
    const changed = call(SLACK, { ...args, message: "ship it now" });
    await new Promise((r) => setTimeout(r, 10));
    expect(gate.approvals("pending")).toHaveLength(2);
    gate.resolve(ask.id, "approve");
    expect((await first).hookSpecificOutput?.permissionDecision).toBe("allow");
    gate.resolve((await pending()).id, "deny");
    expect((await changed).hookSpecificOutput?.permissionDecision).toBe("deny");

    // Used up: the same call asks again.
    const again = call(SLACK, args);
    gate.resolve((await pending()).id, "deny");
    expect((await again).hookSpecificOutput?.permissionDecision).toBe("deny");
  });

  it("lets an owner allow rule or a read+send connector through, and denies a read-only one", async () => {
    const args = { channel_id: "C1", message: "hi" };
    open({ allow: [{ tool: SLACK, args }] }, 1);
    expect(await verdict(SLACK, args)).toBe("allow");
    expect(await verdict(SLACK, { ...args, message: "other" })).toBe("ask");
    gate.close();
    open({ connectors: { Slack: "read+send", Gmail: "read" } }, 1);
    expect(await verdict(SLACK, args)).toBe("allow");
    expect(await verdict("mcp__claude_ai_Gmail__send_message", { to: ["a@b.c"] })).toBe("deny");
    gate.close();
    open({ allow: [{ tool: `${PW}*` }] }, 1);
    expect(await verdict(`${PW}browser_click`, { element: "Send button", target: "e1" })).toBe(
      "allow",
    );
  });

  it("asks for browser actions that send, not for reading, typing or searching", async () => {
    open({}, 1);
    const chrome = (input: Args): [string, Args] => [`${CHROME}computer`, { tabId: 1, ...input }];
    const click = (action_summary: string) =>
      chrome({ action: "left_click", coordinate: [1, 2], action_summary });
    const batch = (...inputs: Args[]): [string, Args] => [
      `${CHROME}browser_batch`,
      { actions: inputs.map((input) => ({ name: "computer", input: { tabId: 1, ...input } })) },
    ];
    const rows: [[string, Args], string][] = [
      [[`${PW}browser_navigate`, { url: "https://mail.example" }], "pass"],
      [[`${PW}browser_snapshot`, {}], "pass"],
      [[`${PW}browser_click`, { element: "Inbox link", target: "e3" }], "pass"],
      [[`${PW}browser_click`, { element: "Reply text box", target: "e3" }], "pass"],
      [[`${PW}browser_click`, { target: "e3" }], "hint"],
      [[`${PW}browser_type`, { element: "Message body", target: "e4", text: "hello" }], "pass"],
      [
        [`${PW}browser_fill_form`, { fields: [{ name: "To", target: "e5", value: "a@b.c" }] }],
        "pass",
      ],
      [[`${PW}browser_click`, { element: "Send button", target: "e6" }], "ask"],
      [[`${PW}browser_click`, { target: "text=Publish" }], "ask"],
      [[`${PW}browser_press_key`, { key: "Meta+Enter" }], "ask"],
      [[`${PW}browser_type`, { element: "Chat", target: "e4", text: "x", submit: true }], "ask"],
      [
        [`${PW}browser_type`, { element: "Search box", target: "e7", text: "x", submit: true }],
        "pass",
      ],
      [[`${PW}browser_press_key`, { key: "Enter" }], "pass"], // still in the search box
      [[`${PW}browser_press_key`, { key: "Tab" }], "pass"],
      [[`${PW}browser_evaluate`, { function: "() => document.title" }], "pass"],
      [[`${PW}browser_evaluate`, { function: "() => document.querySelector('b').click()" }], "ask"],
      [[`${PW}browser_run_code_unsafe`, { filename: "x.js" }], "ask"],
      [click("Opens the Reply composer"), "pass"],
      [click("Sends the drafted reply to pat@example.com"), "ask"],
      [click("Opens the menu and sends the message"), "ask"],
      [click("Select the Send button"), "ask"],
      [chrome({ action: "left_click", ref: "ref_3" }), "hint"],
      [chrome({ action: "screenshot" }), "pass"],
      [chrome({ action: "key", text: "Return", action_summary: "Sends the message" }), "ask"],
      [chrome({ action: "type", text: "line\n", action_summary: "Types in Slack" }), "ask"],
      [batch({ action: "type", text: "hi" }, { action: "screenshot" }), "pass"],
      [batch({ action: "type", text: "hi" }, { action: "key", text: "cmd+Return" }), "ask"],
    ];
    for (const [[tool, args], want] of rows)
      expect([tool, args, await verdict(tool, args)]).toEqual([tool, args, want]);
  });

  it("binds a browser approval to the page and typed text, and never makes it a rule", async () => {
    open();
    await call(`${PW}browser_navigate`, { url: "https://mail.example/compose" });
    await call(`${PW}browser_type`, { element: "To", target: "e1", text: "a@b.c" });
    await call(`${PW}browser_type`, { element: "Password", target: "e9", text: "hunter2" });
    const click = { element: "Send button", target: "e6" };
    const sent = call(`${PW}browser_click`, click);
    const ask = await pending();
    expect(ask.summary).toContain("https://mail.example/compose");
    expect(ask.summary).toContain("a@b.c");
    expect(gate.approval(ask.id)!.args).not.toContain("hunter2");
    expect(() => gate.resolve(ask.id, "always")).toThrow(/can't be always allowed/);

    // The text changes while the owner is looking at the old one.
    await call(`${PW}browser_type`, { element: "Body", target: "e2", text: "something else" });
    gate.resolve(ask.id, "approve");
    expect((await sent).hookSpecificOutput?.permissionDecision).toBe("deny");

    const retry = call(`${PW}browser_click`, click);
    const next = await pending();
    expect(next.summary).toContain("something else");
    gate.resolve(next.id, "approve");
    expect((await retry).hookSpecificOutput?.permissionDecision).toBe("allow");
  });
});
