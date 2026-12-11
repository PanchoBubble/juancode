import { createHash, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import express, { type Express, type Request, type RequestHandler } from "express";
import { z, ZodError } from "zod";
import { assistantOwnerRequest } from "./assistant-routes.ts";
import type { TrustGate } from "./assistant-gate.ts";
import type { AssistantService } from "./assistant-service.ts";
import type { AssistantItem } from "./assistant-types.ts";
import { requestCredentials } from "./remote-auth.ts";

const prefix = "/api/mobile-assistant";
const id = z.string().regex(/^[A-Za-z0-9_-]{1,128}$/);
const revision = z.string().regex(/^[a-f0-9]{64}$/);
const verb = z.enum(["open", "review", "snooze", "done", "dismiss"]);
const consent = z.literal("mobile-assistant-v1");
const devicesSchema = z.object({
  macId: z.string().uuid(),
  devices: z.array(z.object({ deviceId: id, tokenHash: revision, revoked: z.boolean() })),
});
const actionSchema = z.object({ version: z.literal(1), key: id, revision, action: verb }).strict();
const hash = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const receiptSchema = z.object({ digest: revision, result: z.unknown() });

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

  const itemRevision = (item: AssistantItem) =>
    hash([item, store.schedules(service.assistantId).filter((s) => s.itemId === item.id)]);
  const projectItem = (item: AssistantItem) => ({
    id: item.id,
    kind: item.kind,
    state: item.state,
    dueAt: item.dueAt,
    revision: itemRevision(item),
    actions:
      item.invalidatedState ||
      ["completed", "dismissed", "failed", "dispatched"].includes(item.state)
        ? ["open", "review"]
        : verb.options,
  });
  const itemFor = (itemId: string) => {
    const item = store.getItem(itemId);
    if (!item || item.assistantId !== service.assistantId) throw new Refused(404);
    return item;
  };
  const envelope = () => ({ version: 1, macId: state().macId });
  const notifications = () =>
    service.notifications.pending().map(({ id, itemId, revision, state }) => ({
      id,
      itemId,
      revision,
      state,
    }));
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
  mac.get("/today", (_req, res) => {
    const brief = store.briefs(service.assistantId).at(-1);
    res.json({
      ...envelope(),
      brief: brief
        ? {
            id: brief.id,
            localDate: brief.localDate,
            timezone: brief.timezone,
            generatedAt: brief.generatedAt,
            itemIds: brief.itemIds,
          }
        : null,
      items: (brief?.itemIds ?? []).map((id) => projectItem(itemFor(id))),
      coverage: store
        .coverage()
        .map(({ sourceKind, status, lastSuccessAt }) => ({ sourceKind, status, lastSuccessAt })),
    });
  });
  mac.get("/inbox", (_req, res) => {
    res.json({
      ...envelope(),
      items: store.items(service.assistantId).map(projectItem),
      receipts: notifications(),
    });
  });
  mac.get("/items/:itemId", (req, res) => {
    const item = itemFor(req.params.itemId);
    if (req.query.revision !== undefined && req.query.revision !== itemRevision(item))
      throw new Refused(409);
    res.json({ ...envelope(), item: projectItem(item) });
  });
  mac.get("/receipts/:receiptId", (req, res) => {
    revision.parse(req.query.revision);
    const receipt = notifications().find((r) => r.id === req.params.receiptId);
    if (!receipt || receipt.revision !== req.query.revision) throw new Refused(409);
    res.json({
      ...envelope(),
      receipt,
      item: receipt.itemId ? projectItem(itemFor(receipt.itemId)) : null,
    });
  });
  mac.post("/items/:itemId/actions", (req, res) => {
    const action = actionSchema.parse(req.body);
    const result = store.transaction(() => {
      // Recheck inside the write transaction so revocation from another process wins.
      const grantHash = deviceFor(req);
      const receiptKey = `mobile-assistant:action:${JSON.stringify([grantHash, action.key])}`;
      const digest = hash([req.params.itemId, action]);
      const old = store.serviceState(receiptKey, receiptSchema);
      if (old) {
        if (old.digest !== digest) throw new Refused(409);
        return old.result;
      }
      const item = itemFor(req.params.itemId);
      if (
        itemRevision(item) !== action.revision ||
        !projectItem(item).actions.includes(action.action)
      )
        throw new Refused(409);
      service.applyItemAction({
        version: 1,
        key: action.key,
        type: "item",
        itemId: item.id,
        action: action.action,
        ...(action.action === "snooze"
          ? { until: new Date(Date.now() + 3_600_000).toISOString() }
          : {}),
      });
      const result = {
        ...envelope(),
        key: action.key,
        requestState: "done",
        // A cleared card is gone; answer with a terminal stub so clients still see their action land.
        item: store.getItem(item.id)
          ? projectItem(itemFor(item.id))
          : { ...projectItem(item), state: "dismissed", actions: ["open", "review"] },
      };
      store.putServiceState(receiptKey, { digest, result });
      return result;
    });
    res.json(result);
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
