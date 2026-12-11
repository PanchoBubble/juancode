import { createHash, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import express, { type Express, type Request, type RequestHandler } from "express";
import { z, ZodError } from "zod";
import { assistantOwnerRequest } from "./assistant-routes.ts";
import type { TrustGate } from "./assistant-gate.ts";
import type { AssistantService } from "./assistant-service.ts";
import { requestCredentials } from "./remote-auth.ts";

const prefix = "/api/mobile-assistant";
const id = z.string().regex(/^[A-Za-z0-9_-]{1,128}$/);
const revision = z.string().regex(/^[a-f0-9]{64}$/);
const consent = z.literal("mobile-assistant-v1");
const devicesSchema = z.object({
  macId: z.string().uuid(),
  devices: z.array(z.object({ deviceId: id, tokenHash: revision, revoked: z.boolean() })),
});
const hash = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");

/** Install before every route, including independently authenticated webhooks. */
export const mobileAssistantCredentialBoundary: RequestHandler = (req, res, next) => {
  const credentials = requestCredentials(req);
  if (credentials.mobile && !req.path.startsWith(`${prefix}/`)) {
    res.setHeader("Cache-Control", "no-store");
    res.status(403).json({ error: "Assistant device credential is scoped to mobile Assistant" });
    return;
  }
  if (credentials.ambiguous) {
    res.setHeader("Cache-Control", "no-store");
    res.status(401).json({ error: "Ambiguous credentials" });
    return;
  }
  next();
};

class Refused extends Error {
  constructor(readonly status: number) {
    super("Mobile Assistant request refused; reload saved state");
  }
}

/** No shared pairing-token or proxy-identity exception: only an explicitly granted device. */
export function registerMobileAssistantRoutes(
  app: Express,
  service: AssistantService,
  ownerToken: string,
  /** When given, the phone lists the gate's pending approvals and answers them once. */
  gate?: () => TrustGate,
) {
  const store = service.store;
  const stateKey = "mobile-assistant:devices:v1";
  const state = () => store.serviceState(stateKey, devicesSchema)!;
  store.transaction(() => {
    if (!store.serviceState(stateKey, devicesSchema))
      store.putServiceState(stateKey, { macId: randomUUID(), devices: [] });
  });

  const envelope = () => ({ version: 1, macId: state().macId });
  const deviceFor = (req: Request) => {
    const token = requestCredentials(req).bearer ?? "";
    const match = /^jca1\.([A-Za-z0-9_-]{1,128})\.([a-f0-9]{64})$/.exec(token);
    if (!match || "origin" in req.headers || Object.keys(req.query).some((k) => k !== "revision"))
      throw new Refused(401);
    const device = state().devices.find((d) => d.deviceId === match[1] && !d.revoked);
    const given = Buffer.from(hash(token));
    if (!device || !timingSafeEqual(given, Buffer.from(device.tokenHash))) throw new Refused(401);
    return device.tokenHash;
  };

  const owner = express.Router();
  owner.use((req, res, next) => {
    res.setHeader("Cache-Control", "no-store");
    if (!assistantOwnerRequest(req, ownerToken)) {
      res.status(403).json({ error: "Direct authenticated local owner required" });
      return;
    }
    next();
  });
  owner.use(express.json({ limit: "2kb", strict: true }));
  owner.get("/", (_req, res) => {
    res.json({
      ...envelope(),
      devices: state().devices.map(({ deviceId, revoked }) => ({ deviceId, revoked })),
    });
  });
  owner.post("/grant", (req, res) => {
    const { deviceId } = z.object({ deviceId: id, consent }).strict().parse(req.body);
    const token = `jca1.${deviceId}.${randomBytes(32).toString("hex")}`;
    store.transaction(() => {
      const current = state();
      current.devices = current.devices.filter((d) => d.deviceId !== deviceId);
      current.devices.push({ deviceId, tokenHash: hash(token), revoked: false });
      store.putServiceState(stateKey, current);
    });
    res.json({ ...envelope(), deviceId, token });
  });
  owner.post("/revoke", (req, res) => {
    const { deviceId } = z.object({ deviceId: id }).strict().parse(req.body);
    store.transaction(() => {
      const current = state();
      const device = current.devices.find((d) => d.deviceId === deviceId);
      if (!device) throw new Refused(404);
      device.revoked = true;
      store.putServiceState(stateKey, current);
    });
    res.json({ ...envelope(), deviceId, revoked: true });
  });

  const mobile = express.Router();
  mobile.use((req, res, next) => {
    res.setHeader("Cache-Control", "no-store");
    try {
      deviceFor(req);
      next();
    } catch (error) {
      next(error);
    }
  });
  mobile.use(express.json({ limit: "2kb", strict: true }));
  const mac = express.Router({ mergeParams: true });
  mac.use((req, _res, next) => {
    if (req.params.macId !== state().macId) throw new Refused(404);
    next();
  });
  if (gate) {
    // Minimized: tool and a short summary only; never the args. No "always" from the phone.
    mac.get("/approvals", (_req, res) => {
      res.json({
        ...envelope(),
        approvals: gate()
          .approvals("pending")
          .map(({ id, tool, summary, createdAt }) => ({
            id,
            tool,
            summary: summary.slice(0, 140),
            createdAt,
          })),
      });
    });
    mac.post("/approvals/:approvalId", (req, res) => {
      const { decision } = z
        .object({ version: z.literal(1), decision: z.enum(["approve", "deny"]) })
        .strict()
        .parse(req.body);
      deviceFor(req); // a grant revoked mid-request loses
      const state = gate().resolve(req.params.approvalId, decision);
      if (!state) throw new Refused(409);
      res.json({ ...envelope(), id: req.params.approvalId, state });
    });
  }
  mobile.use("/v1/macs/:macId", mac);
  mobile.use((_req, res) => {
    res.status(404).json({ error: "Unsupported mobile Assistant route" });
  });
  const errors: express.ErrorRequestHandler = (error: unknown, _req, res, _next) => {
    res
      .status(
        error instanceof Refused
          ? error.status
          : error instanceof ZodError || error instanceof SyntaxError
            ? 400
            : 409,
      )
      .json({ error: "Mobile Assistant request refused; reload saved state" });
  };
  owner.use(errors);
  mobile.use(errors);
  app.use("/api/assistant/mobile-devices", owner);
  app.use(prefix, mobile);
}
