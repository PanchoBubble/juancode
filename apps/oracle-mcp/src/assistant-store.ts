import { createHash, randomUUID } from "node:crypto";
import { chmodSync, closeSync, mkdirSync, openSync } from "node:fs";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { isDeepStrictEqual } from "node:util";
import type { z } from "zod";
import { oracleDir } from "./oracle.ts";
import {
  actionConfirmationSchema,
  assistantIdSchema,
  assistantInstantSchema,
  briefSchema,
  checkpointSchema,
  pendingQuestionSchema,
  type PendingQuestion,
  generationStateSchema,
  type GenerationState,
  coverageSchema,
  itemSchema,
  memorySchema,
  messageSchema,
  occurrenceSchema,
  outboxSchema,
  scheduleSchema,
  sourceKey,
  sourceRecordSchema,
  type ActionConfirmation,
  type AssistantItem,
  type AssistantMessage,
  type AssistantSchedule,
  type Brief,
  type Checkpoint,
  type Coverage,
  type Memory,
  type Occurrence,
  type OutboxEntry,
  type SourceRecord,
  type SourceRef,
} from "./assistant-types.ts";

export interface AssistantJob {
  id: string;
  kind: "extraction" | "occurrence" | "outbox";
  targetId: string;
  token: string;
  leaseUntil: string;
}

/** Durable assistant data only. Dispatch IDs reference Oracle's existing session lifecycle. */
export class AssistantStore {
  private db: DatabaseSync;
  private depth = 0;

  constructor(path = join(oracleDir(), "assistant.sqlite")) {
    if (path !== ":memory:") {
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
      // Secure the file before SQLite can create a journal containing source text.
      closeSync(openSync(path, "a", 0o600));
      chmodSync(path, 0o600);
    }
    this.db = new DatabaseSync(path);
    try {
      this.db.exec("PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000; PRAGMA secure_delete=ON;");
      const current = Number(this.db.prepare("PRAGMA user_version").get()!.user_version);
      if (current > 1) throw new Error(`Unsupported assistant schema version ${current}`);
      if (current === 0)
        this.transaction(() => {
          this.db.exec(`
          CREATE TABLE IF NOT EXISTS assistants (id TEXT PRIMARY KEY);
          CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY, assistant_id TEXT NOT NULL REFERENCES assistants(id)
          );
          CREATE TABLE IF NOT EXISTS messages (
            seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
            conversation_id TEXT NOT NULL REFERENCES conversations(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS sources (id TEXT PRIMARY KEY, body TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS coverage (id TEXT PRIMARY KEY, body TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS memories (
            id TEXT PRIMARY KEY, assistant_id TEXT NOT NULL REFERENCES assistants(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS memory_evidence (
            memory_id TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
            source_id TEXT NOT NULL REFERENCES sources(id), PRIMARY KEY(memory_id, source_id)
          );
          CREATE TABLE IF NOT EXISTS overrides (
            memory_id TEXT PRIMARY KEY REFERENCES memories(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS forgotten_keys (id TEXT PRIMARY KEY);
          CREATE TABLE IF NOT EXISTS tombstones (source_id TEXT PRIMARY KEY REFERENCES sources(id));
          CREATE TABLE IF NOT EXISTS items (
            id TEXT PRIMARY KEY, assistant_id TEXT NOT NULL REFERENCES assistants(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS cleared_items (id TEXT PRIMARY KEY);
          CREATE TABLE IF NOT EXISTS item_evidence (
            item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
            source_id TEXT NOT NULL REFERENCES sources(id), PRIMARY KEY(item_id, source_id)
          );
          CREATE TABLE IF NOT EXISTS briefs (
            id TEXT PRIMARY KEY, assistant_id TEXT NOT NULL REFERENCES assistants(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS brief_items (
            brief_id TEXT NOT NULL REFERENCES briefs(id) ON DELETE CASCADE,
            item_id TEXT NOT NULL REFERENCES items(id), position INTEGER NOT NULL,
            PRIMARY KEY(brief_id, position), UNIQUE(brief_id, item_id)
          );
          CREATE TABLE IF NOT EXISTS checkpoints (
            id TEXT PRIMARY KEY REFERENCES conversations(id),
            message_id TEXT NOT NULL REFERENCES messages(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS source_checkpoints (id TEXT PRIMARY KEY, cursor TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS schedules (
            id TEXT PRIMARY KEY, assistant_id TEXT NOT NULL REFERENCES assistants(id), body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS occurrences (
            id TEXT PRIMARY KEY, schedule_id TEXT NOT NULL REFERENCES schedules(id),
            occurrence_key TEXT NOT NULL, body TEXT NOT NULL, UNIQUE(schedule_id, occurrence_key)
          );
          CREATE TABLE IF NOT EXISTS outbox (
            id TEXT PRIMARY KEY, occurrence_id TEXT NOT NULL REFERENCES occurrences(id),
            delivery_key TEXT NOT NULL UNIQUE, body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS confirmations (
            id TEXT PRIMARY KEY, assistant_id TEXT NOT NULL REFERENCES assistants(id),
            item_id TEXT NOT NULL REFERENCES items(id), action_key TEXT NOT NULL UNIQUE, body TEXT NOT NULL
          );
          CREATE TABLE IF NOT EXISTS jobs (
            id TEXT PRIMARY KEY, kind TEXT NOT NULL, target_id TEXT NOT NULL,
            done INTEGER NOT NULL DEFAULT 0, token TEXT, lease_until TEXT, available_at TEXT NOT NULL,
            UNIQUE(kind, target_id)
          );
          PRAGMA user_version=1;
        `);
        });
      // Outside the version-0 block: v1 databases made before this table existed need it too.
      this.db.exec("CREATE TABLE IF NOT EXISTS cleared_items (id TEXT PRIMARY KEY);");
      this.db.exec(`CREATE TABLE IF NOT EXISTS assistant_questions (
        id TEXT PRIMARY KEY REFERENCES conversations(id), body TEXT NOT NULL
      );`);
      this.db.exec(`CREATE TABLE IF NOT EXISTS assistant_generations (
        id TEXT PRIMARY KEY REFERENCES conversations(id), body TEXT NOT NULL
      );`);
      this.db.exec(`CREATE TABLE IF NOT EXISTS assistant_service_state (
        key TEXT PRIMARY KEY, body TEXT NOT NULL
      );`);
      // Items proposed before triage existed were already the owner's tasks; keep them out of the inbox.
      this.transaction(() => {
        if (
          this.db.prepare("SELECT 1 FROM assistant_service_state WHERE key='triage-backfill'").get()
        )
          return;
        this.db
          .prepare(
            `UPDATE items SET body=json_set(body,'$.triagedAt',?)
             WHERE json_extract(body,'$.state')='proposed' AND json_extract(body,'$.triagedAt') IS NULL
               AND json_extract(body,'$.kind') IS NOT 'dispatch'`,
          )
          .run(new Date().toISOString());
        this.db
          .prepare(
            "INSERT INTO assistant_service_state(key,body) VALUES ('triage-backfill','true')",
          )
          .run();
      });
      // Owner tasks wiped by blanket invalidation before juancode-30p6: put them back in My tasks.
      this.transaction(() => {
        if (
          this.db
            .prepare(
              "SELECT 1 FROM assistant_service_state WHERE key='triaged-invalidation-repair'",
            )
            .get()
        )
          return;
        this.db
          .prepare(
            `UPDATE items SET body=json_remove(json_set(body,
               '$.state',json_extract(body,'$.invalidatedState'),
               '$.title',coalesce(nullif(json_extract(body,'$.title'),''),?)),'$.invalidatedState')
             WHERE json_extract(body,'$.triagedAt') IS NOT NULL AND json_extract(body,'$.state')='dismissed'
               AND json_extract(body,'$.invalidatedState') IS NOT NULL
               AND json_array_length(body,'$.sourceRefs')=0`,
          )
          .run("This task's text was lost; dismiss it if it's done");
        this.db
          .prepare(
            "INSERT INTO assistant_service_state(key,body) VALUES ('triaged-invalidation-repair','true')",
          )
          .run();
      });
      // Telegram notices used to be copied into Today as telegram:* cards (juancode-a4u7.1); drop them once.
      this.transaction(() => {
        if (
          this.db
            .prepare("SELECT 1 FROM assistant_service_state WHERE key='telegram-cards-purged'")
            .get()
        )
          return;
        const ids = "SELECT id FROM items WHERE id LIKE 'telegram:%'";
        this.db.exec(`
          DELETE FROM briefs WHERE id IN (SELECT brief_id FROM brief_items WHERE item_id IN (${ids}));
          DELETE FROM confirmations WHERE item_id IN (${ids});
          DELETE FROM items WHERE id LIKE 'telegram:%';
          INSERT INTO assistant_service_state(key,body) VALUES ('telegram-cards-purged','true');
        `);
      });
      // Owner-dismissed cards used to linger as state='dismissed'; they are cleared for good now
      // (juancode-a4u7.5). System invalidations carry invalidatedState and stay restorable.
      this.transaction(() => {
        if (
          this.db
            .prepare("SELECT 1 FROM assistant_service_state WHERE key='dismissed-items-cleared'")
            .get()
        )
          return;
        for (const row of this.db
          .prepare(
            "SELECT id FROM items WHERE json_extract(body,'$.state')='dismissed' AND json_extract(body,'$.invalidatedState') IS NULL",
          )
          .all())
          this.clearItem(String(row.id));
        this.db
          .prepare(
            "INSERT INTO assistant_service_state(key,body) VALUES ('dismissed-items-cleared','true')",
          )
          .run();
      });
      // Disconnect purges before juancode-79n2.1 wrote a per-record suppression key for every
      // cached record. Forgets leave a tombstone beside the key; those records have none, so lift
      // the key and mark the blank rows refillable. Records that did have derived memories keep
      // theirs (indistinguishable from an owner forget): restoreMemory lifts those (juancode-79n2.6).
      this.transaction(() => {
        if (
          this.db
            .prepare("SELECT 1 FROM assistant_service_state WHERE key='legacy-purge-keys-lifted'")
            .get()
        )
          return;
        const tombstoned = new Set(
          this.db
            .prepare("SELECT source_id FROM tombstones")
            .all()
            .map((r) => String(r.source_id)),
        );
        const revisions = new Map<string, SourceRecord[]>();
        for (const source of this.sources()) {
          const key = this.sourceSuppressionKey(source);
          revisions.set(key, [...(revisions.get(key) ?? []), source]);
        }
        for (const [suppressionKey, records] of revisions) {
          if (records.some((r) => tombstoned.has(sourceKey(r)))) continue;
          if (!this.db.prepare("DELETE FROM forgotten_keys WHERE id=?").run(suppressionKey).changes)
            continue;
          for (const record of records)
            this.db
              .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
              .run("purged:" + sourceKey(record));
        }
        this.db
          .prepare(
            "INSERT INTO assistant_service_state(key,body) VALUES ('legacy-purge-keys-lifted','true')",
          )
          .run();
      });
      this.transaction(() => {
        for (const row of this.db.prepare("SELECT id FROM checkpoints").all())
          this.adoptCheckpointQuestions(this.getCheckpoint(String(row.id))!);
      });
    } catch (error) {
      this.db.close();
      throw error;
    }
  }

