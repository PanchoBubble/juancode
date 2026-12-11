import { describe, expect, it } from "vitest";
import {
  createSlackSearchSource,
  previousWorkdayStart,
  type ConnectorRun,
} from "./assistant-slack-connector.ts";

// Same shape as a real slack_search_public_and_private "detailed" result.
const hit = (n: number, channel: string, from: string, ts: string, text: string, link = "") =>
  `### Result ${n} of 3\nChannel: ${channel}\nParticipants: x\nFrom: ${from} \n` +
  `Time: t\nMessage_ts: ${ts}\nPermalink: [link](https://acme.slack.com/archives/x/p1${link})\n` +
  `Text: \n${text}\n\n---\n\n`;
const results = (body: string, cursor?: string) =>
  JSON.stringify({
    results: `# Search Results for: \n\n## Messages (3 results)\n${body}`,
    ...(cursor
      ? { pagination_info: `For the next page of results use cursor \`${cursor}\`\n` }
      : {}),
  });

describe("previousWorkdayStart", () => {
  const at = (iso: string) => previousWorkdayStart(new Date(iso)).toString();
  const local = (y: number, m: number, d: number) => new Date(y, m - 1, d).toString();
  it("reaches the previous workday: Monday and the weekend go back to Friday", () => {
    expect(at("2026-12-14T10:00:00")).toBe(local(2026, 12, 11)); // Monday
    expect(at("2026-12-15T10:00:00")).toBe(local(2026, 12, 14)); // Tuesday
    expect(at("2026-12-13T10:00:00")).toBe(local(2026, 12, 11)); // Sunday
  });
});

describe("createSlackSearchSource", () => {
  const now = "2026-12-11T12:00:00.000Z";
  const start = Math.floor(previousWorkdayStart(new Date(now)).getTime() / 1000);
  const setup = (pages: string[], user = "U0OWN") => {
    const calls: Parameters<ConnectorRun>[] = [];
    const run: ConnectorRun = async (...args) => {
      calls.push(args);
      return args[0] === "slack_read_user_profile" ? `User ID: ${user}\n` : pages.shift()!;
    };
    const source = createSlackSearchSource(
      { workspaceId: "T1", ownerUserId: "U0OWN", domain: "acme" },
      { run, now: () => now },
    );
    return { source, calls };
  };

  it("reads DMs, group DMs and bot DMs since the previous workday, then resumes after the newest", async () => {
    const { source, calls } = setup([
      results(
        hit(1, "DM (ID: D0DM)", "Ann <a@x> (ID: U0ANN)", "1796900000.000100", "> hi\n> there") +
          hit(2, "Group DM (ID: C0GRP)", "Me <m@x> (ID: U0OWN)", "1796900001.000200", "> mine") +
          hit(
            3,
            "DM (ID: D0LIN)",
            "Linear (ID: U0LIN)  [BOT]",
            "1796900002.000300",
            "> VFL-1 issue",
            "?thread_ts=1796800000.000001",
          ),
        "next=",
      ),
      results(""),
    ]);
    const first = await source.readPage({ limit: 100 });
    expect(calls.map((c) => c[0])).toEqual([
      "slack_read_user_profile",
      "slack_search_public_and_private",
    ]);
    expect(calls[1]![1]).toMatchObject({
      after: String(start),
      sort: "timestamp",
      sort_dir: "asc",
      include_bots: true,
      only_my_channels: true,
      limit: 20,
    });
    expect(calls[1]![1]).not.toHaveProperty("cursor");
    expect(
      first.records.map((r) => [r.externalId, r.threadId, r.authorId, r.text, r.ownerAuthored]),
    ).toEqual([
      ["D0DM:1796900000.000100", "D0DM:1796900000.000100", "T1:U0ANN", "hi\nthere", false],
      ["C0GRP:1796900001.000200", "C0GRP:1796900001.000200", "T1:U0OWN", "mine", true],
      ["D0LIN:1796900002.000300", "D0LIN:1796800000.000001", "T1:U0LIN", "VFL-1 issue", false],
    ]);
    expect(first.records[0]!.uri).toBe("https://acme.slack.com/archives/D0DM/p1796900000000100");
    expect(first.coverage.lastSuccessAt).toBe(now);

    const second = await source.readPage({ cursor: first.nextCursor! });
    // Same query, next page; identity is read once per process.
    expect(calls.length).toBe(3);
    expect(calls[2]![1]).toMatchObject({ after: String(start), cursor: "next=" });
    expect(second.records).toEqual([]);
    // Caught up: the next scan starts at the newest message's second.
    expect(JSON.parse(second.nextCursor!)).toMatchObject({ a: 1796900002 });
    expect(JSON.parse(second.nextCursor!)).not.toHaveProperty("p");
  });

  it("does not search when the connector account is not the approved owner", async () => {
    const { source, calls } = setup([], "U0ELSE");
    const page = await source.readPage();
    expect(page.coverage.status).toBe("unauthorized");
    expect(calls.map((c) => c[0])).toEqual(["slack_read_user_profile"]);
  });

  it("moves a stale caught-up cursor forward to the new window", async () => {
    const { source, calls } = setup([results("")]);
    const stale = JSON.stringify({ v: 2, s: source.scope.slice(6, 22), a: start - 7 * 86_400 });
    await source.readPage({ cursor: stale });
    expect(calls[1]![1]).toMatchObject({ after: String(start) });
  });
});
