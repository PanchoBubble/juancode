import { createHash, randomUUID } from "node:crypto";
import {
  closeSync,
  existsSync,
  fsyncSync,
  mkdirSync,
  openSync,
  readFileSync,
  readdirSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";

export class SubmissionUncertain extends Error {
  constructor(readonly operation: string) {
    super(
      `Submission uncertain for ${operation}; inspect the recorded operation before taking further action. It will not be replayed.`,
    );
  }
}

/** Write-ahead side-effect receipts. Missing receipts are the ONLY automatically
 * retryable state. A crash or lost acknowledgement after reservation is held for
 * inspection, even when the downstream operation might have succeeded. Never
 * expire these records: a delayed retry must not create more work. */
export class RoutingJournal {
  constructor(readonly directory: string) {}

  /** Confirmed workspace dispatches retain original project identity even when
   * the session's cwd is an existing or newly managed worktree. */
  sessionProjects(): ReadonlyMap<string, string> {
    const projects = new Map<string, string>();
    if (!existsSync(this.directory)) return projects;
    for (const file of readdirSync(this.directory).filter((f) => f.endsWith(".json"))) {
      const row = JSON.parse(readFileSync(join(this.directory, file), "utf8"));
      if (row.state !== "done") continue;
      const input = JSON.parse(row.input);
      const request = input.input ?? input;
      if (typeof request.requestId !== "string" || typeof request.project !== "string") continue;
      const dispatchId = row.value?.dispatchId ?? row.value?.dispatch?.dispatchId;
      const keys = [
        typeof row.value?.sessionId === "string" ? row.value.sessionId : undefined,
        typeof dispatchId === "string" ? `dispatch:${dispatchId}` : undefined,
      ];
      for (const key of keys) {
        if (!key) continue;
        const previous = projects.get(key);
        if (previous && previous !== request.project)
          throw new Error("Session has conflicting original project receipts");
        projects.set(key, request.project);
      }
    }
    return projects;
  }

  private path(key: string): string {
    return join(this.directory, createHash("sha256").update(key).digest("hex") + ".json");
  }

  read(
    key: string,
  ): { input: string; state: "submitting" | "planned" | "done"; value?: unknown } | null {
    const path = this.path(key);
    if (!existsSync(path)) return null;
    // Malformed/unreadable state fails closed, never looks like an empty store.
    const row = JSON.parse(readFileSync(path, "utf8"));
    if (
      typeof row.input !== "string" ||
      !["submitting", "planned", "done"].includes(row.state) ||
      (row.state === "done" && !("value" in row))
    ) {
      throw new Error(`Invalid routing receipt: ${key}`);
    }
    return row;
  }

  async run<T>(key: string, input: unknown, effect: () => Promise<T>): Promise<T> {
    return this.execute(key, input, effect, false);
  }

  /** Read-only preflight can fail/retry freely. Once resolved, freeze the plan
   * before any side effect so a restart cannot turn a dispatch into a resume. */
  async plan<T>(key: string, input: unknown, inspect: () => Promise<T>): Promise<T> {
    if (this.read(key)) return this.run(key, input, inspect);
    const value = await inspect();
    return this.run(key, input, async () => value);
  }

  /** Re-enter a sequence whose individual side effects each use run(). */
  async flow<T>(key: string, input: unknown, steps: () => Promise<T>): Promise<T> {
    return this.execute(key, input, steps, true);
  }

  private async execute<T>(
    key: string,
    input: unknown,
    effect: () => Promise<T>,
    flow: boolean,
  ): Promise<T> {
    const binding = JSON.stringify(input);
    const previous = this.read(key);
    if (previous) {
      if (previous.input !== binding)
        throw new Error(`Retry key reused with different input: ${key}`);
      if (previous.state === "done") return previous.value as T;
      if (!flow || previous.state !== "planned") throw new SubmissionUncertain(key);
    }
    mkdirSync(this.directory, { recursive: true });
    const path = this.path(key);
    // O_EXCL also prevents two sidecars from both reserving the same operation.
    if (!previous) {
      const fd = openSync(path, "wx", 0o600);
      try {
        writeFileSync(
          fd,
          JSON.stringify({ input: binding, state: flow ? "planned" : "submitting" }),
        );
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      this.syncDirectory();
    }
    const value = await effect();
    const temp = path + "." + randomUUID();
    const out = openSync(temp, "wx", 0o600);
    try {
      writeFileSync(out, JSON.stringify({ input: binding, state: "done", value }));
      fsyncSync(out);
    } finally {
      closeSync(out);
    }
    renameSync(temp, path);
    this.syncDirectory();
    return value;
  }

  private syncDirectory(): void {
    const fd = openSync(this.directory, "r");
    try {
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
  }
}
