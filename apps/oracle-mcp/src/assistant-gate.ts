// Trust gate behind the Assistant chat's PreToolUse hook: owner rules, a short default
// classifier, approvals bound to the exact tool+args (valid once), and an activity log.
import { createHash, randomUUID } from "node:crypto";
import {
  chmodSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { EventEmitter } from "node:events";
import { DatabaseSync } from "node:sqlite";
import type { Router } from "express";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AssistantHookInput } from "./assistant-hooks.ts";
import {
  BrowserSends,
  connectorSend,
  isBrowserTool,
  summarizeSend,
  type SendVerdict,
} from "./assistant-sends.ts";
import { gateStatus, type GateProvider } from "./assistant-gate-status.ts";
import { oracleDir } from "./oracle.ts";
import { ok } from "./tool-result.ts";

export type GateDecision = "allow" | "ask" | "deny";

/** One owner rule. `tool` is a glob (`*` = any run of chars); `args` must equal the
 *  call's input exactly; `match` is a regex tested against the input's JSON. */
export interface TrustRule {
  id?: string;
  tool: string;
  args?: unknown;
  match?: string;
}

export interface TrustRules {
  deny: TrustRule[];
  ask: TrustRule[];
  allow: TrustRule[];
  /** MCP server name (the `<server>` in `mcp__<server>__tool`) → its send level.
   *  `read` denies send-type calls; `read+send` lets them through without asking. */
  connectors: Record<string, "read" | "read+send">;
  /** What the loader dropped and why, so a typo is visible instead of silently ignored. */
  problems?: string[];
}

export const rulesFile = () => join(oracleDir(), "assistant-rules.json");

/** The rules file as JSON, or why it can't be used. A missing file is fine (`{}`). */
function readRulesDoc(file: string): { doc: Record<string, unknown> } | { problem: string } {
  let text: string;
  try {
    text = readFileSync(file, "utf8");
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return { doc: {} };
    return { problem: `cannot read ${file}: ${(e as Error).message}` };
  }
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch (e) {
    return { problem: `${file} is not valid JSON: ${(e as Error).message}` };
  }
  if (!raw || typeof raw !== "object" || Array.isArray(raw))
    return { problem: `${file} is not a JSON object` };
  return { doc: raw as Record<string, unknown> };
}

/** Re-read on every call. Missing file = defaults only; anything unusable is dropped and
 *  explained in `problems` (a broken file means defaults only, with the reason). */
export function readTrustRules(file = rulesFile()): TrustRules & { problems: string[] } {
  const rules: TrustRules & { problems: string[] } = {
    deny: [],
    ask: [],
    allow: [],
    connectors: {},
    problems: [],
  };
  const read = readRulesDoc(file);
  if ("problem" in read) {
    rules.problems.push(`${read.problem} — using defaults only`);
    return rules;
  }
  const r = read.doc;
  for (const k of ["deny", "ask", "allow"] as const) {
    if (r[k] === undefined) continue;
    if (!Array.isArray(r[k])) {
      rules.problems.push(`"${k}" must be an array — ignored`);
      continue;
    }
    (r[k] as unknown[]).forEach((x, i) => {
      const rule = (typeof x === "string" ? { tool: x } : x) as TrustRule | null;
      const where = `${k}[${i}]${rule && typeof rule.id === "string" ? ` (${rule.id})` : ""}`;
      if (!rule || typeof rule !== "object" || typeof rule.tool !== "string")
        return rules.problems.push(`${where} needs a string \`tool\` — ignored`);
      if (rule.match !== undefined) {
        try {
          new RegExp(String(rule.match));
        } catch (e) {
          // Kept: a broken regex matches nothing (see ruleMatches), but say so.
          rules.problems.push(`${where} has a bad \`match\` regex: ${(e as Error).message}`);
        }
      }
      rules[k].push(rule);
    });
  }
  if (r.connectors !== undefined && (!r.connectors || typeof r.connectors !== "object"))
    rules.problems.push(`"connectors" must be an object — ignored`);
  else if (r.connectors)
    for (const [name, level] of Object.entries(r.connectors))
      if (level === "read" || level === "read+send") rules.connectors[name] = level;
      else rules.problems.push(`connectors["${name}"] must be "read" or "read+send" — ignored`);
  return rules;
}