  serviceState<T>(key: string, schema: z.ZodType<T>): T | undefined {
    return this.read("SELECT body FROM assistant_service_state WHERE key=?", schema, key);
  }
  putServiceState(key: string, value: unknown): void {
    this.db
      .prepare(
        "INSERT INTO assistant_service_state(key,body) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET body=excluded.body",
      )
      .run(key, JSON.stringify(value));
  }

  close(): void {
    this.db.close();
  }

  /** Differs after any row this connection wrote or any commit by another connection. */
  revision(): string {
    const version = this.db.prepare("PRAGMA data_version").get()!.data_version;
    return `${String(version)}:${String(this.db.prepare("SELECT total_changes() AS n").get()!.n)}`;
  }

  private ingesting = false;
  // Hot read paths run once per row (snapshot, scheduler inspect): prepare each SQL once.
  private statements = new Map<string, ReturnType<DatabaseSync["prepare"]>>();
  private prepared(sql: string) {
    let statement = this.statements.get(sql);
    if (!statement) this.statements.set(sql, (statement = this.db.prepare(sql)));
    return statement;
  }
  private forgotten(id: string): boolean {
    return !!this.prepared("SELECT 1 FROM forgotten_keys WHERE id=?").get(id);
  }

  get inTransaction(): boolean {
    return this.depth > 0;
  }

  /** Called after each outermost commit (the MEMORY.md export listens here). */
  onCommit?: () => void;

  /** Synchronous callbacks only: no network/model work while holding the write lock. */
  transaction<T>(fn: () => T): T {
    const level = this.depth++;
    try {
      this.db.exec(level === 0 ? "BEGIN IMMEDIATE" : `SAVEPOINT assistant_${level}`);
      try {
        const result = fn();
        if (result && typeof (result as { then?: unknown }).then === "function")
          throw new Error("Assistant transactions must be synchronous");
        this.db.exec(level === 0 ? "COMMIT" : `RELEASE assistant_${level}`);
        if (level === 0) this.onCommit?.();
        return result;
      } catch (error) {
        this.db.exec(
          level === 0 ? "ROLLBACK" : `ROLLBACK TO assistant_${level}; RELEASE assistant_${level}`,
        );
        throw error;
      }
    } finally {
      this.depth--;
    }
  }

