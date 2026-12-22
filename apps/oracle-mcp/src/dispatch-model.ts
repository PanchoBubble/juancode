// Local routing: no classifier API call and no changes to the CLI's environment.
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { delimiter, join } from "node:path";
import { isExecutable } from "./chat-fallback.ts";
import type { Role } from "./roles.ts";

/** Every provider a dispatch can pin: the one list the schemas, validation and
 * pickers share. */
export const DISPATCH_PROVIDERS = [
  "claude",
  "codex",
  "opencode",
  "kimi",
  "antigravity",
  "cursor",
] as const;
export type DispatchProvider = (typeof DISPATCH_PROVIDERS)[number];

export function isDispatchProvider(v: unknown): v is DispatchProvider {
  return (DISPATCH_PROVIDERS as readonly unknown[]).includes(v);
}

export const TASK_TYPES = [
  "planning",
  "risky-code",
  "long-run",
  "review",
  "research",
  "data",
  "feature",
  "small-fix",
  "frontend",
  "writing",
  "lookup",
] as const;
export type TaskType = (typeof TASK_TYPES)[number];

export function isTaskType(v: unknown): v is TaskType {
  return (TASK_TYPES as readonly unknown[]).includes(v);
}

/** Tool-schema help for `taskType`, shared by every tool that takes one. */
export const TASK_TYPE_HELP =
  "What kind of work this is; it picks the model. planning (plans, architecture), risky-code (large or risky changes), long-run (long unattended runs), review (code review, bug finding), research (web research), data (data analysis), feature (normal features), small-fix (small clear fixes, tests), frontend (UI, design), writing (docs, copy), lookup (quick read-only questions). Always pass it, above all for a ticket-only prompt; omitted, it is guessed from the role and prompt.";

export interface ModelChoice {
  provider: DispatchProvider;
  model: string | null;
}

export interface ModelSelection extends ModelChoice {
  taskType: TaskType;
  reason: string;
}

export interface ModelRequest {
  prompt: string;
  provider?: DispatchProvider;
  /** "default" leaves the model to the CLI; omitted/"auto" routes by task. */
  model?: string;
  taskType?: TaskType;
  role?: Role | null;
}

const OPUS: ModelChoice = { provider: "claude", model: "claude-opus-5-6" };
const SONNET: ModelChoice = { provider: "claude", model: "claude-sonnet-5-6" };
const HAIKU: ModelChoice = { provider: "claude", model: "claude-haiku-5-5" };
const ASTRA: ModelChoice = { provider: "codex", model: "gpt-6.3-astra" };
const SOL: ModelChoice = { provider: "codex", model: "gpt-6.2-sol" };
const LUNA: ModelChoice = { provider: "codex", model: "gpt-6-luna" };
const CARBON: ModelChoice = { provider: "cursor", model: "gemini-4-carbon-high" };
const NEON: ModelChoice = { provider: "cursor", model: "gemini-4-neon-high" };

/** [model, fallback] per task type, confirmed by the owner on 2026-12-22 (oracle-9vi). */
const ROUTES: Record<TaskType, readonly [ModelChoice, ModelChoice]> = {
  planning: [OPUS, ASTRA],
  "risky-code": [OPUS, ASTRA],
  "long-run": [OPUS, ASTRA],
  review: [OPUS, ASTRA],
  research: [OPUS, CARBON],
  data: [OPUS, NEON],
  feature: [SONNET, OPUS],
  "small-fix": [SONNET, SOL],
  frontend: [ASTRA, OPUS],
  writing: [ASTRA, CARBON],
  lookup: [LUNA, HAIKU],
};

/** For a pinned provider the type's row does not list. The other CLIs have none:
 * their model names are not ours to guess, so they run their own default. */
const STRONGEST: Partial<Record<DispatchProvider, ModelChoice>> = { claude: OPUS, codex: ASTRA };

/** Roles whose work is one type whatever the prompt says. An implementer's is not. */
const ROLE_TYPES: Partial<Record<Role, TaskType>> = {
  orchestrator: "long-run",
  planner: "planning",
  tester: "small-fix",
};

/** Guess the type from the prompt. Risky signals win over everything, and a prompt that
 * matches nothing (a bare ticket id) is a normal feature. The softer types only read the
 * opening, so a word deep in a long brief does not reroute it. */