/** Stable JSON: object keys sorted, so the same args always hash the same. */
export function canonical(v: unknown): string {
  if (Array.isArray(v)) return `[${v.map(canonical).join(",")}]`;
  if (v && typeof v === "object")
    return `{${Object.keys(v)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${canonical((v as Record<string, unknown>)[k])}`)
      .join(",")}}`;
  return JSON.stringify(v ?? null);
}

export const callHash = (tool: string, input: unknown) =>
  createHash("sha256")
    .update(`${tool}\n${canonical(input)}`)
    .digest("hex");

const glob = (pattern: string) =>
  new RegExp(`^${pattern.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")}$`);

function ruleMatches(rule: TrustRule, tool: string, input: unknown): boolean {
  if (!glob(rule.tool).test(tool)) return false;
  if (rule.args !== undefined && canonical(rule.args) !== canonical(input)) return false;
  if (rule.match !== undefined) {
    try {
      if (!new RegExp(rule.match).test(JSON.stringify(input ?? null))) return false;
    } catch {
      return false; // a broken regex matches nothing rather than everything
    }
  }
  return true;
}

// The whole default policy. Anything not listed is read-only or local work and passes.
// A read verb first (optionally after one app prefix: `slack_read_…`) is never a send, so
// `get_post`, `list_shared_drives` or `get_share_link` don't ask.
const READ_TOOL =
  /^([a-z0-9]+_)?(get|list|search|read|fetch|find|query|describe|view|show|count|download)(_|$)/i;
const SEND_TOOL = /(^|_)(send|reply|forward|post|schedule_message|share|trash|delete)(_|$)/i;
const DRAFT_TOOL = /draft/i;
const RISKY_BASH: [RegExp, string][] = [
  [/\bgit\s+push\b/, "git push"],
  [/\brm\s+-\w*(rf|fr)\w*\b|\brm\s+-\w*r\w*\s+-\w*f/, "rm -rf"],
  [/\b(ssh|scp|rsync)\s/, "remote shell"],
  [
    /\b(curl|wget)\b.*(\s-d\b|--data|\s-F\b|--form|-X\s*(POST|PUT|PATCH|DELETE)|--post|--upload|\s-T\b)/,
    "curl/wget with a body",
  ],
  [/\bgh\s+(pr|issue)\s+(create|comment|merge|close|edit)\b/, "gh pr/issue write"],
  [/\bbrew\s+install\b|\bnpm\s+(i|install)\b.*\s(-g|--global)\b|\bnpm\s+-g\s/, "global install"],
];

// Agents POST to juancode's own loopback APIs all day (dispatch, chain-notes, handoff/ready):
// a curl/wget whose every URL is one of those is local work. Anything the lexer can't place
// (an unknown option, a proxy/config/resolve flag, `$VAR` host, a curl nested in a string)
// leaves it to the "with a body" rule.
const JUANCODE_URL =
  /^(?:https?:\/\/)?(?:127\.0\.0\.1|localhost|\[::1\]):(?:4280|4281)(?:[/?#][^\s\\]*)?$/i;
const FETCH_OPTS: Record<
  string,
  { flags: string; valued: string; long: Set<string>; longValued: Set<string> }
> = {
  curl: {
    flags: "sSfLkviIgGN#q",
    valued: "dHXomAwFTuebc",
    long: new Set(
      "silent show-error fail fail-with-body location insecure verbose include compressed globoff get no-progress-meter no-buffer http1.1".split(
        " ",
      ),
    ),
    longValued: new Set(
      "data data-binary data-raw data-urlencode data-ascii json header request output max-time connect-timeout user-agent write-out form form-string upload-file url cookie user retry referer".split(
        " ",
      ),
    ),
  },
  wget: {
    flags: "qvc",
    valued: "OoTtU",
    long: new Set("quiet no-verbose".split(" ")),
    longValued: new Set(
      "post-data post-file body-data body-file method header output-document timeout tries user-agent".split(
        " ",
      ),
    ),
  },
};

/** Quote-aware split into simple commands (`|`, `;`, `&`, newline, parens), dropping
 *  redirect targets. Undefined when a quote is left open. */
function shellCommands(cmd: string): string[][] | undefined {
  const out: string[][] = [[]];
  let word: string | undefined;
  let skipNext = false;
  const flush = () => {
    if (word !== undefined && !skipNext) out.at(-1)!.push(word);
    else if (word !== undefined) skipNext = false;
    word = undefined;
  };
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i]!;
    if (c === "'") {
      const j = cmd.indexOf("'", i + 1);
      if (j < 0) return undefined;
      word = (word ?? "") + cmd.slice(i + 1, j);
      i = j;
    } else if (c === '"') {
      let j = i + 1;
      let s = "";
      for (; j < cmd.length && cmd[j] !== '"'; j++)
        s += cmd[j] === "\\" ? (cmd[++j] ?? "") : cmd[j];
      if (j >= cmd.length) return undefined;
      word = (word ?? "") + s;
      i = j;
    } else if (c === "\\") {
      if (cmd[i + 1] !== "\n") word = (word ?? "") + (cmd[i + 1] ?? "");
      i++;
    } else if (c === "<" || c === ">") {
      if (word !== undefined && /^\d+$/.test(word)) word = undefined; // `2>`
      flush();
      while (/[<>&|\d-]/.test(cmd[i + 1] ?? "")) i++;
      skipNext = true;
    } else if (/[|;&\n()]/.test(c)) {
      flush();
      skipNext = false;
      out.push([]);
    } else if (/\s/.test(c)) flush();
    else word = (word ?? "") + c;
  }
  flush();
  return out.filter((w) => w.length);
}

/** The command with its heredoc bodies cut out, and those bodies; undefined when a body
 *  never ends. */
function splitHeredocs(cmd: string): { command: string; bodies: string[] } | undefined {
  const out: string[] = [];
  const bodies: string[] = [];
  const ends: string[] = [];
  let body: string[] | undefined;
  for (const line of cmd.split("\n")) {
    if (body) {
      if (line.replace(/^\t+/, "") !== ends[0]) {
        body.push(line);
        continue;
      }
      bodies.push(body.join("\n"));
      ends.shift();
      body = ends.length ? [] : undefined;
      continue;
    }
    out.push(line);
    for (const m of line.matchAll(/(?<!<)<<-?\s*(['"]?)([\w.-]+)\1/g)) ends.push(m[2]!);
    if (ends.length) body = [];
  }
  return body ? undefined : { command: out.join("\n"), bodies };
}

/** The command with its heredoc bodies cut out (a prompt full of apostrophes), or undefined
 *  when a body names curl/wget (`bash <<EOF curl … EOF`) or never ends. */
function withoutHeredocs(cmd: string): string | undefined {
  const split = splitHeredocs(cmd);
  if (!split || split.bodies.some((b) => /\b(curl|wget)\b/.test(b))) return undefined;
  return split.command;
}

/** True when every curl/wget in the command only talks to juancode on loopback :4280/:4281. */
export function juancodeLocalOnly(raw: string): boolean {
  const command = withoutHeredocs(raw);
  if (command === undefined) return false;
  const cmds = shellCommands(command);
  if (!cmds) return false;
  const fetches = cmds
    .map((words) => {
      let i = 0;
      while (i < words.length && (WRAPPERS.has(words[i]!) || /^\w+=/.test(words[i]!))) i++;
      return words.slice(i);
    })
    .filter((w) => w.length && Object.hasOwn(FETCH_OPTS, basename(w[0]!)));
  // Every curl/wget word must be one we parse here: not inside a string, `sh -c`, `$(…)`.
  if (fetches.length !== (command.match(/\b(curl|wget)\b/g) ?? []).length) return false;
  return fetches.every(([bin, ...args]) => {
    const o = FETCH_OPTS[basename(bin!)]!;
    let urls = 0;
    for (let i = 0; i < args.length; i++) {
      const a = args[i]!;
      if (a === "--") {
        const rest = args.slice(i + 1);
        return rest.length + urls > 0 && rest.every((u) => JUANCODE_URL.test(u));
      }
      if (a.startsWith("--")) {
        const [name, inline] = a.slice(2).split(/=(.*)/s);
        if (o.long.has(name!) && inline === undefined) continue;
        if (!o.longValued.has(name!)) return false;
        const value = inline ?? args[++i];
        if (value === undefined) return false;
        if (name === "url" && !(JUANCODE_URL.test(value) && ++urls)) return false;
      } else if (a.startsWith("-") && a.length > 1) {
        for (let k = 1; k < a.length; k++) {
          if (o.flags.includes(a[k]!)) continue;
          if (!o.valued.includes(a[k]!)) return false;
          if (k === a.length - 1) i++; // value is the next word
          break;
        }
      } else if (JUANCODE_URL.test(a)) urls++;
      else return false;
    }
    return urls > 0;
  });
}

// Commands whose arguments are only data (a grep pattern, an echo, a ticket's text): what
// those arguments say is never run. Everything else is judged by RISKY_BASH on its words.
const DATA_CMDS = new Set(
  "echo printf grep egrep fgrep rg bd jq cat head tail wc tee sort uniq ls mkdir touch cd test [ true false :".split(
    " ",
  ),
);
// Commands that only feed a heredoc body somewhere (a file, a ticket, a loopback POST); with
// anything else in the command (`| bash`, `python <<EOF`) the bodies are judged as code.
const HEREDOC_SINKS = new Set([...DATA_CMDS, "curl", "wget"]);
// git subcommands whose words are messages or revs, never code (no `-c alias…` before them).
const GIT_DATA = new Set(["commit", "log", "show", "diff", "status", "tag"]);
const SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh"]);
// Run text that came from elsewhere (stdin, a variable, a file): with one of these in the
// command, a mention anywhere may be what runs, so the whole command is judged as text.
const INDIRECT = new Set([...SHELLS, "eval", "xargs", "source", ".", "parallel"]);
// git's global options that take the next word as their value (`git -C dir push`).
const GIT_VALUED = new Set(["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"]);

function rawRisk(text: string, skip?: string): string | undefined {
  return RISKY_BASH.find(([re, what]) => what !== skip && re.test(text))?.[1];
}

/** True when `words` runs `git … push` (global options in between allowed). */
function gitPushes(words: string[]): boolean {
  if (basename(words[0]!) !== "git") return false;
  let i = 1;
  while (words[i]?.startsWith("-")) i += GIT_VALUED.has(words[i]!) ? 2 : 1;
  return words[i] === "push";
}

/** The risky thing one simple command does, judged by what runs rather than what it mentions. */
function wordsRisk(words: string[], ctx: RiskCtx): string | undefined {
  const skip = ctx.skip;
  let i = 0;
  for (; i < words.length && /^\w+=/.test(words[i]!); i++) {
    const hit = rawRisk(words[i]!, skip); // `X="git push"; $X`
    if (hit) return hit;
  }
  const w = words.slice(i);
  if (!w.length) return undefined;
  const name = basename(w[0]!);
  // `bash -c '<script>'`: judge the script itself, the same way.
  if (SHELLS.has(name)) {
    let j = 1;
    while (/^-[a-zA-Z]+$/.test(w[j] ?? "") && !/[oO]/.test(w[j]!)) j++;
    if (j > 1 && w.slice(1, j).some((f) => f.includes("c")) && w[j] !== undefined)
      return bashRisk(w[j]!, ctx);
  }
  const data =
    (DATA_CMDS.has(name) && !(name === "rg" && w.some((a) => a.startsWith("--pre")))) ||
    (name === "git" && GIT_DATA.has(w[1]!));
  if (data) {
    // Still runs: `echo "$(git push)"`, backticks.
    const args = w.slice(1).join(" ");
    return /\$\(|`/.test(args) ? bashRisk(args.replace(/\$\(|[`()]/g, "\n"), ctx) : undefined;
  }
  if (/[$`]/.test(w[0]!) || w.some((x) => INDIRECT.has(basename(x)))) ctx.indirect = true;
  // Anything else (sudo, xargs, timeout, python -c, if/then …): the old substring rules on
  // its words, plus git push anywhere in them (`xargs git -C d push`).
  const hit = rawRisk(w.join(" "), skip);
  if (hit) return hit;
  if (skip !== "git push" && w.some((_, k) => gitPushes(w.slice(k)))) return "git push";
  return undefined;
}

interface RiskCtx {
  skip?: string;
  indirect: boolean;
}

/** The first RISKY_BASH label a shell command really does (not `skip`), or undefined.
 *  Whatever the lexer can't follow (an open quote, an unended heredoc) is judged as text. */
function bashRisk(command: string, ctx: RiskCtx): string | undefined {
  const skip = ctx.skip;
  const split = splitHeredocs(command);
  const cmds = split && shellCommands(split.command);
  if (!split || !cmds) return rawRisk(command, skip);
  if (!cmds.every((w) => HEREDOC_SINKS.has(basename(w.find((x) => !/^\w+=/.test(x)) ?? ":"))))
    for (const body of split.bodies) {
      const hit = rawRisk(body, skip);
      if (hit) return hit;
    }
  for (const words of cmds) {
    const hit = wordsRisk(words, ctx);
    if (hit) return hit;
  }
  return undefined;
}

/** Returns the default verdict for a call no owner rule matched. */
export function classify(tool: string, input: unknown): { decision: GateDecision; why: string } {
  const args = (input && typeof input === "object" ? input : {}) as Record<string, unknown>;
  if (tool === "Bash" && typeof args.command === "string") {
    const command = args.command;
    const judge = (skip?: string) => {
      const ctx: RiskCtx = { skip, indirect: false };
      return bashRisk(command, ctx) ?? (ctx.indirect ? rawRisk(command, skip) : undefined);
    };
    let hit = judge();
    if (hit === "curl/wget with a body" && juancodeLocalOnly(command)) hit = judge(hit);
    if (hit) return { decision: "ask", why: `default: ${hit}` };
  }
  if (tool.startsWith("mcp__")) {
    const name = tool.split("__").slice(2).join("__");
    // A check's command detector runs unattended on every due time: judge it as that Bash call.
    const detector = args.detector as Record<string, unknown> | undefined;
    if (/^schedule_(create|update)$/.test(name) && typeof detector?.command === "string")
      return classify("Bash", { command: detector.command });
    if (
      SEND_TOOL.test(name) &&
      !DRAFT_TOOL.test(name) &&
      !READ_TOOL.test(name) &&
      !/^schedule_/.test(name)
    )
      return { decision: "ask", why: "default: outbound or hard to undo" };
  }
  return { decision: "allow", why: "default: read-only or local" };
}

const FILE_WRITE_TOOLS = new Set(["Write", "Edit", "MultiEdit", "NotebookEdit"]);

/** The locked skill folder a file-writing call would touch, if any: a learned skill whose
 *  `.claude/skills/<name>/` holds a `LOCKED` file is the owner's and is never rewritten. */
export function lockedSkillDir(tool: string, input: unknown, cwd?: string): string | undefined {
  if (!FILE_WRITE_TOOLS.has(tool)) return undefined;
  const a = (input && typeof input === "object" ? input : {}) as Record<string, unknown>;
  const file = [a.file_path, a.notebook_path].find((v): v is string => typeof v === "string");
  if (!file) return undefined;
  const m = /^(.*\/\.claude\/skills\/[^/]+)(\/|$)/.exec(resolve(cwd ?? process.cwd(), file));
  return m && existsSync(join(m[1]!, "LOCKED")) ? m[1] : undefined;
}

// Bash and locked skills: plain reads pass, a clear write onto a locked dir is denied,
// anything else that names one asks. Parsing is lexical (no shell), so it errs to "ask".
const BASH_READS = new Set(
  "cat less more head tail grep egrep fgrep rg ls wc file stat diff cmp find sed awk jq sort uniq cut tree bat md5 shasum readlink realpath du echo printf pwd cd test [ true".split(
    " ",
  ),
);
const BASH_WRITES = new Set(
  "rm rmdir unlink mv touch truncate tee chmod chown chflags shred mkdir patch".split(" "),
);
const BASH_COPIES = new Set(["cp", "install", "ln", "rsync", "ditto"]);
const IN_PLACE = new Set(["sed", "perl", "ruby", "gsed"]);
const WRAPPERS = new Set(["sudo", "env", "command", "nohup", "time", "exec"]);

/** The locked skill dir a shell word points into (`~`, `$HOME`, relative, or a glob name). */
function lockedPathIn(word: string, cwd: string): string | undefined {
  const path = word
    .replace(/^[\w.-]*=/, "") // of=…, --file=…
    .replace(/^(~|\$HOME|\$\{HOME\})(?=\/|$)/, homedir());
  if (!/(^|\/)skills(\/|$)/.test(path)) return undefined;
  const abs = resolve(cwd, path);
  const m =
    /^(.*\/\.claude\/skills)(?:\/([^/]+)|\/?$)/.exec(abs) ?? /^()skills\/([^/]+)/.exec(path); // `skills/x` from inside .claude: assume the control dir
  if (!m) return undefined;
  const root = m[1] || join(cwd, ".claude", "skills");
  const names = /[*?[]/.test(m[2] ?? "*")
    ? (() => {
        try {
          return readdirSync(root).filter((n) => glob((m[2] ?? "*").replace(/\?/g, "*")).test(n));
        } catch {
          return [];
        }
      })()
    : [m[2]!];
  const hit = names.find((n) => existsSync(join(root, n, "LOCKED")));
  return hit ? join(root, hit) : undefined;
}

// Words the shell would rewrite before running: `$X`, `$(…)`, backticks, globs, braces.
const UNKNOWN = "\0"; // an expansion we cannot know (unset var, command substitution)
const SKILL_SUBSTR = /[^\s'"`;|&<>(),=]*\.claude\/skills(?:\/[^\s'"`;|&<>(),]*)?/g;
const unquote = (w: string) => w.replace(/^["']|["']$/g, "");

function expand(word: string, vars: Map<string, string>): string {
  return word
    .replace(/\$\([^)]*\)?|`[^`]*`?/g, UNKNOWN)
    .replace(
      /\$\{(\w+)[^}]*\}|\$(\w+|[@*#?$!-])/g,
      (_, a?: string, b?: string) => vars.get(a ?? b!) ?? process.env[a ?? b!] ?? UNKNOWN,
    )
    .replace(/^~(?=\/|$)/, homedir());
}

/** Locked skill dirs under the control dir, $HOME, and any `.claude` the path names. */
function lockedDirs(cwd: string, abs?: string): string[] {
  const roots = new Set([join(cwd, ".claude", "skills"), join(homedir(), ".claude", "skills")]);
  const up = /^(.*\/\.claude)(\/|$)/.exec(cwd);
  if (up) roots.add(join(up[1]!, "skills"));
  if (abs)
    roots.add(basename(abs) === ".claude" ? join(abs, "skills") : join(abs, ".claude", "skills"));
  return [...roots].flatMap((root) => {
    try {
      return readdirSync(root)
        .filter((n) => existsSync(join(root, n, "LOCKED")))
        .map((n) => join(root, n));
    } catch {
      return [];
    }
  });
}

/** A literal path that is an ancestor of a locked skill (`rm -rf .claude`, `rm -rf .`). */
function lockedBelow(path: string, cwd: string): string | undefined {
  const abs = resolve(cwd, path);
  return lockedDirs(cwd, abs).find((d) => d.startsWith(abs === "/" ? "/" : `${abs}/`));
}

function globComponent(c: string): RegExp | undefined {
  const re = c
    .replace(/[.+^$()|\\]/g, "\\$&")
    .replace(/\?/g, ".")
    .replace(/\*/g, ".*")
    .replace(/\[!/g, "[^")
    .replace(/\{([^{}]*,[^{}]*)\}/g, (_, b: string) => `(?:${b.split(",").join("|")})`)
    .replaceAll(UNKNOWN, ".*");
  try {
    return new RegExp(`^${re}$`);
  } catch {
    return undefined; // unparseable: assume it could match
  }
}

/** The locked skill a word with globs/braces/unknown expansions could resolve to (or above,
 *  when `ancestor`). Component-wise, so it errs toward a match. */
function patternHit(x: string, cwd: string, ancestor: boolean): string | undefined {
  const p = (/^[/\0]/.test(x) ? x : `${cwd}/${x}`).replace(/\{[^{}]*\/[^{}]*\}/g, UNKNOWN);
  const comps = p.split("/").filter((c) => c !== "" && c !== ".");
  for (const dir of lockedDirs(cwd)) {
    const want = dir.split("/").filter(Boolean);
    let i = 0;
    for (; i < comps.length && i < want.length; i++) {
      if (comps[i]!.startsWith(UNKNOWN) || comps[i] === "..") return dir;
      if (globComponent(comps[i]!)?.test(want[i]!) === false) break;
    }
    if (i === want.length || (ancestor && i === comps.length)) return dir;
  }
  return undefined;
}

/** What a Bash command does to a locked learned skill: undefined when it names none or only
 *  reads it, "deny" for rm/mv/cp onto/sed -i/tee/redirects into it (or rm/mv of a parent),
 *  "ask" when unsure: an interpreter whose code names it, or a glob/brace/variable that could
 *  resolve into it. Parsing is lexical (no shell), so it errs to "ask", never to allow. */
export function lockedSkillBash(
  command: string,
  cwd: string = process.cwd(),
): { decision: "deny" | "ask"; dir: string; why: string } | undefined {
  let mentioned: string | undefined;
  let unsure = false;
  const vars = new Map<string, string>();
  for (const m of command.matchAll(
    /(?:^|[\s;&|(])(?:export\s+|local\s+|declare\s+)?([A-Za-z_]\w*)=("[^"]*"|'[^']*'|[^\s;&|)]*)/g,
  ))
    vars.set(m[1]!, expand(unquote(m[2]!), vars));
  // sure: names a locked skill literally; otherwise it only could (glob, brace, $X).
  const hitOf = (word: string, ancestor: boolean) => {
    const x = expand(word, vars);
    if (!x.includes(UNKNOWN)) {
      const dir =
        lockedPathIn(x, cwd) ??
        [...x.matchAll(SKILL_SUBSTR)].map((m) => lockedPathIn(m[0], cwd)).find(Boolean) ??
        (ancestor && !x.startsWith("-") ? lockedBelow(x, cwd) : undefined);
      if (dir) return { dir, sure: true };
    }
    if (!/[\0*?[{]/.test(x)) return undefined;
    const dir = patternHit(x, cwd, ancestor);
    return dir ? { dir, sure: false } : undefined;
  };
  for (const seg of command.split(/&&|\|\||(?<!>)\||[;\n]/)) {
    // Redirect targets: `> f`, `>> f`, `>| f`, `2> f`, `&> f` (not `2>&1`).
    for (const r of seg.matchAll(/(?:\d|&)?>[>|]?(?!&)\s*("[^"]*"|'[^']*'|[^\s;|&<>]+)/g)) {
      const target = unquote(r[1]!);
      const hit = hitOf(target, false);
      if (hit?.sure) return { decision: "deny", dir: hit.dir, why: "redirect into it" };
      if (hit) mentioned ??= hit.dir;
      if (target !== "/dev/null") unsure = true;
    }
    const words = (seg.replace(/(?:\d|&)?>[>|]?&?\s*\S+/g, " ").match(/"[^"]*"|'[^']*'|\S+/g) ?? [])
      .flatMap((w) => unquote(w).split(/\s+/)) // `bash -c "rm …"` still names it
      .filter(Boolean);
    while (words.length && (WRAPPERS.has(words[0]!) || /^\w+=/.test(words[0]!))) words.shift();
    if (!words.length) continue;
    const cmd = basename(words[0]!);
    const args = words.slice(1);
    // The first word itself (a heredoc line of python, a script inside the skill) only asks.
    const self = hitOf(words[0]!, false);
    if (self) mentioned ??= self.dir;
    const ancestor = BASH_WRITES.has(cmd) && cmd !== "mkdir" && cmd !== "touch";
    const hits = args.map((w) => hitOf(w, ancestor));
    const dir = hits.find((h) => h?.sure)?.dir;
    mentioned ??= hits.find(Boolean)?.dir;
    if (!dir) {
      if (!BASH_READS.has(cmd) || self) unsure = true;
      continue;
    }
    if (BASH_WRITES.has(cmd)) return { decision: "deny", dir, why: cmd };
    const operands = args.filter((w) => !w.startsWith("-"));
    if (BASH_COPIES.has(cmd)) {
      const dest = args.includes("-t") ? args[args.indexOf("-t") + 1] : operands.at(-1);
      const onto = dest ? hitOf(dest, false) : undefined;
      if (onto?.sure) return { decision: "deny", dir, why: `${cmd} onto it` };
      if (onto) unsure = true;
      continue; // copying out of a locked skill is a read
    }
    if (IN_PLACE.has(cmd) && args.some((w) => /^-[a-zA-Z]*i|^--in-place/.test(w)))
      return { decision: "deny", dir, why: `${cmd} -i` };
    if (cmd === "find" && args.some((w) => /^-(delete|exec|execdir|ok|fprint)/.test(w)))
      return { decision: "deny", dir, why: "find -delete/-exec" };
    if (!BASH_READS.has(cmd) || (cmd === "awk" && args.some((w) => /[>|]|system\(/.test(w))))
      unsure = true;
  }
  if (!mentioned) return undefined;
  return unsure ? { decision: "ask", dir: mentioned, why: "unsure whether it writes" } : undefined;
}

/** Owner rules beat the default: deny, then ask, then allow. The default then asks for a call
 *  that sends to other people (`send`), denies a read-only connector's, and allows the rest. */
export function decide(
  tool: string,
  input: unknown,
  rules: TrustRules,
  send?: SendVerdict,
): { decision: GateDecision; why: string } {
  for (const kind of ["deny", "ask", "allow"] as const) {
    const i = rules[kind].findIndex((r) => ruleMatches(r, tool, input));
    if (i >= 0) return { decision: kind, why: `rule ${rules[kind][i]!.id ?? `${kind}[${i}]`}` };
  }
  const verdict = send ? { decision: "ask" as const, why: send.why } : classify(tool, input);
  const server = tool.startsWith("mcp__") ? tool.split("__")[1]! : "";
  const level = Object.entries(rules.connectors).find(
    ([name]) => name === server || server.endsWith(`_${name}`),
  )?.[1];
  if (verdict.decision !== "ask") return verdict;
  if (level === "read" && verdict.why.includes("outbound"))
    return { decision: "deny", why: `connector ${server} is read-only` };
  if (send)
    return level === "read+send"
      ? { decision: "allow", why: `connector ${server} is read+send` }
      : verdict;
  // Everything that isn't a send is accepted by default: the classifier only labels the log.
  return { decision: "allow", why: verdict.why };
}

/** A short, secret-light description of the call for the log and approval cards. */
export function summarize(tool: string, input: unknown): string {
  const a = (input && typeof input === "object" ? input : {}) as Record<string, unknown>;
  const key = ["command", "file_path", "url", "channel_id", "to", "query", "path"].find(
    (k) => typeof a[k] === "string",
  );
  const text = key ? `${key}: ${String(a[key])}` : JSON.stringify(input ?? null);
  return `${tool} ${text.replace(/\s+/g, " ")}`.slice(0, 200);
}

export interface Approval {
  id: string;
  hash: string;
  tool: string;
  summary: string;
  sessionId: string | null;
  state: "pending" | "approved" | "denied" | "expired" | "used";
  createdAt: string;
  resolvedAt: string | null;
}

export interface ActivityEntry {
  at: string;
  sessionId: string | null;
  tool: string;
  summary: string;
  decision: "allow" | "deny";
  why: string;
}

/** What remote surfaces (Telegram) need: a new pending approval, and how one ended. */
export type GateEvent =
  | { type: "pending"; approval: Approval; why: string; reason: string | null }
  | { type: "resolved"; id: string; state: Approval["state"] };

/** Module-level so a listener (the Telegram bridge) can subscribe without opening the DB. */
export const gateEvents = new EventEmitter<{ event: [GateEvent] }>();
/** A Today card was written for a Telegram-bound notification (its item id); /gate-events
 *  pushes it so the Mac shows the card now, not on its next 15 s poll (oracle-20h). */
export const todayEvents = new EventEmitter<{ item: [string] }>();

export const APPROVAL_WAIT_MS = 570_000; // under the hook's curl -m 590
const RETENTION_MS = 90 * 86_400_000;
const NOT_APPROVED = "owner has not approved; do not retry, tell the owner";

export class TrustGate {
  private db: DatabaseSync;
  private prunedAt = 0;
  private browser = new BrowserSends();
  private waiters = new Map<string, Set<(state: Approval["state"]) => void>>();

  constructor(
    path = join(oracleDir(), "assistant.sqlite"),
    private readonly rules: () => TrustRules = readTrustRules,
    private readonly waitMs = APPROVAL_WAIT_MS,
    private readonly rulesPath = rulesFile,
  ) {
    if (path !== ":memory:") {
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
      closeSync(openSync(path, "a", 0o600));
      chmodSync(path, 0o600);
    }
    this.db = new DatabaseSync(path);
    this.db.exec(`PRAGMA busy_timeout=5000;
      CREATE TABLE IF NOT EXISTS trust_approvals (
        id TEXT PRIMARY KEY, hash TEXT NOT NULL, tool TEXT NOT NULL, args TEXT NOT NULL,
        summary TEXT NOT NULL, session_id TEXT, state TEXT NOT NULL,
        created_at TEXT NOT NULL, resolved_at TEXT
      );
      CREATE INDEX IF NOT EXISTS trust_approvals_hash ON trust_approvals(hash, state);
      CREATE TABLE IF NOT EXISTS trust_activity (
        seq INTEGER PRIMARY KEY AUTOINCREMENT, at TEXT NOT NULL, session_id TEXT,
        tool TEXT NOT NULL, summary TEXT NOT NULL, decision TEXT NOT NULL, why TEXT NOT NULL
      );`);
    // Nobody waits on a pending approval from a previous process.
    this.db
      .prepare(
        "UPDATE trust_approvals SET state='expired', resolved_at=? WHERE state IN ('pending','approved')",
      )
      .run(new Date().toISOString());
    this.prune();
  }

  /** Drop activity and finished approvals older than 90 days; at most once a day. */
  prune(now = Date.now()) {
    if (now - this.prunedAt < 86_400_000) return;
    this.prunedAt = now;
    const cutoff = new Date(now - RETENTION_MS).toISOString();
    this.db.prepare("DELETE FROM trust_activity WHERE at < ?").run(cutoff);
    this.db
      .prepare(
        "DELETE FROM trust_approvals WHERE created_at < ? AND state NOT IN ('pending','approved')",
      )
      .run(cutoff);
  }

  close() {
    this.db.close();
  }

  private log(e: ActivityEntry) {
    this.db
      .prepare(
        "INSERT INTO trust_activity (at, session_id, tool, summary, decision, why) VALUES (?,?,?,?,?,?)",
      )
      .run(e.at, e.sessionId, e.tool, e.summary, e.decision, e.why);
    this.prune();
  }

  activity(limit = 50): ActivityEntry[] {
    return this.db
      .prepare(
        "SELECT at, session_id AS sessionId, tool, summary, decision, why FROM trust_activity ORDER BY seq DESC LIMIT ?",
      )
      .all(Math.max(1, Math.min(500, limit))) as unknown as ActivityEntry[];
  }

  /** When the gate last checked a call of this CLI session (ms), if ever. */
  lastChecked(sessionId: string): number | undefined {
    const row = this.db
      .prepare("SELECT at FROM trust_activity WHERE session_id=? ORDER BY seq DESC LIMIT 1")
      .get(sessionId) as { at: string } | undefined;
    return row && Date.parse(row.at);
  }

  approvals(state?: Approval["state"]): Approval[] {
    const cols =
      "id, hash, tool, summary, session_id AS sessionId, state, created_at AS createdAt, resolved_at AS resolvedAt";
    return (state
      ? this.db
          .prepare(`SELECT ${cols} FROM trust_approvals WHERE state=? ORDER BY created_at DESC`)
          .all(state)
      : this.db
          .prepare(`SELECT ${cols} FROM trust_approvals ORDER BY created_at DESC LIMIT 100`)
          .all()) as unknown as Approval[];
  }

  /** One approval with the exact call it holds, for the Mac's approval sheet. Never sent to
   *  the phone, which only gets the minimized list (assistant-mobile.ts). */
  approval(id: string): (Approval & { args: string }) | undefined {
    return this.db
      .prepare(
        "SELECT id, hash, tool, args, summary, session_id AS sessionId, state, created_at AS createdAt, resolved_at AS resolvedAt FROM trust_approvals WHERE id=?",
      )
      .get(id) as unknown as (Approval & { args: string }) | undefined;
  }

  private setState(id: string, from: Approval["state"], to: Approval["state"]): boolean {
    const changed =
      Number(
        this.db
          .prepare("UPDATE trust_approvals SET state=?, resolved_at=? WHERE id=? AND state=?")
          .run(to, new Date().toISOString(), id, from).changes,
      ) === 1;
    if (changed && from === "pending")
      gateEvents.emit("event", { type: "resolved", id, state: to });
    return changed;
  }

  /** Owner's answer. `always` also appends an exact-args allow rule to the rules file; if
   *  that file is broken it throws `RulesFileBroken` and leaves the approval pending. */
  resolve(id: string, decision: "approve" | "always" | "deny"): Approval["state"] | undefined {
    const row = this.db
      .prepare("SELECT tool, args FROM trust_approvals WHERE id=? AND state='pending'")
      .get(id) as { tool: string; args: string } | undefined;
    if (!row) return undefined;
    const to = decision === "deny" ? "denied" : "approved";
    // A click's args ("Send button", e12) say nothing about what it sends: never a standing rule.
    if (decision === "always" && isBrowserTool(row.tool))
      throw new AlwaysRefused(
        "A browser action can't be always allowed: the same click can send anything. Approve it once.",
      );
    // Write the rule first: a refusal must not have approved the call already.
    if (decision === "always") this.appendAllowRule(row.tool, JSON.parse(row.args), id);
    if (!this.setState(id, "pending", to)) return undefined;
    for (const wake of this.waiters.get(id) ?? []) wake(to);
    return to;
  }

  private appendAllowRule(tool: string, args: unknown, approvalId: string) {
    const file = this.rulesPath();
    // Never rewrite a file we can't fully read: that would drop the owner's other rules.
    const read = readRulesDoc(file);
    if ("problem" in read) throw new RulesFileBroken(read.problem);
    const doc = read.doc;
    if (doc.allow !== undefined && !Array.isArray(doc.allow))
      throw new RulesFileBroken(`"allow" in ${file} is not an array`);
    const allow = (doc.allow as unknown[] | undefined) ?? [];
    doc.allow = [...allow, { id: `always-${approvalId.slice(0, 8)}`, tool, args }];
    mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
    writeFileSync(file, `${JSON.stringify(doc, null, 2)}\n`, { mode: 0o600 });
  }

  /** The PreToolUse decision, as the hook output Claude Code reads. */
  async preToolUse(input: AssistantHookInput, signal?: AbortSignal): Promise<unknown> {
    const tool = typeof input.tool_name === "string" ? input.tool_name : "";
    const args = input.tool_input ?? {};
    const sessionId = typeof input.session_id === "string" ? input.session_id : null;
    const fields = args as Record<string, unknown>;
    const browser = isBrowserTool(tool);
    const [, server = "", ...name] = tool.startsWith("mcp__") ? tool.split("__") : [];
    const send = browser
      ? this.browser.judge(sessionId ?? "", tool, fields)
      : server
        ? connectorSend(server, name.join("__"), fields)
        : undefined;
    // What an approval shows and is bound to: the call, plus a browser's page and typed text.
    const bound = () =>
      browser && send ? this.browser.shown(sessionId ?? "", tool, fields) : fields;
    const held = bound();
    const summary = send ? summarizeSend(tool, held) : summarize(tool, args);
    const entry = (decision: "allow" | "deny", why: string) =>
      this.log({ at: new Date().toISOString(), sessionId, tool, summary, decision, why });
    const out = (decision: "allow" | "deny", reason: string) => ({
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: decision,
        permissionDecisionReason: reason,
      },
    });

    const cwd = typeof input.cwd === "string" ? input.cwd : undefined;
    const command = (args as Record<string, unknown>).command;
    const shell =
      tool === "Bash" && typeof command === "string" ? lockedSkillBash(command, cwd) : undefined;
    const locked =
      lockedSkillDir(tool, args, cwd) ?? (shell?.decision === "deny" ? shell.dir : undefined);
    if (locked) {
      entry("deny", `locked skill ${locked}${shell ? ` (bash: ${shell.why})` : ""}`);
      return out(
        "deny",
        `The owner locked this skill (${locked}/LOCKED): never rewrite it. Do not retry; tell the owner what you wanted to change.`,
      );
    }

    let verdict = decide(tool, args, this.rules(), send);
    // Owner rules (and "always") still win; only the default pass becomes a question.
    if (shell && verdict.decision === "allow" && verdict.why.startsWith("default"))
      verdict = { decision: "ask", why: `locked skill ${shell.dir}: ${shell.why}` };
    if (verdict.decision === "allow") {
      entry("allow", verdict.why);
      return verdict.why.startsWith("default") ? {} : out("allow", verdict.why);
    }
    if (verdict.decision === "deny") {
      entry("deny", verdict.why);
      return out("deny", `Blocked by the owner's trust rules (${verdict.why}). Do not retry.`);
    }

    if (send?.hint && verdict.why === send.why) {
      entry("deny", `${send.why}: incomplete call`);
      return out("deny", `Not run: this may send to other people. ${send.hint}`);
    }

    // Needs approval: join an identical pending request, or open one.
    const hash = callHash(tool, held);
    let id = (
      this.db
        .prepare("SELECT id FROM trust_approvals WHERE hash=? AND state='pending'")
        .get(hash) as { id: string } | undefined
    )?.id;
    if (!id) {
      id = randomUUID();
      this.db
        .prepare(
          "INSERT INTO trust_approvals (id, hash, tool, args, summary, session_id, state, created_at) VALUES (?,?,?,?,?,?,'pending',?)",
        )
        .run(id, hash, tool, canonical(held), summary, sessionId, new Date().toISOString());
      const a = args as Record<string, unknown>;
      const approval = this.approvals("pending").find((x) => x.id === id)!;
      gateEvents.emit("event", {
        type: "pending",
        approval,
        why: verdict.why,
        reason: typeof a.description === "string" ? a.description : null,
      });
    }
    const state = await this.wait(id, signal);
    if (state === "approved" && this.setState(id, "approved", "used")) {
      if (callHash(tool, bound()) !== hash) {
        entry("deny", `approval ${id}: the page changed while waiting`);
        return out("deny", "The page or typed text changed after the owner was asked. Ask again.");
      }
      entry("allow", `approval ${id}`);
      return out("allow", `Owner approved this exact call (approval ${id}).`);
    }
    if (state === "pending") this.setState(id, "pending", "expired");
    entry("deny", `approval ${id} ${state === "denied" ? "denied" : "not granted"}`);
    return out("deny", `${verdict.why} needs approval ${id}: ${NOT_APPROVED}.`);
  }

  private wait(id: string, signal?: AbortSignal): Promise<Approval["state"]> {
    return new Promise((resolve) => {
      let set = this.waiters.get(id);
      if (!set) this.waiters.set(id, (set = new Set()));
      const done = (state: Approval["state"]) => {
        clearTimeout(timer);
        signal?.removeEventListener("abort", onAbort);
        set.delete(done);
        if (set.size === 0) this.waiters.delete(id);
        resolve(state);
      };
      const onAbort = () => done("pending");
      const timer = setTimeout(() => done("pending"), this.waitMs);
      set.add(done);
      signal?.addEventListener("abort", onAbort, { once: true });
    });
  }
}

/** "Always" can't be recorded for this approval; it stays pending. */
export class AlwaysRefused extends Error {}

export class RulesFileBroken extends AlwaysRefused {
  constructor(problem: string) {
    super(`Not adding an always-rule: ${problem}. Fix the file, or approve once.`);
  }
}

let shared: TrustGate | undefined;
/** The sidecar's gate, opened on first use so importing this module touches no disk. */
export const trustGate = () => (shared ??= new TrustGate());

/** GET /approvals, POST /approvals/:id, GET /activity — inside the owner-local router. */
export function registerAssistantGateRoutes(router: Router, gate: () => TrustGate = trustGate) {
  router.get("/approvals", (req, res) => {
    const state = typeof req.query.state === "string" ? req.query.state : undefined;
    res.json({ approvals: gate().approvals(state as Approval["state"] | undefined) });
  });
  router.get("/approvals/:id", (req, res) => {
    const approval = gate().approval(req.params.id);
    if (!approval) {
      res.status(404).json({ error: "No such approval" });
      return;
    }
    res.json(approval);
  });
  router.post("/approvals/:id", (req, res) => {
    const decision = (req.body as { decision?: unknown } | undefined)?.decision;
    if (decision !== "approve" && decision !== "always" && decision !== "deny") {
      res.status(400).json({ error: "decision must be approve, always or deny" });
      return;
    }
    let state: Approval["state"] | undefined;
    try {
      state = gate().resolve(req.params.id, decision);
    } catch (e) {
      if (!(e instanceof AlwaysRefused)) throw e;
      res.status(409).json({ error: e.message });
      return;
    }
    if (!state) {
      res.status(409).json({ error: "No pending approval with that id (expired or answered)" });
      return;
    }
    res.json({ id: req.params.id, state });
  });
  // The owner rules as the gate reads them now, with anything it dropped in `problems`.
  router.get("/rules", (_req, res) => {
    res.json({ file: rulesFile(), ...readTrustRules() });
  });
  // Is a chat on this CLI gated? Without `launchedAt` (ms): one started now. With it, and the
  // CLI's own `sessionId`: that open chat.
  router.get("/gate-status/:provider", async (req, res) => {
    const provider = req.params.provider;
    if (!["claude", "codex", "opencode", "kimi"].includes(provider)) {
      res.status(404).json({ error: "Unknown provider" });
      return;
    }
    const { sessionId, launchedAt } = req.query;
    if (launchedAt !== undefined && !(Number(launchedAt) > 0)) {
      res.status(400).json({ error: "launchedAt must be a time in ms" });
      return;
    }
    const chat =
      launchedAt === undefined
        ? undefined
        : {
            launchedAt: Number(launchedAt),
            lastChecked: typeof sessionId === "string" ? gate().lastChecked(sessionId) : undefined,
          };
    res.json({ provider, ...(await gateStatus(provider as GateProvider, chat)) });
  });
  router.get("/activity", (req, res) => {
    const limit = Number(req.query.limit);
    res.json({ activity: gate().activity(Number.isFinite(limit) && limit > 0 ? limit : 50) });
  });
  // SSE push for the Mac: one `gate` event per approval opened or resolved, and one `today`
  // event per Today card a notification wrote, so it reloads its snapshot now instead of on
  // the next poll. Ids only; the snapshot carries the details.
  router.get("/gate-events", (_req, res) => {
    res.writeHead(200, {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-store",
      Connection: "keep-alive",
    });
    res.write(": open\n\n");
    const send = (ev: GateEvent) => {
      const id = ev.type === "pending" ? ev.approval.id : ev.id;
      res.write(`event: gate\ndata: ${JSON.stringify({ type: ev.type, id })}\n\n`);
    };
    const today = (id: string) => res.write(`event: today\ndata: ${JSON.stringify({ id })}\n\n`);
    gateEvents.on("event", send);
    todayEvents.on("item", today);
    // Under the client's idle timeout, so a quiet stream is not mistaken for a dead one.
    const ping = setInterval(() => res.write(": ping\n\n"), 25_000);
    res.on("close", () => {
      clearInterval(ping);
      gateEvents.off("event", send);
      todayEvents.off("item", today);
    });
  });
}

export function registerActivityTool(server: McpServer, gate: () => TrustGate = trustGate) {
  server.registerTool(
    "activity_recent",
    {
      title: "Recent Assistant actions",
      description:
        "The Assistant's most recent tool calls as the trust gate saw them: time, tool, short args, allowed or denied, and why (owner rule, default, or approval id). Newest first.",
      inputSchema: { limit: z.number().int().min(1).max(200).optional() },
    },
    async ({ limit }) => ok(JSON.stringify(gate().activity(limit ?? 20))),
  );
}