  private read<T>(sql: string, schema: z.ZodType<T>, ...args: string[]): T | undefined {
    const row = this.prepared(sql).get(...args);
    return row ? schema.parse(JSON.parse(String(row.body))) : undefined;
  }
  private list<T>(sql: string, schema: z.ZodType<T>, ...args: string[]): T[] {
    return this.prepared(sql)
      .all(...args)
      .map((r) => schema.parse(JSON.parse(String(r.body))));
  }
  private requireAssistant(id: string): void {
    if (!this.db.prepare("SELECT id FROM assistants WHERE id=?").get(id))
      throw new Error("Unknown assistant");
  }
  ensureAssistant(id: string = "owner"): string {
    assistantIdSchema.parse(id);
    this.db.prepare("INSERT INTO assistants(id) VALUES (?) ON CONFLICT DO NOTHING").run(id);
    return id;
  }
  createConversation(assistantId: string, id: string = randomUUID()): string {
    assistantIdSchema.parse(id);
    assistantIdSchema.parse(assistantId);
    this.db.prepare("INSERT INTO conversations(id,assistant_id) VALUES (?,?)").run(id, assistantId);
    return id;
  }
  conversations(assistantId: string): string[] {
    return this.db
      .prepare("SELECT id FROM conversations WHERE assistant_id=? ORDER BY rowid")
      .all(assistantId)
      .map((row) => String(row.id));
  }
  appendMessage(input: AssistantMessage): AssistantMessage {
    const message = messageSchema.parse(input);
    const old = this.read("SELECT body FROM messages WHERE id=?", messageSchema, message.id);
    if (old) {
      if (!isDeepStrictEqual(old, message))
        throw new Error("Message ID already has different content");
      return old;
    }
    this.db
      .prepare("INSERT INTO messages(id,conversation_id,body) VALUES (?,?,?)")
      .run(message.id, message.conversationId, JSON.stringify(message));
    return message;
  }
  messages(conversationId: string): AssistantMessage[] {
    return this.list(
      "SELECT body FROM messages WHERE conversation_id=? ORDER BY seq",
      messageSchema,
      conversationId,
    );
  }
  /** Independent history remains visible, but pre-correction/forget turns are excluded from generation. */
  contextMessages(conversationId: string): AssistantMessage[] {
    return this.messages(conversationId).filter(
      (message) =>
        !this.db
          .prepare("SELECT id FROM forgotten_keys WHERE id=?")
          .get(this.messageSuppressionKey(message.id)),
    );
  }
  private messageSuppressionKey(id: string): string {
    return createHash("sha256")
      .update(JSON.stringify(["message", id]))
      .digest("hex");
  }
  putSource(input: SourceRecord): SourceRecord {
    const source = sourceRecordSchema.parse(input);
    return this.transaction(() => {
      const key = sourceKey(source);
      source.contentHash = createHash("sha256")
        .update(source.text.trim().replace(/\s+/g, " "))
        .digest("hex");
      if (
        source.text &&
        this.db
          .prepare("SELECT id FROM forgotten_keys WHERE id=?")
          .get("content:" + source.contentHash)
      )
        this.db
          .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
          .run(this.sourceSuppressionKey(source));
      if (this.isSuppressed(source)) source.text = "";
      this.db
        .prepare("INSERT INTO sources(id,body) VALUES (?,?) ON CONFLICT DO NOTHING")
        .run(key, JSON.stringify(source));
      // A revision blanked by a disconnect purge is cached afresh once re-enabled (not suppressed).
      if (
        source.text &&
        this.db.prepare("DELETE FROM forgotten_keys WHERE id=?").run("purged:" + key).changes
      ) {
        this.db.prepare("UPDATE sources SET body=? WHERE id=?").run(JSON.stringify(source), key);
        // A fresh job; a worker still holding the old lease can no longer complete it.
        this.db
          .prepare(
            "UPDATE jobs SET done=0,token=NULL,lease_until=NULL WHERE kind='extraction' AND target_id=?",
          )
          .run(key);
      }
      if (!this.isSuppressed(source)) this.enqueue("extraction", key);
      if (!this.ingesting) this.refreshPendingQuestions();
      return this.getSource(source)!;
    });
  }
  sources(): SourceRecord[] {
    return this.list("SELECT body FROM sources ORDER BY rowid", sourceRecordSchema);
  }
  /** Only the rows whose sourceKey is in keys: parses just those, not the whole corpus. */
  sourcesByKey(keys: Iterable<string>): SourceRecord[] {
    return this.list(
      "SELECT body FROM sources WHERE id IN (SELECT value FROM json_each(?)) ORDER BY rowid",
      sourceRecordSchema,
      JSON.stringify([...keys]),
    );
  }
  getSource(ref: SourceRef): SourceRecord | undefined {
    return this.read("SELECT body FROM sources WHERE id=?", sourceRecordSchema, sourceKey(ref));
  }
  putCoverage(input: Coverage): void {
    const value = coverageSchema.parse(input);
    this.transaction(() => {
      this.db
        .prepare(
          "INSERT INTO coverage(id,body) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
        )
        .run(
          JSON.stringify([value.sourceKind, value.accountId, value.scope]),
          JSON.stringify(value),
        );
      if (!this.ingesting) this.refreshPendingQuestions();
    });
  }

