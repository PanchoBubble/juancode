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

/** One attempt per source per sidecar lifetime, even on refusal: an unsuccessful
 * request can still be queued, so retrying could inject duplicate instructions.
 * Idle and waiting-input sessions are never started just because they are large.
 * Assistant chats keep their id, so a compacted one re-arms once it is back under.
 */
export class AutoHandoff {
  private attempted = new Set<string>();
  private compacted = new Set<string>();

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
    if (contextTokens / contextWindow < this.fraction) {
      if (this.compacted.delete(sessionId)) this.attempted.delete(sessionId);
      return;
    }
    if (
      this.deps.activity(sessionId) !== "busy" ||
      this.attempted.has(sessionId)
    )
      return;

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
        this.compacted.add(sessionId);
        await this.whenIdle(sessionId);
        await this.deps.queue(sessionId, "/compact");
        this.deps.report(`Automatic context compaction queued for ${sessionId}`);
        return;
      }
      if (!["claude", "codex"].includes(source.provider)) return;
      this.deps.report(`Automatic context handoff requested for ${sessionId}`);
      await this.deps.handoff(sessionId);
      this.deps.report(`Automatic context handoff finished for ${sessionId}`);
    } catch (error) {
      this.deps.report(`Automatic context handoff stopped for ${sessionId}: ${String(error)}`);
    }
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
    queue: (id, text) => queueMessages(id, [text]),
  });
  onSessionUsage((sample) => {
    void controller.sample(sample);
  });
}
