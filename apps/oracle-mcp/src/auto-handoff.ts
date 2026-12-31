// Context rotation is owned by the sidecar, so the agent need not spend a tool
// turn watching its own usage or block waiting for its own handoff note.
import { appendFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import {
  onSessionEvent,
  onSessionUsage,
  sessionActivity,
  type SessionUsageSample,
} from "./native-events.ts";
import { oracleDir, queueMessages } from "./oracle.ts";
import { defaultHandoffDeps, handOffSession, type HandoffDeps } from "./session-handoff.ts";

/** Every supported CLI runs this slash command typed into its input box. */
const COMPACT_PROVIDERS = ["claude", "codex", "opencode"];

/** Leave space for the current turn and the continuation note. Zero disables. */
export function autoHandoffFraction(env: NodeJS.ProcessEnv = process.env): number {
  const raw = env.JUANCODE_AUTO_HANDOFF_PERCENT?.trim();
  const percent = raw ? Number(raw) : 80;
  return Number.isFinite(percent) && percent >= 0 && percent < 100 ? percent / 100 : 0.8;
}

/** How a worker session over the line gets its context back. Assistant chats always
 *  compact. `handoff` is the rollback. */
export type RotationMode = "compact" | "handoff";
export function rotationMode(env: NodeJS.ProcessEnv = process.env): RotationMode {
  return env.JUANCODE_CONTEXT_ROTATION?.trim() === "handoff" ? "handoff" : "compact";
}

/** Only Claude's `/compact` takes instructions. The closing line survives in the summary,
 *  so the agent knows where to find what the summary dropped. One line, so it submits. */
export function compactCommand(provider: string, sessionId: string): string {
  if (provider !== "claude") return "/compact";
  return (
    "/compact Keep decisions with their reasons and the approaches already ruled out. " +
    'End the summary with this line: "If a reason or detail is missing here, look it up before ' +
    "reversing a decision or retrying an approach: oracle_session_search (hits from this " +
    `session, ${sessionId}, first; other sessions' hits help too), then oracle_session_excerpt ` +
    'on the one that matters."'
  );
}

/** One line of `~/.juancode/data/context-rotations.jsonl`, read by
 *  scripts/context-rotation.mjs. overtaken: the CLI compacted itself before our turn came. */
export interface RotationRecord {
  mode: RotationMode;
  event: "sent" | "done" | "failed" | "overtaken";
  sessionId: string;
  provider: string;
  before: number;
  after?: number;
  successorId?: string;
}

export interface AutoHandoffDeps {
  mode: RotationMode;
  log: (record: RotationRecord) => void;
  activity: HandoffDeps["activity"];
  source: HandoffDeps["source"];
  handoff: (id: string) => Promise<{ successorId: string }>;
  report: (message: string) => void;
  /** Assistant chats run in the Oracle control dir; they compact whatever the mode. */
  assistantDir: () => string;
  subscribe: HandoffDeps["subscribe"];
  queue: HandoffDeps["queue"];
}

/** Where a session's in-place compaction stands (juancode-ioxf). `percent` is
 * the context % that triggered it, for "Context compacted · was N%". The app reads
 * these from `GET /api/compaction` for the chat pane and the sidebar chat rows.
 * queued: over the line mid-turn, `/compact` waits for the turn to end.
 * running: `/compact` was typed; the compacting turn has not idled yet.
 * done: that turn idled; the next turn's % says whether it took.
 * failed: the next turn was still over the line, or `/compact` could not be queued. */
export type CompactionState = "queued" | "running" | "done" | "failed";
export interface Compaction {
  state: CompactionState;
  percent: number;
  at: number;
}

/** One attempt per source per sidecar lifetime, even on refusal: an unsuccessful
 * request can still be queued, so retrying could inject duplicate instructions.
 * Idle and waiting-input sessions are never started just because they are large.
 * A compacted session keeps its id, so it re-arms once it is back under,
 * and one whose compact did not take gets one more try after the next turn.
 */
export class AutoHandoff {
  private attempted = new Set<string>();
  private compactions = new Map<string, Compaction>();
  private retried = new Set<string>();
  private stopWatch = new Map<string, () => void>();
  /** The compact under way per session, for its log lines. */
  private open = new Map<string, Pick<RotationRecord, "sessionId" | "provider" | "before">>();

  constructor(
    private readonly fraction: number,
    private readonly deps: AutoHandoffDeps,
  ) {}

  async sample(sample: SessionUsageSample): Promise<void> {
    const { sessionId, contextTokens, contextWindow } = sample;
    if (
      this.fraction <= 0 ||
      contextTokens === undefined ||
      contextWindow === undefined ||
      !Number.isFinite(contextTokens) ||
      !Number.isFinite(contextWindow) ||
      contextWindow <= 0
    )
      return;
    const percent = Math.round((contextTokens / contextWindow) * 100);
    const compaction = this.compactions.get(sessionId);
    if (contextTokens / contextWindow < this.fraction) {
      if (compaction) {
        this.logCompact(
          sessionId,
          compaction.state === "queued" ? "overtaken" : "done",
          contextTokens,
        );
        this.open.delete(sessionId);
        this.clearCompaction(sessionId);
        this.attempted.delete(sessionId);
      }
      return;
    }
    if (compaction?.state === "queued") this.setCompaction(sessionId, "queued", percent);
    // A real turn after the compact and still over the line: it did not take.
    if (compaction?.state === "done") {
      this.setCompaction(sessionId, "failed", percent);
      this.logCompact(sessionId, "failed", contextTokens);
      if (!this.retried.has(sessionId)) {
        this.retried.add(sessionId);
        this.attempted.delete(sessionId);
      }
      return;
    }
    if (this.deps.activity(sessionId) !== "busy" || this.attempted.has(sessionId)) return;

    // Reserve before any await: telemetry can arrive again during the source read.
    this.attempted.add(sessionId);
    try {
      const source = await this.deps.source(sessionId);
      if (!source || source.status !== "running" || (source.kind && source.kind !== "agent"))
        return;
      const { provider } = source;
      const assistant = resolve(source.cwd) === resolve(this.deps.assistantDir());
      // shortcut: Codex workers keep handing off until recall indexes their history (juancode-57iy).
      if (
        assistant
          ? COMPACT_PROVIDERS.includes(provider)
          : this.deps.mode === "compact" && provider === "claude"
      ) {
        this.open.set(sessionId, { sessionId, provider, before: contextTokens });
        this.setCompaction(sessionId, "queued", percent);
        if (!(await this.whenIdle(sessionId))) return;
        await this.deps.queue(sessionId, compactCommand(provider, sessionId));
        this.logCompact(sessionId, "sent");
        this.setCompaction(
          sessionId,
          "running",
          this.compactions.get(sessionId)?.percent ?? percent,
        );
        this.watchCompact(sessionId);
        this.deps.report(`Automatic context compaction queued for ${sessionId}`);
        return;
      }
      if (!["claude", "codex"].includes(provider)) return;
      this.deps.report(`Automatic context handoff requested for ${sessionId}`);
      const record = { mode: "handoff", sessionId, provider, before: contextTokens } as const;
      const { successorId } = await this.deps.handoff(sessionId).catch((error: unknown) => {
        this.deps.log({ ...record, event: "failed" });
        throw error;
      });
      this.deps.log({ ...record, event: "done", successorId });
      this.deps.report(`Automatic context handoff finished for ${sessionId}`);
    } catch (error) {
      const c = this.compactions.get(sessionId);
      if (c) {
        this.setCompaction(sessionId, "failed", c.percent);
        this.logCompact(sessionId, "failed");
      }
      this.deps.report(
        `Automatic context ${c ? "compaction" : "handoff"} stopped for ${sessionId}: ${String(error)}`,
      );
    }
  }

  compactionStates(): Record<string, Compaction> {
    return Object.fromEntries(this.compactions);
  }

  private logCompact(sessionId: string, event: RotationRecord["event"], after?: number): void {
    const open = this.open.get(sessionId);
    if (open) this.deps.log({ mode: "compact", event, ...open, ...(after ? { after } : {}) });
  }

  private setCompaction(sessionId: string, state: CompactionState, percent: number): void {
    this.compactions.set(sessionId, { state, percent, at: Date.now() });
  }

  private clearCompaction(sessionId: string): void {
    this.stopWatch.get(sessionId)?.();
    this.compactions.delete(sessionId);
    this.retried.delete(sessionId);
  }

  /** Running until the compacting turn has been busy and gone idle again.
   * shortcut: a session that exits mid-compact stays "running"; the app only shows it while live. */
  private watchCompact(sessionId: string): void {
    let busy = this.deps.activity(sessionId) === "busy";
    const off = this.deps.subscribe((ev) => {
      if (ev.sessionId !== sessionId) return;
      if (ev.state === "busy") busy = true;
      else if (ev.state === "idle" && busy) {
        this.stopWatch.get(sessionId)?.();
        const c = this.compactions.get(sessionId);
        if (c?.state === "running") this.setCompaction(sessionId, "done", c.percent);
      }
    });
    this.stopWatch.set(sessionId, () => {
      off();
      this.stopWatch.delete(sessionId);
    });
  }

  /** The turn has to end first, and not on a question: typed into a prompt or menu,
   * the command would answer it. The queue alone only waits out a busy turn.
   * False when the CLI compacted itself first, which leaves nothing to do.
   * shortcut: a session that exits before it idles keeps this listener; harmless. */
  private whenIdle(sessionId: string): Promise<boolean> {
    return new Promise((done) => {
      const finish = (idle: boolean) => {
        off();
        this.stopWatch.delete(sessionId);
        done(idle);
      };
      const off = this.deps.subscribe((ev) => {
        if (ev.sessionId === sessionId && ev.state === "idle") finish(true);
      });
      this.stopWatch.set(sessionId, () => finish(false));
      if (this.deps.activity(sessionId) === "idle") finish(true);
    });
  }
}

let running: AutoHandoff | undefined;
let runningPercent: number | null = null;

/** The context % this sidecar rotates sessions at, or null when auto-handoff is off
 *  (juancode-hd99.9: the chain graph marks it on context meters only when it applies). */
export function autoHandoffPercent(): number | null {
  return runningPercent;
}

/** Every session's compaction, by session id; empty when auto-compaction is off. */
export function compactionStates(): Record<string, Compaction> {
  return running?.compactionStates() ?? {};
}

export function startAutoHandoff(): void {
  const fraction = autoHandoffFraction();
  if (fraction === 0) return;
  const logFile = join(homedir(), ".juancode", "data", "context-rotations.jsonl");
  const controller = new AutoHandoff(fraction, {
    mode: rotationMode(),
    log: (record) => {
      const line = JSON.stringify({ at: new Date().toISOString(), ...record }) + "\n";
      appendFile(logFile, line).catch((e: unknown) => console.warn("context rotation log:", e));
    },
    activity: sessionActivity,
    source: defaultHandoffDeps().source,
    handoff: (id) => handOffSession(id),
    report: (message) => console.log(message),
    assistantDir: oracleDir,
    subscribe: onSessionEvent,
    queue: async (id, text) => void (await queueMessages(id, [text])),
  });
  running = controller;
  runningPercent = Math.round(fraction * 100);
  onSessionUsage((sample) => {
    void controller.sample(sample);
  });
}