  coverage(): Coverage[] {
    return this.list("SELECT body FROM coverage ORDER BY id", coverageSchema);
  }
  /** Persist a fetched page and its cursor together; a failed page is retried in full. */
  ingest(input: { sources: SourceRecord[]; coverage: Coverage; cursor: string }): void {
    if (typeof input.cursor !== "string") throw new Error("Invalid cursor");
    this.transaction(() => {
      // One question refresh per page: it rescans every source (O(N^2) when run per row).
      this.ingesting = true;
      try {
        for (const source of input.sources) this.putSource(source);
        this.putCoverage(input.coverage);
      } finally {
        this.ingesting = false;
      }
      this.refreshPendingQuestions();
      const c = coverageSchema.parse(input.coverage);
      this.db
        .prepare(
          "INSERT INTO source_checkpoints(id,cursor) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET cursor=excluded.cursor",
        )
        .run(JSON.stringify([c.sourceKind, c.accountId, c.scope]), input.cursor);
    });
  }
  sourceCursor(
    sourceKind: Coverage["sourceKind"],
    accountId: string,
    scope: string,
  ): string | undefined {
    const row = this.db
      .prepare("SELECT cursor FROM source_checkpoints WHERE id=?")
      .get(JSON.stringify([sourceKind, accountId, scope]));
    return row ? String(row.cursor) : undefined;
  }
  /** Every saved cursor of one source kind, across accounts and scopes. */
  sourceCursors(sourceKind: Coverage["sourceKind"]): { id: string; cursor: string }[] {
    return this.db
      .prepare("SELECT id, cursor FROM source_checkpoints WHERE id LIKE ? ORDER BY id")
      .all(`${JSON.stringify([sourceKind]).slice(0, -1)},%`)
      .map((r) => ({ id: String(r.id), cursor: String(r.cursor) }));
  }
  private evidence(
    table: "memory_evidence" | "item_evidence",
    id: string,
    refs: SourceRef[],
  ): void {
    const column = table === "memory_evidence" ? "memory_id" : "item_id";
    this.db.prepare(`DELETE FROM ${table} WHERE ${column}=?`).run(id);
    for (const ref of refs) {
      const key = sourceKey(ref);
      if (this.isSuppressed(ref))
        throw new Error("Source was forgotten; cannot reuse it as evidence");
      this.db
        .prepare(`INSERT INTO ${table}(${column},source_id) VALUES (?,?) ON CONFLICT DO NOTHING`)
        .run(id, key);
    }
  }
  putMemory(input: Memory): void {
    const memory = memorySchema.parse(input);
    if (memory.ownerOverride || memory.state === "forgotten")
      throw new Error("Use correctMemory/forgetMemory for owner changes");
    this.transaction(() => {
      if (this.db.prepare("SELECT id FROM forgotten_keys WHERE id=?").get(this.memoryKey(memory)))
        throw new Error("Memory was forgotten");
      const old = this.getMemory(memory.id);
      if (old?.ownerOverride || old?.state === "forgotten")
        throw new Error("Owner memory changes cannot be overwritten");
      if (old && old.assistantId !== memory.assistantId)
        throw new Error("Memory belongs to another assistant");
      this.db
        .prepare(
          "INSERT INTO memories(id,assistant_id,body) VALUES (?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
        )
        .run(memory.id, memory.assistantId, JSON.stringify(memory));
      this.evidence("memory_evidence", memory.id, memory.sourceRefs);
    });
  }
  getMemory(id: string): Memory | undefined {
    return this.read("SELECT body FROM memories WHERE id=?", memorySchema, id);
  }
  memories(assistantId: string, includeSuperseded = false): Memory[] {
    return this.list(
      "SELECT body FROM memories WHERE assistant_id=? ORDER BY rowid",
      memorySchema,
      assistantId,
    ).filter(
      (m) =>
        m.state === "active" ||
        m.state === "uncertain" ||
        (includeSuperseded && m.state === "superseded"),
    );
  }
  correctMemory(id: string, value: string, observedAt: string): Memory {
    return this.transaction(() => {
      const old = this.getMemory(id);
      if (!old || old.state === "forgotten") throw new Error("Unknown or forgotten memory");
      const corrected = memorySchema.parse({
        ...old,
        value,
        observedAt,
        state: "active",
        ownerOverride: true,
      });
      for (const related of this.memories(old.assistantId, true)) {
        if (related.id !== id && this.memoryKey(related) === this.memoryKey(old))
          this.db
            .prepare("UPDATE memories SET body=? WHERE id=?")
            .run(JSON.stringify({ ...related, state: "superseded" }), related.id);
      }
      this.db.prepare("UPDATE memories SET body=? WHERE id=?").run(JSON.stringify(corrected), id);
      this.db
        .prepare(
          "INSERT INTO overrides(memory_id,body) VALUES (?,?) ON CONFLICT(memory_id) DO UPDATE SET body=excluded.body",
        )
        .run(id, JSON.stringify({ version: 1, value, observedAt }));
      // Correction revokes source-derived questions even when they omitted the memory ID.
      const refs = new Set(old.sourceRefs.map(sourceKey));
      for (const conversation of this.conversations(old.assistantId))
        this.putPendingQuestions(
          conversation,
          this.pendingQuestions(conversation).map((q) => ({
            ...q,
            text:
              q.memories.some((m) => m.id === old.id) ||
              q.sourceRefs.some((ref) => refs.has(sourceKey(ref)))
                ? null
                : q.text,
          })),
        );
      this.invalidateDerived(old.assistantId);
      return corrected;
    });
  }
  /** Revoke pending plans citing changed memory evidence; real dispatch outcomes are immutable. */
  invalidateMemoryEvidence(memory: Memory): void {
    this.transaction(() => {
      const refs = new Set(memory.sourceRefs.map(sourceKey));
      for (const item of this.items(memory.assistantId)) {
        if (
          item.dispatchId ||
          !["proposed", "accepted", "snoozed"].includes(item.state) ||
          !item.sourceRefs.some((ref) => refs.has(sourceKey(ref)))
        )
          continue;
        this.invalidateItem(item);
        this.db
          .prepare(
            "DELETE FROM briefs WHERE id IN (SELECT brief_id FROM brief_items WHERE item_id=?)",
          )
          .run(item.id);
      }
      this.refreshPendingQuestions();
      // Checkpoints have no evidence links, so a semantic summary must be rebuilt.
      this.db
        .prepare(
          "DELETE FROM checkpoints WHERE id IN (SELECT id FROM conversations WHERE assistant_id=?)",
        )
        .run(memory.assistantId);
    });
  }
  invalidateContextHistory(assistantId: string): void {
    this.refreshPendingQuestions();
    for (const conversation of this.conversations(assistantId)) {
      this.putPendingQuestions(
        conversation,
        this.pendingQuestions(conversation).map((q) => ({
          ...q,
          text: q.unscoped ? null : q.text,
        })),
      );
      this.invalidateConversationHistory(conversation);
    }
  }
  private invalidateConversationHistory(conversationId: string): void {
    for (const message of this.messages(conversationId))
      this.db
        .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
        .run(this.messageSuppressionKey(message.id));
    this.db.prepare("DELETE FROM checkpoints WHERE id=?").run(conversationId);
  }
  private invalidateDerived(assistantId: string): void {
    this.invalidateContextHistory(assistantId);
    this.db.prepare("DELETE FROM briefs WHERE assistant_id=?").run(assistantId);
    for (const item of this.items(assistantId))
      // The owner's tasks are theirs: only erased or forgotten evidence they cite revokes them.
      if (
        !item.triagedAt ||
        item.sourceRefs.some((ref) => this.isSuppressed(ref) || !this.getSource(ref)?.text)
      )
        this.invalidateItem(item);
  }
  private invalidateItem(item: AssistantItem): void {
    // An owner task keeps its title (theirs, not source text) so restoring it never needs a placeholder.
    const title = item.triagedAt ? item.title : undefined;
    const invalidated = { ...item, whyNow: "", title, body: undefined, link: undefined };
    if (!item.dispatchId && ["proposed", "accepted", "snoozed"].includes(item.state)) {
      invalidated.invalidatedState = item.state as "proposed" | "accepted" | "snoozed";
      invalidated.state = "dismissed";
    }
    // Preserve the prior owner state separately; only validated regeneration may restore it.
    this.db.prepare("UPDATE items SET body=? WHERE id=?").run(JSON.stringify(invalidated), item.id);
  }
  private memoryKey(memory: Memory): string {
    return createHash("sha256")
      .update(JSON.stringify([memory.assistantId, memory.scope, memory.subject, memory.predicate]))
      .digest("hex");
  }
  private sourceSuppressionKey(ref: SourceRef): string {
    return createHash("sha256")
      .update(JSON.stringify([ref.sourceKind, ref.accountId, ref.externalId]))
      .digest("hex");
  }
  isSuppressed(ref: SourceRef): boolean {
    return (
      this.forgotten(this.sourceSuppressionKey(ref)) ||
      this.forgotten(this.accountFence(ref.sourceKind, ref.accountId))
    );
  }
  memorySuppressed(memory: Memory): boolean {
    return this.forgotten(this.memoryKey(memory));
  }
  /** Explicit owner restoration; old evidence text and completed jobs stay erased. */
  restoreMemory(
    input: Memory,
    observedAt: string,
    ownerOverride = true,
    source?: SourceRecord,
  ): Memory {
    const memory = memorySchema.parse(input);
    return this.transaction(() => {
      this.db.prepare("DELETE FROM forgotten_keys WHERE id=?").run(this.memoryKey(memory));
      for (const ref of memory.sourceRefs) {
        this.db
          .prepare("DELETE FROM forgotten_keys WHERE id=?")
          .run(this.sourceSuppressionKey(ref));
        this.db.prepare("DELETE FROM tombstones WHERE source_id=?").run(sourceKey(ref));
      }
      const old = this.getMemory(memory.id);
      if (!old || old.state !== "forgotten" || old.assistantId !== memory.assistantId)
        throw new Error("Memory is not forgotten or belongs to another assistant");
      this.db.prepare("DELETE FROM memories WHERE id=?").run(memory.id);
      if (source) this.putSource(source); // evidence row, now that its suppression is lifted
      this.putMemory({
        ...memory,
        ownerOverride: false,
        state: ownerOverride ? "active" : memory.state,
      });
      // The agent's own restore stays updatable; only an explicit owner restore freezes the slot.
      if (!ownerOverride) return this.getMemory(memory.id)!;
      return this.correctMemory(memory.id, memory.value, observedAt);
    });
  }
  /** Drop only uncited cache text; keep revision/provenance markers and fence outstanding readers. */
  expireSourceCache(before: string): void {
    assistantInstantSchema.parse(before);
    this.transaction(() => {
      for (const source of this.sources()) {
        if (Date.parse(source.fetchedAt) >= Date.parse(before)) continue;
        const cited = this.db
          .prepare("SELECT memory_id FROM memory_evidence WHERE source_id=?")
          .all(sourceKey(source))
          .some((row) => {
            const m = this.getMemory(String(row.memory_id));
            return m?.state === "active" || m?.state === "uncertain";
          });
        if (!cited) this.eraseSource(source);
      }
    });
  }
  private accountFence(sourceKind: SourceRef["sourceKind"], accountId: string): string {
    return createHash("sha256")
      .update(JSON.stringify(["account", sourceKind, accountId]))
      .digest("hex");
  }
  /**
   * Disconnect purge: fence the account until re-enabled, drop its cached text and the memories
   * derived from it. Unlike forgetMemory() this leaves no permanent per-record, memory-slot or
   * content suppression, so a later re-enable can read the same records again (juancode-79n2.1).
   */
  purgeSourceAccount(sourceKind: SourceRef["sourceKind"], accountId: string): void {
    this.transaction(() => {
      this.db
        .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
        .run(this.accountFence(sourceKind, accountId));
      const records = this.sources().filter(
        (s) => s.sourceKind === sourceKind && s.accountId === accountId,
      );
      const affected = new Set<string>();
      for (const source of records) {
        const key = sourceKey(source);
        for (const row of this.db
          .prepare("SELECT memory_id FROM memory_evidence WHERE source_id=?")
          .all(key)) {
          const memory = this.getMemory(String(row.memory_id));
          if (!memory || memory.state === "forgotten") continue;
          affected.add(memory.assistantId);
          this.db.prepare("DELETE FROM overrides WHERE memory_id=?").run(memory.id);
          this.db.prepare("DELETE FROM memories WHERE id=?").run(memory.id); // evidence cascades
        }
        this.eraseSource(source);
        // Marks the blank row as refillable by putSource() once the account fence is lifted.
        this.db
          .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
          .run("purged:" + key);
      }
      for (const assistantId of affected) this.invalidateDerived(assistantId);
    });
  }
  /** Explicit re-enable: lift the disconnect fence and drop rows of superseded scopes. */
  reenableSourceAccount(
    sourceKind: SourceRef["sourceKind"],
    accountId: string,
    scope: string,
  ): void {
    this.transaction(() => {
      this.db
        .prepare("DELETE FROM forgotten_keys WHERE id=?")
        .run(this.accountFence(sourceKind, accountId));
      for (const table of ["coverage", "source_checkpoints"])
        this.db
          .prepare(
            `DELETE FROM ${table} WHERE json_extract(id,'$[0]')=? AND json_extract(id,'$[1]')=? AND json_extract(id,'$[2]')<>?`,
          )
          .run(sourceKind, accountId, scope);
      this.refreshPendingQuestions();
    });
  }
  retractSource(ref: SourceRef): void {
    this.transaction(() => {
      const deletion = this.getSource(ref);
      if (!deletion) throw new Error("Unknown source");
      for (const source of this.sources().filter(
        (s) =>
          s.sourceKind === ref.sourceKind &&
          s.accountId === ref.accountId &&
          s.externalId === ref.externalId &&
          Date.parse(s.occurredAt) <= Date.parse(deletion.occurredAt),
      )) {
        const rows = this.db
          .prepare("SELECT memory_id FROM memory_evidence WHERE source_id=?")
          .all(sourceKey(source));
        this.eraseSource(source); // first, so invalidation sees which tasks cite erased text
        for (const row of rows)
          this.invalidateDerived(this.getMemory(String(row.memory_id))!.assistantId);
      }
    });
  }
  /** Conservatively suppress the whole record when it repeats a forgotten claim. */
  suppressSource(source: SourceRef): void {
    this.transaction(() => {
      for (const row of this.db
        .prepare("SELECT memory_id FROM memory_evidence WHERE source_id=?")
        .all(sourceKey(source)))
        this.forgetMemory(String(row.memory_id));
      this.db
        .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
        .run(this.sourceSuppressionKey(source));
      for (const record of this.sources().filter(
        (r) =>
          r.sourceKind === source.sourceKind &&
          r.accountId === source.accountId &&
          r.externalId === source.externalId,
      ))
        this.eraseSource(record);
    });
  }
  /** Keep bounded supporting excerpts rather than the entire cited message. */
  retainSourceExcerpts(source: SourceRef, excerpts: string[]): void {
    this.db
      .prepare("UPDATE sources SET body=json_set(body,'$.text',?) WHERE id=?")
      .run([...new Set(excerpts)].join("\n"), sourceKey(source));
  }
  private eraseSource(source: SourceRef): void {
    const key = sourceKey(source);
    this.db.prepare("UPDATE sources SET body=json_set(body,'$.text','') WHERE id=?").run(key);
    this.db
      .prepare(
        "UPDATE jobs SET done=1,token=NULL,lease_until=NULL WHERE kind='extraction' AND target_id=?",
      )
      .run(key);
  }
  forgetMemory(id: string): void {
    this.transaction(() => {
      const old = this.getMemory(id);
      if (!old) throw new Error("Unknown memory");
      if (old.state === "forgotten") return;
      const pending = this.memories(old.assistantId, true)
        .filter((memory) => this.memoryKey(memory) === this.memoryKey(old))
        .flatMap((memory) => memory.sourceRefs);
      const seen = new Set<string>();
      while (pending.length) {
        const ref = pending.pop()!;
        const suppressionKey = this.sourceSuppressionKey(ref);
        if (seen.has(suppressionKey)) continue;
        seen.add(suppressionKey);
        const revisions = this.db
          .prepare(
            `SELECT id FROM sources WHERE
          json_extract(body,'$.sourceKind')=? AND json_extract(body,'$.accountId')=?
          AND json_extract(body,'$.externalId')=?`,
          )
          .all(ref.sourceKind, ref.accountId, ref.externalId);
        this.db
          .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
          .run(suppressionKey);
        for (const revision of revisions) {
          const key = String(revision.id);
          const cached = this.read("SELECT body FROM sources WHERE id=?", sourceRecordSchema, key)!;
          if (cached.contentHash)
            this.db
              .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
              .run("content:" + cached.contentHash);
          this.db
            .prepare(
              "UPDATE jobs SET done=1,token=NULL,lease_until=NULL WHERE kind='extraction' AND target_id=?",
            )
            .run(key);
          this.db
            .prepare("INSERT INTO tombstones(source_id) VALUES (?) ON CONFLICT DO NOTHING")
            .run(key);
          this.db.prepare("UPDATE sources SET body=json_set(body,'$.text','') WHERE id=?").run(key);
          // Shared evidence can otherwise resurrect the same forgotten text through another memory.
          const related = this.db
            .prepare("SELECT memory_id FROM memory_evidence WHERE source_id=?")
            .all(key);
          for (const row of related) {
            const memory = this.getMemory(String(row.memory_id))!;
            if (memory.state === "forgotten") continue;
            pending.push(...memory.sourceRefs);
            this.db
              .prepare("INSERT INTO forgotten_keys(id) VALUES (?) ON CONFLICT DO NOTHING")
              .run(this.memoryKey(memory));
            this.db.prepare("UPDATE memories SET body=? WHERE id=?").run(
              JSON.stringify({
                ...memory,
                subject: "forgotten",
                predicate: "forgotten",
                value: "",
                state: "forgotten",
                scope: "forgotten",
                provenance: [],
                ownerOverride: true,
                quote: undefined,
              }),
              memory.id,
            );
            this.db.prepare("DELETE FROM overrides WHERE memory_id=?").run(memory.id);
            this.invalidateDerived(memory.assistantId);
          }
        }
      }
      this.db
        .prepare(
          "DELETE FROM memory_evidence WHERE memory_id IN (SELECT id FROM memories WHERE json_extract(body,'$.state')='forgotten')",
        )
        .run();
      this.invalidateDerived(old.assistantId);
    });
  }
  /** The owner cleared this card: delete it and remember the id so producers cannot recreate it. */
  clearItem(id: string): void {
    this.transaction(() => {
      this.db
        .prepare(
          "DELETE FROM briefs WHERE id IN (SELECT brief_id FROM brief_items WHERE item_id=?)",
        )
        .run(id);
      this.db.prepare("DELETE FROM brief_items WHERE item_id=?").run(id);
      this.db.prepare("DELETE FROM confirmations WHERE item_id=?").run(id);
      this.db.prepare("DELETE FROM items WHERE id=?").run(id); // item_evidence cascades
      this.db.prepare("INSERT INTO cleared_items(id) VALUES (?) ON CONFLICT DO NOTHING").run(id);
    });
  }
  isCleared(id: string): boolean {
    return !!this.db.prepare("SELECT 1 FROM cleared_items WHERE id=?").get(id);
  }
  putItem(input: AssistantItem): void {
    const item = itemSchema.parse(input);
    if (this.isCleared(item.id)) return;
    // Explicit item writes (including owner dismissal) supersede system invalidation.
    delete item.invalidatedState;
    this.transaction(() => {
      const old = this.getItem(item.id);
      if (old && old.assistantId !== item.assistantId)
        throw new Error("Item belongs to another assistant");
      // The owner's triage survives rewrites (planner refresh, notify_owner repeats).
      if (old?.triagedAt && !item.triagedAt) item.triagedAt = old.triagedAt;
      // An owner task always keeps its text: a rewrite without one keeps the old, else whyNow.
      if (item.triagedAt && !item.title?.trim())
        item.title = old?.title?.trim() || item.whyNow.trim() || undefined;
      this.db
        .prepare(
          "INSERT INTO items(id,assistant_id,body) VALUES (?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
        )
        .run(item.id, item.assistantId, JSON.stringify(item));
      this.evidence("item_evidence", item.id, item.sourceRefs);
    });
  }
  getItem(id: string): AssistantItem | undefined {
    return this.read("SELECT body FROM items WHERE id=?", itemSchema, id);
  }
  items(assistantId: string): AssistantItem[] {
    return this.list(
      "SELECT body FROM items WHERE assistant_id=? ORDER BY rowid",
      itemSchema,
      assistantId,
    );
  }
  putBrief(input: Brief): void {
    const brief = briefSchema.parse(input);
    this.transaction(() => {
      const old = this.getBrief(brief.id);
      if (old && old.assistantId !== brief.assistantId)
        throw new Error("Brief belongs to another assistant");
      this.db
        .prepare(
          "INSERT INTO briefs(id,assistant_id,body) VALUES (?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
        )
        .run(brief.id, brief.assistantId, JSON.stringify(brief));
      this.db.prepare("DELETE FROM brief_items WHERE brief_id=?").run(brief.id);
      brief.itemIds.forEach((id, position) => {
        if (this.getItem(id)?.assistantId !== brief.assistantId)
          throw new Error("Unknown item or wrong assistant");
        this.db
          .prepare("INSERT INTO brief_items(brief_id,item_id,position) VALUES (?,?,?)")
          .run(brief.id, id, position);
      });
    });
  }
  getBrief(id: string): Brief | undefined {
    return this.read("SELECT body FROM briefs WHERE id=?", briefSchema, id);
  }
  briefs(assistantId: string): Brief[] {
    return this.list(
      "SELECT body FROM briefs WHERE assistant_id=? ORDER BY rowid",
      briefSchema,
      assistantId,
    );
  }
  putCheckpoint(input: Checkpoint): void {
    const checkpoint = checkpointSchema.parse(input);
    const message = this.read(
      "SELECT body FROM messages WHERE id=?",
      messageSchema,
      checkpoint.throughMessageId,
    );
    if (message?.conversationId !== checkpoint.conversationId)
      throw new Error("Checkpoint message belongs to another conversation");
    this.db
      .prepare(
        "INSERT INTO checkpoints(id,message_id,body) VALUES (?,?,?) ON CONFLICT(id) DO UPDATE SET message_id=excluded.message_id,body=excluded.body",
      )
      .run(checkpoint.conversationId, checkpoint.throughMessageId, JSON.stringify(checkpoint));
    this.adoptCheckpointQuestions(checkpoint);
  }
  getCheckpoint(conversationId: string): Checkpoint | undefined {
    return this.read("SELECT body FROM checkpoints WHERE id=?", checkpointSchema, conversationId);
  }
  private adoptCheckpointQuestions(checkpoint: Checkpoint): void {
    if (
      this.db
        .prepare("SELECT id FROM assistant_questions WHERE id=?")
        .get(checkpoint.conversationId)
    )
      return;
    let summary: { openQuestions?: unknown };
    try {
      summary = JSON.parse(checkpoint.summary);
    } catch {
      return;
    }
    if (
      !summary ||
      !Array.isArray(summary.openQuestions) ||
      summary.openQuestions.length > 4 ||
      summary.openQuestions.some((q) => typeof q !== "string" || q.length > 256)
    )
      return;
    // Legacy summaries cannot establish safe per-question provenance.
    this.putPendingQuestions(
      checkpoint.conversationId,
      summary.openQuestions.map((text) => ({
        id: randomUUID(),
        text,
        textHash: createHash("sha256").update(JSON.stringify(text)).digest("hex"),
        unscoped: true,
        sourceRefs: this.sources().map(({ sourceKind, accountId, externalId, revision }) => ({
          sourceKind,
          accountId,
          externalId,
          revision,
        })),
        memories: [],
      })),
    );
  }
  /** Revoke private question text, retaining only its operational ID and digest. */
  refreshPendingQuestions(): void {
    const ids = this.db
      .prepare("SELECT id FROM assistant_questions")
      .all()
      .map((row) => String(row.id))
      .filter((id) => this.pendingQuestions(id).some((q) => q.text !== null));
    // Nothing left to revoke: skip parsing the whole source corpus.
    if (!ids.length) return;
    const records = this.sources();
    const access = this.coverage();
    const available = (ref: SourceRef): boolean => {
      if (
        this.isSuppressed(ref) ||
        access.some(
          (c) =>
            c.sourceKind === ref.sourceKind &&
            c.accountId === ref.accountId &&
            ["disabled", "unauthorized", "unavailable"].includes(c.status),
        )
      )
        return false;
      const same = records.filter(
        (s) =>
          s.sourceKind === ref.sourceKind &&
          s.accountId === ref.accountId &&
          s.externalId === ref.externalId,
      );
      const newer = (a: SourceRecord, b: SourceRecord) =>
        Date.parse(a.fetchedAt) - Date.parse(b.fetchedAt) ||
        Date.parse(a.occurredAt) - Date.parse(b.occurredAt);
      const latest = same.reduce<SourceRecord | undefined>(
        (a, b) => (!a || newer(b, a) > 0 ? b : a),
        undefined,
      );
      return (
        !!latest &&
        !same.some((s) => newer(s, latest) === 0 && s.deleted) &&
        same.some(
          (s) => s.revision === ref.revision && newer(s, latest) === 0 && !!s.text && !s.deleted,
        )
      );
    };
    for (const id of ids) {
      const questions = this.pendingQuestions(id);
      let changed = false;
      for (const q of questions) {
        if (q.text === null) continue;
        if (
          q.sourceRefs.some((ref) => !available(ref)) ||
          q.memories.some((dep) => {
            const m = this.getMemory(dep.id);
            return (
              !m ||
              !["active", "uncertain"].includes(m.state) ||
              this.memorySuppressed(m) ||
              createHash("sha256").update(JSON.stringify(m.value)).digest("hex") !==
                dep.valueHash ||
              m.sourceRefs.some((ref) => !available(ref))
            );
          })
        ) {
          q.text = null;
          changed = true;
        }
      }
      if (changed) {
        this.putPendingQuestions(id, questions);
        // Restoring access later must not restore an already-revoked paraphrase.
        this.invalidateConversationHistory(id);
      }
    }
  }
  pendingQuestions(conversationId: string): PendingQuestion[] {
    const row = this.db
      .prepare("SELECT body FROM assistant_questions WHERE id=?")
      .get(conversationId);
    return row
      ? (JSON.parse(String(row.body)) as unknown[]).map((q) => pendingQuestionSchema.parse(q))
      : [];
  }
  putPendingQuestions(conversationId: string, questions: PendingQuestion[]): void {
    const body = questions.map((q) => pendingQuestionSchema.parse(q));
    if (body.length > 4) throw new Error("Pending question capacity exceeded");
    this.db
      .prepare(
        `INSERT INTO assistant_questions(id,body) VALUES (?,?)
      ON CONFLICT(id) DO UPDATE SET body=excluded.body`,
      )
      .run(conversationId, JSON.stringify(body));
  }
  generationState(conversationId: string): GenerationState {
    return (
      this.read(
        "SELECT body FROM assistant_generations WHERE id=?",
        generationStateSchema,
        conversationId,
      ) ?? {
        conversationId,
        generationId: null,
        turnId: null,
        actionKey: null,
        lastTurnAt: null,
        contextTokens: 0,
        actualTokens: null,
        fingerprint: null,
      }
    );
  }
  putGenerationState(input: GenerationState): void {
    const state = generationStateSchema.parse(input);
    this.db
      .prepare(
        "INSERT INTO assistant_generations(id,body) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
      )
      .run(state.conversationId, JSON.stringify(state));
  }
  actions(assistantId: string): ActionConfirmation[] {
    return this.list(
      "SELECT body FROM confirmations WHERE assistant_id=? ORDER BY rowid",
      actionConfirmationSchema,
      assistantId,
    );
  }
  putSchedule(input: AssistantSchedule): void {
    const schedule = scheduleSchema.parse(input);
    const old = this.read("SELECT body FROM schedules WHERE id=?", scheduleSchema, schedule.id);
    if (old && old.assistantId !== schedule.assistantId)
      throw new Error("Schedule belongs to another assistant");
    this.db
      .prepare(
        "INSERT INTO schedules(id,assistant_id,body) VALUES (?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
      )
      .run(schedule.id, schedule.assistantId, JSON.stringify(schedule));
  }
  /** Removes a schedule with its occurrences, their queued jobs and outbox rows. */
  deleteSchedule(assistantId: string, id: string): boolean {
    return this.transaction(() => {
      const old = this.read("SELECT body FROM schedules WHERE id=?", scheduleSchema, id);
      if (!old || old.assistantId !== assistantId) return false;
      const occ = "SELECT id FROM occurrences WHERE schedule_id=?";
      const box = `SELECT id FROM outbox WHERE occurrence_id IN (${occ})`;
      this.db.prepare(`DELETE FROM jobs WHERE kind='outbox' AND target_id IN (${box})`).run(id);
      this.db.prepare(`DELETE FROM outbox WHERE occurrence_id IN (${occ})`).run(id);
      this.db.prepare(`DELETE FROM jobs WHERE kind='occurrence' AND target_id IN (${occ})`).run(id);
      this.db.prepare("DELETE FROM occurrences WHERE schedule_id=?").run(id);
      this.db.prepare("DELETE FROM schedules WHERE id=?").run(id);
      this.db.prepare("DELETE FROM assistant_service_state WHERE key=?").run(`detector:${id}`);
      return true;
    });
  }
  schedules(assistantId: string): AssistantSchedule[] {
    return this.list(
      "SELECT body FROM schedules WHERE assistant_id=? ORDER BY rowid",
      scheduleSchema,
      assistantId,
    );
  }
  private enqueue(
    kind: AssistantJob["kind"],
    targetId: string,
    availableAt = "1970-01-01T00:00:00.000Z",
  ): void {
    this.db
      .prepare(
        "INSERT INTO jobs(id,kind,target_id,available_at) VALUES (?,?,?,?) ON CONFLICT(kind,target_id) DO NOTHING",
      )
      .run(randomUUID(), kind, targetId, availableAt);
  }
  enqueueExtraction(ref: SourceRef): void {
    this.transaction(() => {
      if (!this.getSource(ref)) throw new Error("Unknown source");
      if (this.isSuppressed(ref)) throw new Error("Forgotten source");
      this.enqueue("extraction", sourceKey(ref));
    });
  }
  putOccurrence(input: Occurrence): Occurrence {
    const occurrence = occurrenceSchema.parse(input);
    return this.transaction(() => {
      const old = this.read(
        "SELECT body FROM occurrences WHERE schedule_id=? AND occurrence_key=?",
        occurrenceSchema,
        occurrence.scheduleId,
        occurrence.key,
      );
      if (old) return old;
      this.db
        .prepare("INSERT INTO occurrences(id,schedule_id,occurrence_key,body) VALUES (?,?,?,?)")
        .run(occurrence.id, occurrence.scheduleId, occurrence.key, JSON.stringify(occurrence));
      this.enqueue("occurrence", occurrence.id, occurrence.dueAt);
      return occurrence;
    });
  }
  putOutbox(input: OutboxEntry): OutboxEntry {
    const entry = outboxSchema.parse(input);
    return this.transaction(() => {
      const old = this.read(
        "SELECT body FROM outbox WHERE delivery_key=?",
        outboxSchema,
        entry.key,
      );
      if (old) {
        if (old.occurrenceId !== entry.occurrenceId || old.text !== entry.text)
          throw new Error("Outbox key has different content");
        return old;
      }
      this.db
        .prepare("INSERT INTO outbox(id,occurrence_id,delivery_key,body) VALUES (?,?,?,?)")
        .run(entry.id, entry.occurrenceId, entry.key, JSON.stringify(entry));
      this.enqueue("outbox", entry.id);
      return entry;
    });
  }
  getOccurrence(id: string): Occurrence | undefined {
    return this.read("SELECT body FROM occurrences WHERE id=?", occurrenceSchema, id);
  }
  getOutbox(id: string): OutboxEntry | undefined {
    return this.read("SELECT body FROM outbox WHERE id=?", outboxSchema, id);
  }
  /** Token fencing prevents an expired worker committing after another worker reclaimed the job. */
  leaseJob(kind: AssistantJob["kind"], now: string, leaseMs: number): AssistantJob | undefined {
    assistantInstantSchema.parse(now);
    if (
      !["extraction", "occurrence", "outbox"].includes(kind) ||
      !Number.isSafeInteger(leaseMs) ||
      leaseMs <= 0
    )
      throw new Error("Invalid job lease");
    const leaseUntil = new Date(Date.parse(now) + leaseMs).toISOString();
    return this.transaction(() => {
      const permission =
        kind === "extraction"
          ? ` AND NOT EXISTS (
        SELECT 1 FROM coverage c WHERE json_extract(c.body,'$.sourceKind')=json_extract(jobs.target_id,'$[0]')
        AND json_extract(c.body,'$.accountId')=json_extract(jobs.target_id,'$[1]')
        AND json_extract(c.body,'$.status') IN ('disabled','unauthorized','unavailable')
      )`
          : "";
      const row = this.db
        .prepare(
          `SELECT * FROM jobs WHERE kind=? AND done=0 AND julianday(available_at)<=julianday(?) AND (token IS NULL OR julianday(lease_until)<=julianday(?)) ${permission} ORDER BY rowid LIMIT 1`,
        )
        .get(kind, now, now);
      if (!row) return undefined;
      const token = randomUUID();
      this.db
        .prepare("UPDATE jobs SET token=?,lease_until=? WHERE id=?")
        .run(token, leaseUntil, String(row.id));
      return { id: String(row.id), kind, targetId: String(row.target_id), token, leaseUntil };
    });
  }
  completeJob<T>(id: string, token: string, now: string, write: () => T): T {
    assistantInstantSchema.parse(now);
    return this.transaction(() => {
      const row = this.db
        .prepare(
          "SELECT id FROM jobs WHERE id=? AND token=? AND done=0 AND julianday(lease_until)>julianday(?)",
        )
        .get(id, token, now);
      if (!row) throw new Error("Job lease expired or no longer owned");
      const result = write();
      if (result && typeof (result as { then?: unknown }).then === "function")
        throw new Error("Job completion must be synchronous");
      this.db.prepare("UPDATE jobs SET done=1,token=NULL,lease_until=NULL WHERE id=?").run(id);
      return result;
    });
  }
  // Scheduler operations stay in the same database/transaction as jobs and outbox.
  schedulerOccurrences(scheduleId: string): Occurrence[] {
    return this.list(
      "SELECT body FROM occurrences WHERE schedule_id=? ORDER BY rowid",
      occurrenceSchema,
      scheduleId,
    );
  }
  schedulerUpdate(input: Occurrence): void {
    const occurrence = occurrenceSchema.parse(input);
    const old = this.getOccurrence(occurrence.id);
    if (
      !old ||
      old.scheduleId !== occurrence.scheduleId ||
      old.key !== occurrence.key ||
      old.dueAt !== occurrence.dueAt
    )
      throw new Error("Occurrence identity is immutable");
    this.db
      .prepare("UPDATE occurrences SET body=? WHERE id=?")
      .run(JSON.stringify(occurrence), occurrence.id);
  }
  schedulerStop(occurrence: Occurrence, state: "cancelled" | "missed"): void {
    this.transaction(() => {
      this.schedulerUpdate({ ...occurrence, state });
      this.db
        .prepare(
          "UPDATE jobs SET done=1,token=NULL,lease_until=NULL WHERE (kind='occurrence' AND target_id=?) OR (kind='outbox' AND target_id IN (SELECT id FROM outbox WHERE occurrence_id=?))",
        )
        .run(occurrence.id, occurrence.id);
    });
  }
  /** One live generation per assistant, shared across processes; expired claims are recoverable. */
  schedulerClaim(
    assistantId: string,
    now: string,
    leaseMs: number,
    maxAttempts: number,
  ): AssistantJob | undefined {
    assistantInstantSchema.parse(now);
    if (
      !Number.isSafeInteger(leaseMs) ||
      leaseMs <= 0 ||
      !Number.isSafeInteger(maxAttempts) ||
      maxAttempts < 1
    )
      throw new Error("Invalid scheduler lease");
    return this.transaction(() => {
      const rows = this.db
        .prepare(
          `SELECT j.*,o.body FROM jobs j
        JOIN occurrences o ON o.id=j.target_id JOIN schedules s ON s.id=o.schedule_id
        WHERE j.kind='occurrence' AND j.done=0 AND s.assistant_id=? ORDER BY j.rowid`,
        )
        .all(assistantId);
      if (rows.some((r) => r.token && Date.parse(String(r.lease_until)) > Date.parse(now))) return;
      const row = rows.find(
        (r) =>
          Date.parse(String(r.available_at)) <= Date.parse(now) &&
          ["pending", "running"].includes(
            occurrenceSchema.parse(JSON.parse(String(r.body))).state ?? "pending",
          ),
      );
      if (!row) return;
      const occurrence = occurrenceSchema.parse(JSON.parse(String(row.body)));
      if ((occurrence.attempts ?? 0) >= maxAttempts && !this.getBrief(occurrence.id)) {
        this.schedulerUpdate({ ...occurrence, state: "failed" });
        this.db
          .prepare("UPDATE jobs SET done=1,token=NULL,lease_until=NULL WHERE id=?")
          .run(String(row.id));
        return;
      }
      const token = randomUUID();
      const leaseUntil = new Date(Date.parse(now) + leaseMs).toISOString();
      this.schedulerUpdate({
        ...occurrence,
        state: "running",
        attempts: Math.min(maxAttempts, (occurrence.attempts ?? 0) + 1),
      });
      this.db
        .prepare("UPDATE jobs SET token=?,lease_until=? WHERE id=?")
        .run(token, leaseUntil, String(row.id));
      return {
        id: String(row.id),
        kind: "occurrence",
        targetId: String(row.target_id),
        token,
        leaseUntil,
      };
    });
  }
  schedulerRetry(job: AssistantJob, now: string, retryAt: string, maxAttempts: number): void {
    assistantInstantSchema.parse(retryAt);
    this.transaction(() => {
      this.completeJob(job.id, job.token, now, () => {
        const occurrence = this.getOccurrence(job.targetId)!;
        this.schedulerUpdate({
          ...occurrence,
          state: (occurrence.attempts ?? 0) >= maxAttempts ? "failed" : "pending",
          error: "Generation failed",
        });
      });
      this.db
        .prepare("UPDATE jobs SET done=?,available_at=? WHERE id=?")
        .run(this.getOccurrence(job.targetId)!.state === "failed" ? 1 : 0, retryAt, job.id);
    });
  }
  schedulerJobStatus(occurrenceId: string) {
    const row = this.prepared(
      "SELECT available_at,lease_until,done FROM jobs WHERE kind='occurrence' AND target_id=?",
    ).get(occurrenceId);
    return row
      ? {
          retryAt: String(row.available_at),
          leaseUntil: row.lease_until === null ? null : String(row.lease_until),
          done: !!row.done,
        }
      : undefined;
  }

