import { afterEach, describe, expect, it, vi } from "vitest";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { registerReviewTools } from "./review-tools.ts";

vi.mock("./dispatch-origin.ts", () => ({
  resolveDispatchOrigin: async (given: string) => (given === "cli-id" ? "origin" : given),
}));

const id = "96e5a5be-59ec-4b7f-a20d-cf4ef44371af";
const snapshot = {
  id,
  sessionId: "origin",
  title: "Plan",
  files: [{ path: "plan.md", diff: "@@" }],
  feedback: null,
};
const source = { kind: "files", files: [{ path: "plan.md", text: "first\nsecond\n" }] };
const clients: Client[] = [];
afterEach(async () => {
  await Promise.all(clients.splice(0).map((client) => client.close()));
  vi.unstubAllGlobals();
  vi.unstubAllEnvs();
});
async function connect() {
  vi.stubEnv("JUANCODE_API", "http://native.test");
  const server = new McpServer({ name: "reviews", version: "0" });
  registerReviewTools(server);
  const [a, b] = InMemoryTransport.createLinkedPair();
  await server.connect(b);
  const client = new Client({ name: "test", version: "0" });
  clients.push(client);
  await client.connect(a);
  return async (name: string, args: Record<string, unknown>) => {
    const result = (await client.callTool({ name, arguments: args })) as {
      content: { text: string }[];
      isError?: boolean;
    };
    return { text: result.content.map((c) => c.text).join("\n"), isError: result.isError };
  };
}

const create = { sessionId: "cli-id", title: "Plan", source };

describe("artifact review tools through MCP", () => {
  it("saves for the asking juancode session, opens it, and returns without waiting", async () => {
    const fetch = vi
      .fn()
      .mockResolvedValueOnce(Response.json(snapshot))
      .mockResolvedValueOnce(Response.json({ id, opened: true }));
    vi.stubGlobal("fetch", fetch);
    const result = await (await connect())("oracle_review_create", create);
    expect(JSON.parse(result.text)).toEqual({ id, opened: true });
    expect(fetch.mock.calls.map((c) => c[0])).toEqual([
      "http://native.test/api/reviews",
      `http://native.test/api/reviews/${id}/open`,
    ]);
    expect(JSON.parse(fetch.mock.calls[0]![1].body)).toEqual({ ...create, sessionId: "origin" });
  });

  it("keeps the saved id when the app cannot show it", async () => {
    vi.stubGlobal(
      "fetch",
      vi
        .fn()
        .mockResolvedValueOnce(Response.json(snapshot))
        .mockRejectedValueOnce(new Error("offline")),
    );
    const result = await (await connect())("oracle_review_create", create);
    expect(result.isError).not.toBe(true);
    expect(JSON.parse(result.text)).toMatchObject({ id, opened: false });
  });

  it("reads feedback without the diffs", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn().mockResolvedValue(Response.json({ ...snapshot, feedback: "Revise" })),
    );
    const read = await (await connect())("oracle_review_read", { id });
    expect(JSON.parse(read.text)).toMatchObject({ files: ["plan.md"], feedback: "Revise" });
  });

  it("reports daemon refusals and rejects malformed arguments before sending", async () => {
    const fetch = vi.fn().mockResolvedValue(new Response("Invalid hunk", { status: 400 }));
    vi.stubGlobal("fetch", fetch);
    const call = await connect();
    const refused = await call("oracle_review_create", {
      ...create,
      source: { kind: "patch", patch: "broken" },
    });
    expect(refused).toMatchObject({ isError: true, text: expect.stringContaining("Invalid hunk") });
    const malformed = { ...create, source: { kind: "workingTree", command: "execute" } };
    expect((await call("oracle_review_create", malformed)).isError).toBe(true);
    expect((await call("oracle_review_open", { id: "../escape" })).isError).toBe(true);
    expect(fetch).toHaveBeenCalledTimes(1);
  });
});
