import express from "express";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it, vi } from "vitest";
const mocks = vi.hoisted(() => ({
  submit: vi.fn(),
  routeProse: vi.fn(),
  reply: vi.fn(),
  read: vi.fn(),
  get: vi.fn(),
  status: vi.fn(),
}));
vi.mock("./workspace-routing.ts", () => ({
  workspaceRouter: () => ({ submit: mocks.submit }),
  workspaceJournal: () => ({ read: mocks.read }),
}));
vi.mock("./workspace-decisions.ts", () => ({
  workspaceDecisions: () => ({ reply: mocks.reply, get: mocks.get, routeProse: mocks.routeProse }),
}));
vi.mock("./dispatch-status.ts", () => ({ getDispatchStatus: mocks.status }));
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
      checkout: { mode: "new", branch: "feature/exact", base: "release" },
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
  it("reads a queued native confirmation without resubmitting or changing checkout receipts", async () => {
    const base = await endpoint();
    mocks.read.mockReturnValue({
      state: "done",
      value: {
        action: "dispatched",
        ticket: "fixture-ab",
        sessionId: null,
        dispatch: { dispatchId: "queued" },
      },
    });
    mocks.status.mockResolvedValue({ result: { sessionId: "native-session" } });
    const response = await fetch(base + "/api/workspace/requests/entry?project=/fixture");
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ value: { sessionId: "native-session" } });
    expect(mocks.status).toHaveBeenCalledWith("queued");
    expect(mocks.submit).not.toHaveBeenCalled();
  });

  it("surfaces uncertain delivery and ownership refusals to inbox callers", async () => {
    const base = await endpoint();
    mocks.reply.mockRejectedValue(new Error("Submission uncertain; do not replay"));
    mocks.read.mockReturnValueOnce({ state: "submitting" }).mockReturnValueOnce(null);
    const input = { id: "question", project: "/fixture", actor: "owner", answer: "Keep" };
    const response = await post(base, "/api/workspace/decisions/reply", input);
    expect(response.status).toBe(409);
    expect(mocks.reply).toHaveBeenCalledWith(input);
    expect(await response.json()).toMatchObject({
      ok: false,
      error: expect.stringContaining("uncertain"),
      submitted: true,
    });
    const refused = await post(base, "/api/workspace/decisions/reply", input);
    expect(await refused.json()).toMatchObject({ submitted: false });
  });
  it("routes fallback questions through the same service and rejects invalid payloads", async () => {
    const base = await endpoint();
    const input = {
      sessionId: "child",
      text: "Which origin?",
      since: 50,
      restored: false,
    };
    const response = await post(base, "/api/workspace/decisions/prose", input);
    expect(response.status).toBe(200);
    expect(mocks.routeProse).toHaveBeenCalledWith(input);
    expect(
      (await post(base, "/api/workspace/decisions/prose", { ...input, since: -1 })).status,
    ).toBe(400);
    mocks.routeProse.mockRejectedValue(new Error("Orchestrator unavailable"));
    expect((await post(base, "/api/workspace/decisions/prose", input)).status).toBe(409);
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