export function inferTaskType(prompt: string): TaskType {
  if (
    /\b(security|authentication|cryptograph\w*|race condition|deadlock|data loss|distributed|migration)\b/i.test(
      prompt,
    )
  ) {
    return "risky-code";
  }
  const opening = prompt.trimStart().slice(0, 300);
  if (/\b(architect(?:ure)?|redesign)\b/i.test(opening)) return "planning";
  if (/\b(overnight|unattended)\b/i.test(opening)) return "long-run";
  if (/\b(code review|bug hunt|find bugs)\b|^(review|audit)\b/i.test(opening)) return "review";
  if (/\bweb research\b|\bsearch the web\b|^research\b/i.test(opening)) return "research";
  if (/\bdata analysis\b|\banaly[sz]e (the |this |our )?(data|metrics|csv|usage)\b/i.test(opening))
    return "data";
  if (/\b(front-?end|css|swiftui|mockups?|wireframes?)\b/i.test(opening)) return "frontend";
  if (
    prompt.length <= 600 &&
    !/\b(implement|debug|investigate|refactor|feature|logic|behaviou?r|fix the bug)\b/i.test(prompt)
  ) {
    if (/\b(typos?|spelling|grammar|formatting|broken link|rename)\b/i.test(prompt))
      return "small-fix";
    if (/\b(changelog|release notes|blog post)\b|^(write|draft) (?!.*\btests?\b)/i.test(opening))
      return "writing";
    if (/^(summari[sz]e|look up|where|which|what|list)\b/i.test(opening)) return "lookup";
  }
  return "feature";
}

const BIN_NAMES: Partial<Record<DispatchProvider, string>> = {
  antigravity: "agy",
  cursor: "cursor-agent",
};

/** Whether a choice can run here: its CLI is installed and, for codex, the model is in
 * the list the CLI caches for this account.
 * shortcut: Claude and Cursor publish no local model list, so only their CLI is checked;
 * extend this if a missing model there ever needs the fallback. */
export function choiceAvailable(
  { provider, model }: ModelChoice,
  env: NodeJS.ProcessEnv = process.env,
  home = homedir(),
): boolean {
  if (!env[`JUANCODE_${provider.toUpperCase()}_BIN`]?.trim()) {
    // A sidecar started from the GUI can lack these on PATH; the daemon looks here too.
    const dirs = [
      ...(env.PATH ?? "").split(delimiter),
      "/opt/homebrew/bin",
      "/usr/local/bin",
      join(home, ".local/bin"),
      join(home, ".bun/bin"),
      join(home, ".volta/bin"),
      join(home, ".npm-global/bin"),
    ].filter(Boolean);
    if (!dirs.some((dir) => isExecutable(join(dir, BIN_NAMES[provider] ?? provider)))) return false;
  }
  if (provider !== "codex" || !model) return true;
  try {
    const file = join(env.CODEX_HOME || join(home, ".codex"), "models_cache.json");
    const { models } = JSON.parse(readFileSync(file, "utf8")) as { models: { slug: string }[] };
    return models.length === 0 || models.some((m) => m.slug === model);
  } catch {
    return true; // no readable list says nothing about the model
  }
}

const label = (c: ModelChoice) => `${c.provider}/${c.model ?? "CLI default"}`;

export function selectDispatchModel(
  request: ModelRequest,
  env: NodeJS.ProcessEnv = process.env,
  available: (choice: ModelChoice) => boolean = (choice) => choiceAvailable(choice, env),
): ModelSelection {
  const roleType = request.role ? ROLE_TYPES[request.role] : undefined;
  const taskType = request.taskType ?? roleType ?? inferTaskType(request.prompt);
  const explicit = request.model?.trim();
  if (explicit && explicit !== "auto") {
    return {
      // A model without a provider retains the historical Claude provider. Model IDs
      // are opaque: never guess a provider by parsing an override.
      provider: request.provider ?? "claude",
      model: explicit === "default" ? null : explicit,
      taskType,
      reason: explicit === "default" ? "CLI default requested" : "Explicit model override",
    };
  }
  const why = `${request.taskType ? "Caller-set" : roleType ? "Role-based" : "Inferred"} ${taskType} task`;
  const configure = (choice: ModelChoice): ModelChoice => {
    const key = `JUANCODE_DISPATCH_${choice.provider}_${taskType}_MODEL`;
    const configured = env[key.toUpperCase().replaceAll("-", "_")]?.trim();
    if (!configured) return choice;
    return { ...choice, model: configured === "default" ? null : configured };
  };
  const row = ROUTES[taskType];
  if (request.provider) {
    const provider = request.provider;
    const choice = configure(
      row.find((c) => c.provider === provider) ?? STRONGEST[provider] ?? { provider, model: null },
    );
    return {
      ...choice,
      taskType,
      reason: `${why}; ${provider} chosen by the caller${choice.model ? "" : ", model left to the CLI default"}`,
    };
  }
  const [primary, fallback] = [configure(row[0]), configure(row[1])];
  if (available(primary)) return { ...primary, taskType, reason: why };
  if (available(fallback))
    return { ...fallback, taskType, reason: `${why}; fallback, ${label(primary)} is unavailable` };
  // Let the spawn report the real error rather than inventing a third choice.
  return {
    ...primary,
    taskType,
    reason: `${why}; neither it nor the fallback ${label(fallback)} looks available`,
  };
}
