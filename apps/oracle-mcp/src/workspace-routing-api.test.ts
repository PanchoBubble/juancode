import express from "express";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it, vi } from "vitest";
const mocks = vi.hoisted(() => ({ submit: vi.fn(), reply: vi.fn(), read: vi.fn(), get: vi.fn() }));
vi.mock("./workspace-routing.ts", () => ({
  workspaceRouter: () => ({ submit: mocks.submit }),
  workspaceJournal: () => ({ read: mocks.read }),
}));
vi.mock("./workspace-decisions.ts", () => ({
  workspaceDecisions: () => ({ reply: mocks.reply, get: mocks.get }),
}));
import { registerWorkspaceRoutes } from "./workspace-routing-api.ts";
let server: Server | undefined;
afterEach(async () => {
  if (server) await new Promise<void>((r) => server!.close(() => r()));
  server = undefined;
  vi.resetAllMocks();
});
async function endpoint() {
  const app = express();
  app.use(express.json());
  registerWorkspaceRoutes(app);
  server = createServer(app);
  await new Promise<void>((r) => server!.listen(0, "127.0.0.1", r));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}
const post = (base: string, path: string, body: unknown) =>
  fetch(base + path, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
describe("workspace caller API", () => {
  it("passes project and stable retry ID through the launcher route", async () => {
    const base = await endpoint();
    const input = {
      requestId: "entry",
      project: "/fixture",
      text: "Continue recovery",
      task: "fixture-ab.1",
    };
    mocks.submit.mockResolvedValue({
      action: "resumed",
      ticket: "fixture-ab.1",
      sessionId: "owner",
    });
    const response = await post(base, "/api/workspace/requests", input);
    expect(response.status).toBe(200);
    expect(mocks.submit).toHaveBeenCalledWith(input);
    expect(await response.json()).toMatchObject({ ok: true, result: { sessionId: "owner" } });
    const invalid = await post(base, "/api/workspace/requests", { ...input, project: "relative" });
    expect(invalid.status).toBe(400);
    expect(mocks.submit).toHaveBeenCalledTimes(1);
  });
  it("surfaces uncertain delivery and ownership refusals to inbox callers", async () => {
    const base = await endpoint();
    mocks.reply.mockRejectedValue(new Error("Submission uncertain; do not replay"));
    const input = { id: "question", project: "/fixture", actor: "owner", answer: "Keep" };
    const response = await post(base, "/api/workspace/decisions/reply", input);
    expect(response.status).toBe(409);
    expect(mocks.reply).toHaveBeenCalledWith(input);
    expect(await response.json()).toMatchObject({
      ok: false,
      error: expect.stringContaining("uncertain"),
    });
  });
  it("scopes decision inspection to its project", async () => {
    const base = await endpoint();
    mocks.get.mockReturnValue({ id: "question", project: "/fixture" });
    const denied = await fetch(base + "/api/workspace/decisions/question?project=/other");
    expect(denied.status).toBe(409);
    expect(mocks.read).not.toHaveBeenCalled();
    mocks.read.mockReturnValue({ state: "submitting" });
    const allowed = await fetch(base + "/api/workspace/decisions/question?project=/fixture");
    expect(allowed.status).toBe(200);
    expect(await allowed.json()).toMatchObject({ answer: { state: "submitting" } });
  });
});
