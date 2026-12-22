import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
  choiceAvailable,
  inferTaskType,
  selectDispatchModel,
  type ModelChoice,
  type ModelRequest,
  type TaskType,
} from "./dispatch-model.ts";

const select = (
  request: Partial<ModelRequest>,
  env: NodeJS.ProcessEnv = {},
  available: (c: ModelChoice) => boolean = () => true,
) => selectDispatchModel({ prompt: "Work on ticket juancode-123", ...request }, env, available);

/** The owner's confirmed table (oracle-9vi). */
const TABLE: [TaskType, string, string][] = [
  ["planning", "claude/claude-opus-5-6", "codex/gpt-6.3-astra"],
  ["risky-code", "claude/claude-opus-5-6", "codex/gpt-6.3-astra"],
  ["long-run", "claude/claude-opus-5-6", "codex/gpt-6.3-astra"],
  ["review", "claude/claude-opus-5-6", "codex/gpt-6.3-astra"],
  ["research", "claude/claude-opus-5-6", "cursor/gemini-4-carbon-high"],
  ["data", "claude/claude-opus-5-6", "cursor/gemini-4-neon-high"],
  ["feature", "claude/claude-sonnet-5-6", "claude/claude-opus-5-6"],
  ["small-fix", "claude/claude-sonnet-5-6", "codex/gpt-6.2-sol"],
  ["frontend", "codex/gpt-6.3-astra", "claude/claude-opus-5-6"],
  ["writing", "codex/gpt-6.3-astra", "cursor/gemini-4-carbon-high"],
  ["lookup", "codex/gpt-6-luna", "claude/claude-haiku-5-5"],
];
const id = (c: ModelChoice) => `${c.provider}/${c.model}`;

describe("dispatch model routing", () => {
  it.each(TABLE)("routes %s to %s, else %s", (taskType, primary, fallback) => {
    const first = select({ taskType });
    expect(id(first)).toBe(primary);
    expect(first).toMatchObject({ taskType, reason: `Caller-set ${taskType} task` });

    const second = select({ taskType }, {}, (c) => id(c) !== primary);
    expect(id(second)).toBe(fallback);
    expect(second.reason).toContain(`fallback, ${primary} is unavailable`);
  });

  it("keeps the primary when neither choice is available, so the spawn reports the error", () => {
    const routed = select({ taskType: "frontend" }, {}, () => false);
    expect(id(routed)).toBe("codex/gpt-6.3-astra");
    expect(routed.reason).toContain("neither");
  });

  it("lets an explicit model win, on Claude unless a provider is named", () => {
    expect(select({ model: " custom-model ", taskType: "lookup" }, {}, () => false)).toMatchObject({
      provider: "claude",
      model: "custom-model",
    });
    expect(select({ provider: "cursor", model: "chosen" })).toMatchObject({
      provider: "cursor",
      model: "chosen",
    });
    expect(select({ provider: "codex", model: "default" }).model).toBeNull();
    expect(id(select({ model: "auto", taskType: "lookup" }))).toBe("codex/gpt-6-luna");
  });

  it.each([
    ["claude", "lookup", "claude-haiku-5-5"],
    ["claude", "feature", "claude-sonnet-5-6"],
    ["claude", "writing", "claude-opus-5-6"],
    ["codex", "small-fix", "gpt-6.2-sol"],
    ["codex", "feature", "gpt-6.3-astra"],
    ["cursor", "data", "gemini-4-neon-high"],
    ["cursor", "feature", null],
    ["opencode", "feature", null],
    ["kimi", "planning", null],
    ["antigravity", "lookup", null],
  ] as const)("a pinned %s gets its best model for %s", (provider, taskType, model) => {
    // Never swapped for another provider, even when it looks unavailable.
    expect(select({ provider, taskType }, {}, () => false)).toMatchObject({ provider, model });
  });

  it("takes the type from the caller, then the role, then the prompt", () => {
    expect(select({ role: "planner" }).taskType).toBe("planning");
    expect(select({ role: "orchestrator" }).taskType).toBe("long-run");
    expect(select({ role: "tester" }).taskType).toBe("small-fix");
    expect(select({ role: "implementer" }).taskType).toBe("feature");
    expect(select({ role: "planner", taskType: "lookup" }).taskType).toBe("lookup");
  });

  it.each([
    ["Fix the spelling in README.md", "small-fix"],
    ["Implement a new settings panel", "feature"],
    ["Work on ticket juancode-123", "feature"],
    ["Fix a typo and investigate broken authentication", "risky-code"],
    ["Rename the distributed lock manager", "risky-code"],
    ["Review the diff on this branch", "review"],
    ["Do web research on PTY libraries", "research"],
    ["Analyze the usage from last week", "data"],
    ["Build the CSS for the login page", "frontend"],
    ["Write the changelog for 2.0", "writing"],
    ["Where is the port configured?", "lookup"],
  ])("infers %s as %s", (prompt, taskType) => {
    expect(inferTaskType(prompt)).toBe(taskType);
  });

  it("allows one cell to be configured, including back to the CLI default", () => {
    const key = "JUANCODE_DISPATCH_CLAUDE_SMALL_FIX_MODEL";
    expect(select({ taskType: "small-fix" }, { [key]: "mine" }).model).toBe("mine");
    expect(select({ taskType: "small-fix" }, { [key]: "default" }).model).toBeNull();
    expect(select({ taskType: "feature" }, { [key]: "mine" }).model).toBe("claude-sonnet-5-6");
  });
});

describe("choiceAvailable", () => {
  it("needs the CLI, and for codex the model in its cached list", () => {
    const dir = mkdtempSync(join(tmpdir(), "dispatch-model-"));
    try {
      const astra: ModelChoice = { provider: "codex", model: "gpt-6.3-astra" };
      // kimi: not in the machine-wide dirs that are searched besides PATH.
      expect(choiceAvailable({ provider: "kimi", model: null }, { PATH: dir }, dir)).toBe(false);
      writeFileSync(join(dir, "kimi"), "", { mode: 0o755 });
      expect(choiceAvailable({ provider: "kimi", model: null }, { PATH: dir }, dir)).toBe(true);

      const env = { JUANCODE_CODEX_BIN: "/x/codex", CODEX_HOME: dir };
      expect(choiceAvailable(astra, env, dir)).toBe(true); // no list to consult
      writeFileSync(join(dir, "models_cache.json"), '{"models":[{"slug":"gpt-6-luna"}]}');
      expect(choiceAvailable(astra, env, dir)).toBe(false);
      expect(choiceAvailable({ provider: "codex", model: "gpt-6-luna" }, env, dir)).toBe(true);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
