import { describe, expect, it } from "vitest";
import { slackConnectorFetch, type ConnectorRun } from "./assistant-slack-connector.ts";

const channel = JSON.stringify({
  messages:
    "Channel: #general (C111)\n\n" +
    "=== Message from Ann <ann@x.test> (U0AAA) at 2026-12-02 18:47:35 GMT === \n" +
    "Message TS: 1796237255.841909\n> line one\n> Reactions: are text\n> Thread: 1 replies (latest: x)\n> Reactions: bulb (5)\n\n" +
    "=== Message from Bob <bob@x.test> (U0BBB) at 2026-12-01 23:26:21 GMT === \n" +
    "Message TS: 1796167581.112359\n> hi\n",
  pagination_info: "There are more messages available. To view the next page, use cursor: `abc=`\n",
});
const thread = JSON.stringify({
  messages:
    "=== THREAD PARENT MESSAGE ===\nFrom: Ann <ann@x.test> (U0AAA)\nTime: t\nMessage TS: 1796237255.841909\n> line one\n\n" +
    "=== THREAD REPLIES (1 total) ===\n\n--- Reply 1 of 1 ---\nFrom: Cy <cy@x.test> (U0CCC)\nTime: t\nMessage TS: 1796238138.162349\n> reply\n",
  pagination_info: "There are no more messages in this thread.\n",
});

describe("slackConnectorFetch", () => {
  const calls: Parameters<ConnectorRun>[] = [];
  const run: ConnectorRun = async (...args) => {
    calls.push(args);
    return args[0] === "slack_read_thread"
      ? thread
      : args[0] === "slack_read_channel"
        ? channel
        : "User ID: U0AAA\n";
  };
  const transport = slackConnectorFetch({ workspaceId: "T1", domain: "acme", run });
  const call = async (method: string, params: Record<string, string>) => {
    const url = new URL(`https://slack.com/api/${method}`);
    Object.entries(params).forEach(([k, v]) => url.searchParams.set(k, v));
    return (await (await transport(url)).json()) as any; // eslint-disable-line @typescript-eslint/no-explicit-any
  };

  it("maps history text to Slack messages, keeping text that only looks like metadata", async () => {
    const data = await call("conversations.history", {
      channel: "C111",
      oldest: "1796000000.000000",
      latest: "1796300000.000000",
      inclusive: "true",
      limit: "15",
    });
    expect(data).toEqual({
      ok: true,
      has_more: true,
      response_metadata: { next_cursor: "abc=" },
      messages: [
        {
          type: "message",
          ts: "1796237255.841909",
          user: "U0AAA",
          text: "line one\nReactions: are text",
          thread_ts: "1796237255.841909",
        },
        { type: "message", ts: "1796167581.112359", user: "U0BBB", text: "hi" },
      ],
    });
    expect(calls.at(-1)![1]).toMatchObject({
      oldest: "1795999999.999999",
      latest: "1796300000.000001",
    });
  });

  it("emulates inclusive exact-ts reads and keeps the thread parent", async () => {
    const data = await call("conversations.replies", {
      channel: "C111",
      ts: "1796237255.841909",
      oldest: "1796238138.162349",
      latest: "1796238138.162349",
      inclusive: "true",
      limit: "1",
    });
    expect(
      data.messages.map((m: { ts: string; thread_ts: string }) => [m.ts, m.thread_ts]),
    ).toEqual([
      ["1796237255.841909", "1796237255.841909"],
      ["1796238138.162349", "1796237255.841909"],
    ]);
  });

  it("answers identity and permalinks without extra connector calls", async () => {
    const before = calls.length;
    expect(await call("auth.test", {})).toEqual({ ok: true, team_id: "T1", user_id: "U0AAA" });
    await call("auth.test", {});
    expect(calls.length).toBe(before + 1);
    expect(
      await call("chat.getPermalink", { channel: "C111", message_ts: "1796237255.841909" }),
    ).toEqual({
      ok: true,
      channel: "C111",
      permalink: "https://acme.slack.com/archives/C111/p1796237255841909",
    });
  });
});
