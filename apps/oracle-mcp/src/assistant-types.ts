import { z } from "zod";

export const assistantIdSchema = z
  .string()
  .min(1)
  .refine((value) => value.trim().length > 0, "Empty identifier");
const id = assistantIdSchema;
export const assistantInstantSchema = z.string().datetime();
const instant = assistantInstantSchema;
const version = z.literal(1);
export const sourceKindSchema = z.enum([
  "chat",
  "gmail",
  "slack",
  "calendar",
  "call",
  "github",
  "beads",
]);
export const sourceRefSchema = z
  .object({
    sourceKind: sourceKindSchema,
    accountId: id,
    externalId: id,
    revision: id,
  })
  .strict();
export const sourceRecordSchema = sourceRefSchema
  .extend({
    version,
    threadId: id,
    authorId: id,
    occurredAt: instant,
    fetchedAt: instant,
    uri: z.string().url(),
    text: z.string(),
    ownerAuthored: z.boolean(),
    /** Slack: a DM or group DM, or a message that tags the owner personally (not a user group). */
    addressesOwner: z.boolean().optional(),
    deleted: z.boolean().optional(),
    // Store-generated fingerprint lets retained history be suppressed without retaining its text.
    contentHash: z
      .string()
      .regex(/^[a-f0-9]{64}$/)
      .optional(),
  })
  .strict();
export const coverageSchema = z
  .object({
    version,
    sourceKind: sourceKindSchema,
    accountId: id,
    scope: id,
    status: z.enum([
      "fixture",
      "ok",
      "partial",
      "stale",
      "unavailable",
      "unauthorized",
      "disabled",
    ]),
    lastSuccessAt: instant.nullable(),
    coveredFrom: instant.nullable(),
    coveredTo: instant.nullable(),
    reason: z.string().nullable(),
  })
  .strict();
export const memoryAreaSchema = z.enum([
  "about",
  "preferences",
  "people",
  "routines",
  "lessons",
  "projects",
]);
export const memoryStatusSchema = z.enum(["tentative", "observed", "stated", "archived"]);
export const memorySchema = z
  .object({
    version,
    id,
    assistantId: id,
    kind: z.enum(["preference", "commitment", "fact"]),
    subject: id,
    predicate: id,
    value: z.string(),
    scope: id,
    confidence: z.number().min(0).max(1),
    sourceRefs: z.array(sourceRefSchema).min(1),
    observedAt: instant,
    state: z.enum(["active", "uncertain", "superseded", "forgotten"]),
    ownerOverride: z.boolean(),
    // Agent-memory fields; absent on passive rows, read as observed (uncertain -> tentative).
    area: memoryAreaSchema.optional(),
    status: memoryStatusSchema.optional(),
    quote: z.string().optional(),
    provenance: z
      .array(
        z
          .object({
            sourceRef: sourceRefSchema,
            actor: id,
            ownerAuthored: z.boolean(),
            occurredAt: instant,
            scope: id,
            extractionVersion: id,
            status: z.enum(["pending", "completed", "cancelled"]).optional(),
          })
          .strict(),
      )
      .optional(),
  })
  .strict();
export const itemSchema = z
  .object({
    version,
    id,
    assistantId: id,
    kind: z.enum(["suggestion", "reminder", "dispatch"]),
    state: z.enum([
      "proposed",
      "accepted",
      "dismissed",
      "snoozed",
      "dispatched",
      "completed",
      "failed",
    ]),
    sourceRefs: z.array(sourceRefSchema),
    whyNow: z.string(),
    /** notify_owner cards: headline, detail and link. Older rows carry everything in whyNow. */
    title: z.string().optional(),
    body: z.string().optional(),
    link: z.string().optional(),
    dueAt: instant.nullable(),
    dispatchId: id.optional(),
    /** Set by 'Do it'; a card nobody picks up within ACCEPT_TIMEOUT_MS goes back to proposed. */
    acceptedAt: instant.optional(),
    invalidatedState: z.enum(["proposed", "accepted", "snoozed"]).optional(),
    /** Set when the owner turns an inbox card into one of their tasks ('→ Task'); unset = untriaged. */
    triagedAt: instant.optional(),
    /** A brief suggestion: the open beads ticket it is, or a proposed new one (juancode-a4u7.9). */
    ticket: z
      .discriminatedUnion("kind", [
        z.object({ kind: z.literal("match"), id }).strict(),
        z
          .object({ kind: z.literal("new"), title: z.string(), project: z.string().optional() })
          .strict(),
      ])
      .optional(),
  })
  .strict();
export const timezoneSchema = z.string().refine((zone) => {
  try {
    new Intl.DateTimeFormat("en", { timeZone: zone });
    return true;
  } catch {
    return false;
  }
}, "Invalid IANA timezone");
export const briefSchema = z
  .object({
    version,
    id,
    assistantId: id,
    localDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
    timezone: timezoneSchema,
    generatedAt: instant,
    coverage: z.array(coverageSchema),
    itemIds: z.array(id),
    /** The written brief (markdown), posted once as an assistant message in the brief chat. */
    text: z.string().optional(),
  })
  .strict();
