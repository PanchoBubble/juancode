// Per-turn memory recall (UserPromptSubmit) and the readable MEMORY.md export.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { AssistantService } from "./assistant-service.ts";
import { memoryFind, memoryList } from "./assistant-memory-tools.ts";
import { oracleDir } from "./oracle.ts";

const CAP = 1500;
// memoryFind matches substrings, so short and filler words would match everything.
const STOP = new Set(
  "the and for are but not you all any can had her was one our out has have this that with what when where which who why how will would could should about from into just like then than them they there their these those your yours some more most also been being does did doing done its please tell me my mine get got let make want need know think".split(
    " ",
  ),
);

type View = ReturnType<typeof memoryList>[number];
const line = (m: View) => `${m.subject}: ${m.value}`.replace(/\s+/g, " ").slice(0, 240);

/** Top memories for a prompt as hook output; `{}` when nothing is relevant. */
export function recallForPrompt(service: AssistantService, prompt: unknown) {
  const words = (typeof prompt === "string" ? prompt : "").toLowerCase().match(/[\p{L}\p{N}]+/gu);
  const query = [...new Set(words ?? [])].filter((w) => w.length >= 3 && !STOP.has(w)).join(" ");
  if (!query) return {};
  let text = "Memories about the owner that may bear on this message (from juancode memory):";
  for (const m of memoryFind(service, { query, limit: 5 })) {
    const next = `\n- [${m.area ?? "general"}, ${m.status}] ${line(m)} (id ${m.id})`;
    if (text.length + next.length > CAP) break;
    text += next;
  }
  if (!text.includes("\n")) return {};
  return { hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: text } };
}

/** MEMORY.md body: live memories grouped by area, one line each with status. */
export function renderMemoryMd(service: AssistantService): string {
  const groups = new Map<string, View[]>();
  for (const m of memoryList(service)) {
    const area = m.area ?? "general";
    groups.set(area, [...(groups.get(area) ?? []), m]);
  }
  let out =
    "# Assistant memory\n\nExported by juancode whenever memory changes. Edits here are not read back; use the memory tools.\n";
  for (const [area, ms] of [...groups].sort(([a], [b]) => a.localeCompare(b))) {
    out += `\n## ${area}\n\n`;
    for (const m of ms) out += `- ${line(m)} (${m.status})\n`;
  }
  return out;
}

/** Write MEMORY.md only when its content changed. Never throws: an export must not break a write. */
export function exportMemoryMd(service: AssistantService, file = join(oracleDir(), "MEMORY.md")) {
  try {
    const body = renderMemoryMd(service);
    let old: string | undefined;
    try {
      old = readFileSync(file, "utf8");
    } catch {
      // first export: no file yet
    }
    if (old === body) return;
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, body);
  } catch (e) {
    console.warn(`[assistant] MEMORY.md export failed: ${e instanceof Error ? e.message : e}`);
  }
}

/** Export now and after every committed store transaction (debounced; memory is one of many writers). */
export function watchMemoryExport(service: AssistantService, file?: string) {
  let timer: NodeJS.Timeout | undefined;
  service.store.onCommit = () => {
    if (timer) return;
    timer = setTimeout(() => {
      timer = undefined;
      exportMemoryMd(service, file);
    }, 250);
    timer.unref();
  };
  exportMemoryMd(service, file);
}