  schedulerDeliveries(assistantId: string): OutboxEntry[] {
    return this.list(
      `SELECT o.body FROM outbox o JOIN occurrences c ON c.id=o.occurrence_id
      JOIN schedules s ON s.id=c.schedule_id JOIN jobs j ON j.kind='outbox' AND j.target_id=o.id
      WHERE s.assistant_id=? AND j.done=0`,
      outboxSchema,
      assistantId,
    );
  }
  confirmAction(input: ActionConfirmation): ActionConfirmation {
    const action = actionConfirmationSchema.parse(input);
    if (action.dispatchId) throw new Error("Record dispatch only after confirmed execution");
    return this.transaction(() => {
      this.requireAssistant(action.assistantId);
      if (this.getItem(action.itemId)?.assistantId !== action.assistantId)
        throw new Error("Unknown item or wrong assistant");
      const old = this.getAction(action.key);
      if (old) {
        if (
          old.assistantId !== action.assistantId ||
          old.itemId !== action.itemId ||
          !isDeepStrictEqual(old.payload, action.payload)
        )
          throw new Error("Action key already confirms a different payload");
        return old;
      }
      this.db
        .prepare(
          "INSERT INTO confirmations(id,assistant_id,item_id,action_key,body) VALUES (?,?,?,?,?)",
        )
        .run(action.id, action.assistantId, action.itemId, action.key, JSON.stringify(action));
      return action;
    });
  }
  getAction(key: string): ActionConfirmation | undefined {
    return this.read(
      "SELECT body FROM confirmations WHERE action_key=?",
      actionConfirmationSchema,
      key,
    );
  }
  recordDispatch(key: string, dispatchId: string): void {
    assistantIdSchema.parse(dispatchId);
    this.transaction(() => {
      const action = this.getAction(key);
      if (!action) throw new Error("Action is not confirmed");
      if (action.dispatchId && action.dispatchId !== dispatchId)
        throw new Error("Action already dispatched");
      const item = this.getItem(action.itemId)!;
      if (item.dispatchId && item.dispatchId !== dispatchId)
        throw new Error("Item already dispatched");
      this.db
        .prepare("UPDATE confirmations SET body=? WHERE action_key=?")
        .run(JSON.stringify({ ...action, dispatchId }), key);
      this.putItem({ ...item, state: "dispatched", dispatchId });
    });
  }
}