export const messageSchema = z
  .object({
    version,
    id,
    conversationId: id,
    role: z.enum(["user", "assistant"]),
    text: z.string(),
    createdAt: instant,
  })
  .strict();
export const checkpointSchema = z
  .object({
    version,
    conversationId: id,
    throughMessageId: id,
    summary: z.string(),
    updatedAt: instant,
  })
  .strict();
export const scheduleSchema = z
  .object({
    version,
    id,
    assistantId: id,
    kind: z.enum(["brief", "reminder", "check"]),
    timezone: timezoneSchema,
    expression: id,
    enabled: z.boolean(),
    dueAt: instant.optional(),
    itemId: id.optional(),
    /** check only: what the background run is told to look at, and its label. */
    title: z.string().min(1).max(200).optional(),
    prompt: z.string().min(1).max(8000).optional(),
    model: z.string().min(1).max(100).optional(),
    /** check only: cheap change detector (juancode-ia9j.30); unset = always run. */
    detector: z.record(z.string(), z.unknown()).optional(),
    quietHours: z
      .object({
        start: z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/),
        end: z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/),
      })
      .strict()
      .optional(),
  })
  .strict();
export const occurrenceSchema = z
  .object({
    version,
    id,
    scheduleId: id,
    key: id,
    dueAt: instant,
    timezone: timezoneSchema.optional(),
    state: z
      .enum(["pending", "deferred", "running", "completed", "cancelled", "missed", "failed"])
      .optional(),
    attempts: z.number().int().nonnegative().optional(),
    late: z.boolean().optional(),
    error: z.string().optional(),
    /** check only: the background run this occurrence started. */
    dispatchId: id.optional(),
    /** check only: what its change detector saw at this due time. */
    detector: z.enum(["baseline", "unchanged", "changed", "failed"]).optional(),
  })
  .strict();
export const outboxSchema = z
  .object({
    version,
    id,
    occurrenceId: id,
    key: id,
    text: z.string(),
  })
  .strict();
type JsonValue = string | number | boolean | null | JsonValue[] | { [key: string]: JsonValue };
const jsonValue: z.ZodType<JsonValue> = z.lazy(() =>
  z.union([
    z.string(),
    z.number().finite(),
    z.boolean(),
    z.null(),
    z.array(jsonValue),
    z.record(jsonValue),
  ]),
);
export const actionConfirmationSchema = z
  .object({
    version,
    id,
    assistantId: id,
    itemId: id,
    key: id,
    payload: z.record(jsonValue),
    confirmedAt: instant,
    dispatchId: id.optional(),
  })
  .strict();
export type SourceRef = z.infer<typeof sourceRefSchema>;
export type SourceRecord = z.infer<typeof sourceRecordSchema>;
export type Coverage = z.infer<typeof coverageSchema>;
export type Memory = z.infer<typeof memorySchema>;
export type AssistantItem = z.infer<typeof itemSchema>;
export type Brief = z.infer<typeof briefSchema>;
export type AssistantMessage = z.infer<typeof messageSchema>;
export type Checkpoint = z.infer<typeof checkpointSchema>;
export type AssistantSchedule = z.infer<typeof scheduleSchema>;
export type Occurrence = z.infer<typeof occurrenceSchema>;
export type OutboxEntry = z.infer<typeof outboxSchema>;
export type ActionConfirmation = z.infer<typeof actionConfirmationSchema>;

/** Content-free, unambiguous revision identity; never a CLI session ID. */
export function sourceKey(ref: SourceRef): string {
  const { sourceKind, accountId, externalId, revision } = ref;
  const r = sourceRefSchema.parse({ sourceKind, accountId, externalId, revision });
  return JSON.stringify([r.sourceKind, r.accountId, r.externalId, r.revision]);
}

// Operational IDs only; semantic context belongs in the invalidatable checkpoint.
export const generationStateSchema = z
  .object({
    conversationId: id,
    generationId: id.nullable(),
    turnId: id.nullable(),
    actionKey: id.nullable(),
    lastTurnAt: instant.nullable(),
    contextTokens: z.number().int().nonnegative(),
    actualTokens: z.number().int().nonnegative().nullable(),
    fingerprint: z.string().nullable(),
  })
  .strict();
export type GenerationState = z.infer<typeof generationStateSchema>;

// Operational continuity survives semantic checkpoint revocation; null text requires reconciliation.
export const pendingQuestionSchema = z
  .object({
    id,
    text: z.string().max(256).nullable(),
    textHash: z.string(),
    unscoped: z.boolean().optional(),
    sourceRefs: z.array(sourceRefSchema),
    memories: z.array(z.object({ id, valueHash: z.string() }).strict()),
  })
  .strict();
export type PendingQuestion = z.infer<typeof pendingQuestionSchema>;
