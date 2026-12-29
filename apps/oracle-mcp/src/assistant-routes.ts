import { createHash, randomUUID, timingSafeEqual } from "node:crypto";
import express, { type Express, type Request } from "express";
import { ZodError } from "zod";
import {
  registerAssistantBriefRoutes,
  type AssistantBriefDependencies,
} from "./assistant-brief.ts";
import { connectAssistantSource } from "./assistant-connect.ts";
import { registerAssistantGateRoutes, type TrustGate } from "./assistant-gate.ts";
import { assistantHookHandlers, registerAssistantHookRoutes } from "./assistant-hooks.ts";
import { MessageTooLong, type AssistantService } from "./assistant-service.ts";

/** Assistant evidence is owner-local: no proxy, browser-origin, remote-token or Access exception. */
export function assistantOwnerRequest(
  req: Pick<Request, "headers"> & { socket: Pick<Request["socket"], "remoteAddress"> },
  token: string,
): boolean {
  if (!["127.0.0.1", "::1", "::ffff:127.0.0.1"].includes(req.socket.remoteAddress ?? ""))
    return false;
  if (
    Object.keys(req.headers).some(
      (name) =>
        name === "origin" ||
        name === "forwarded" ||
        name.startsWith("x-forwarded-") ||
        name.startsWith("tailscale-") ||
        name.startsWith("cf-"),
    )
  )
    return false;
  if (req.headers["x-juancode-assistant"] !== "1") return false;
  const presented = Buffer.from(req.headers.authorization ?? "");
  const expected = Buffer.from(`Bearer ${token}`);
  return (
    token.length > 0 && presented.length === expected.length && timingSafeEqual(presented, expected)
  );
}

export function registerAssistantRoutes(
  app: Express,
  service: AssistantService,
  token: string,
  brief?: AssistantBriefDependencies,
  /** When given, every snapshot carries the gate's pending approvals (the Mac's approval cards). */
  gate?: () => TrustGate,
) {
  const withApprovals = (snapshot: object) =>
    gate ? { ...snapshot, approvals: gate().approvals("pending") } : snapshot;
  const router = express.Router();
  router.use((req, res, next) => {
    res.setHeader("Cache-Control", "no-store");
    if (!assistantOwnerRequest(req, token)) {
      res
        .status(403)
        .json({ error: "Assistant requires a direct authenticated local owner client" });
      return;
    }
    next();
  });
  registerAssistantBriefRoutes(router, brief);
  // Hook payloads carry whole tool inputs (file writes), so they get their own larger limit.
  const hooks = express.Router();
  hooks.use(express.json({ limit: "4mb" }));
  registerAssistantHookRoutes(hooks, assistantHookHandlers(service));
  registerAssistantGateRoutes(hooks, gate);
  router.use(hooks);
  router.use(express.json({ limit: "24kb", strict: true }));
  let connecting = false;
  router.post("/connections", async (req, res) => {
    if (connecting) {
      res.status(409).json({ error: "Finish the current connection setup first" });
      return;
    }
    const controller = new AbortController();
    res.once("close", () => controller.abort());
    connecting = true;
    try {
      await connectAssistantSource(req.body, controller.signal);
      res.json({ saved: true });
    } catch {
      if (!controller.signal.aborted) {
        res
          .status(400)
          .json({ error: "Check the private JSON, source selection, and provider approval" });
      }
    } finally {
      connecting = false;
    }
  });
  // The app polls this every 15 s: an unchanged snapshot answers 304 without serializing it.
  router.get("/snapshot", (req, res) => {
    const snapshot = withApprovals(service.snapshot());
    const approvals = "approvals" in snapshot ? JSON.stringify(snapshot.approvals) : "";
    const etag = `"${createHash("sha256")
      .update(`${service.snapshotTag ?? randomUUID()}\n${approvals}`)
      .digest("base64url")}"`;
    res.setHeader("ETag", etag);
    if (req.headers["if-none-match"] === etag) res.status(304).end();
    else res.json(snapshot);
  });
  router.get("/memories", (_req, res) => {
    res.json(service.memories());
  });
  router.post("/mutate", async (req, res) => {
    const controller = new AbortController();
    const cancel = () => {
      if (!res.writableEnded) controller.abort();
    };
    res.once("close", cancel);
    try {
      res.json(withApprovals(await service.mutate(req.body, controller.signal)));
    } catch (error) {
      if (error instanceof MessageTooLong) {
        res.status(413).json({ error: error.message });
        return;
      }
      res
        .status(error instanceof ZodError ? 400 : 409)
        .json({ error: "Assistant request refused or interrupted; reload persisted state" });
    } finally {
      res.removeListener("close", cancel);
    }
  });
  app.use("/api/assistant", router);
}
