// Context rotation is owned by the sidecar, so the agent need not spend a tool
// turn watching its own usage or block waiting for its own handoff note.
import { resolve } from "node:path";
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

export interface AutoHandoffDeps {
  activity: HandoffDeps["activity"];
  source: HandoffDeps["source"];
  handoff: (id: string) => Promise<unknown>;
  report: (message: string) => void;
  /** Assistant chats run in the Oracle control dir; they compact in place instead. */
  assistantDir: () => string;
  subscribe: HandoffDeps["subscribe"];
  queue: HandoffDeps["queue"];
}

/** Where an Assistant chat's in-place compaction stands (juancode-ioxf). `percent` is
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
 * Assistant chats keep their id, so a compacted one re-arms once it is back under,
 * and one whose compact did not take gets one more try after the next turn.
 */
export class AutoHandoff {
  private attempted = new Set<string>();
  private compactions = new Map<string, Compaction>();
  private retried = new Set<string>();
  private stopWatch = new Map<string, () => void>();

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
        this.clearCompaction(sessionId);
        this.attempted.delete(sessionId);
      }
      return;
    }
    if (compaction?.state === "queued") this.setCompaction(sessionId, "queued", percent);
    // A real turn after the compact and still over the line: it did not take.
    if (compaction?.state === "done") {
      this.setCompaction(sessionId, "failed", percent);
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
      if (
        resolve(source.cwd) === resolve(this.deps.assistantDir()) &&
        COMPACT_PROVIDERS.includes(source.provider)
      ) {
        this.setCompaction(sessionId, "queued", percent);
        await this.whenIdle(sessionId);
        await this.deps.queue(sessionId, "/compact");
        this.setCompaction(
          sessionId,
          "running",
          this.compactions.get(sessionId)?.percent ?? percent,
        );
        this.watchCompact(sessionId);
        this.deps.report(`Automatic context compaction queued for ${sessionId}`);
        return;
      }
      if (!["claude", "codex"].includes(source.provider)) return;
      this.deps.report(`Automatic context handoff requested for ${sessionId}`);
      await this.deps.handoff(sessionId);
      this.deps.report(`Automatic context handoff finished for ${sessionId}`);
    } catch (error) {
      const c = this.compactions.get(sessionId);
      if (c) this.setCompaction(sessionId, "failed", c.percent);
      this.deps.report(`Automatic context handoff stopped for ${sessionId}: ${String(error)}`);
    }
  }

  compactionStates(): Record<string, Compaction> {
    return Object.fromEntries(this.compactions);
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
   * shortcut: a session that exits before it idles keeps this listener; harmless. */
  private whenIdle(sessionId: string): Promise<void> {
    return new Promise((done) => {
      const off = this.deps.subscribe((ev) => {
        if (ev.sessionId !== sessionId || ev.state !== "idle") return;
        off();
        done();
      });
      if (this.deps.activity(sessionId) === "idle") {
        off();
        done();
      }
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

/** Every Assistant chat's compaction, by session id; empty when auto-compaction is off. */
export function compactionStates(): Record<string, Compaction> {
  return running?.compactionStates() ?? {};
}

export function startAutoHandoff(): void {
  const fraction = autoHandoffFraction();
  if (fraction === 0) return;
  const controller = new AutoHandoff(fraction, {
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
