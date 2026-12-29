// Which connector and browser calls send or publish to other people, and what the owner is
// shown about them. The trust gate (assistant-gate.ts) turns a hit into an approval.

type Args = Record<string, unknown>;

/** `hint` = the call can't be judged or shown as it stands: refuse it and say how to redo it. */
export type SendVerdict = { why: string; hint?: string } | undefined;

const isObject = (v: unknown): v is Args => !!v && typeof v === "object" && !Array.isArray(v);
const filled = (v: unknown) => (Array.isArray(v) ? v.length > 0 : v !== undefined && v !== "");

// ── Connectors ───────────────────────────────────────────────────────────────

/** juancode's own MCP (under either name): sessions, chains and notify_owner, all owner-side. */
const OWN_SERVERS = new Set(["juancode", "oracle"]);
// One optional app prefix (`slack_read_…`), then the verb.
const READS =
  /^([a-z0-9]+_)?(get|list|search|read|fetch|find|query|describe|view|show|count|download)(_|$)/;
const UNSENDS =
  /^([a-z0-9]+_)?(delete|remove|trash|resolve|unresolve|unshare|archive|mark|label|unlabel|cancel|revoke|export)(_|$)/;
const SENDS =
  /(^|_)(send|reply|respond|rsvp|forward|post|repost|publish|tweet|share|invite|notify|announce|broadcast|comment|dm|react|reaction|submit|schedule_message|request_access|(project|initiative|status)_update)(_|$)/;
const SENDS_DRAFT =
  /(^|_)(send|publish|submit|schedule)_drafts?(_|$)|(^|_)drafts?_(send|publish|submit)(_|$)/;
const GUESTS =
  /^(added_?|add_?)?(attendees?|attendee_?emails?|guests?|guest_?emails?|invitees?)(_?to_?add)?$/i;
const NOTIFIES = /^(send_?updates|send_?notifications|notification_?level)$/i;

/** `PostComment`, `notion-create-comment` → `post_comment`, `notion_create_comment`. */
const snake = (s: string) =>
  s
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replace(/[^A-Za-z0-9]+/g, "_")
    .toLowerCase();

export function connectorSend(server: string, tool: string, args: Args): SendVerdict {
  if (OWN_SERVERS.has(server)) return undefined;
  const name = snake(tool);
  // A dispatcher (Zapier-style `execute_action`, live calls) names the real tool in its args.
  if (Array.isArray(args.calls))
    for (const c of args.calls) {
      const hit =
        isObject(c) &&
        connectorSend(
          String(c.connector ?? ""),
          String(c.tool ?? ""),
          isObject(c.args) ? c.args : {},
        );
      if (hit) return hit;
    }
  if (READS.test(name)) return undefined;
  const send = { why: "default: sends to other people (outbound)" };
  if (/^(users|org|public)$/.test(String(args.shared_live))) return send;
  if (name.includes("draft") && !SENDS_DRAFT.test(name)) return undefined;
  for (const [k, v] of Object.entries(args)) {
    if (GUESTS.test(k) && filled(v)) return send;
    if (NOTIFIES.test(k) && filled(v) && !/^(none|false)$/i.test(String(v))) return send;
  }
  if (UNSENDS.test(name)) return undefined;
  // A new Claude artifact is private to the owner; a shared one was caught by shared_live.
  if (/artifacts$/.test(server) && name.startsWith("publish_")) return undefined;
  const uploadsTo =
    /upload/.test(name) && ["channel_id", "channel", "channels"].some((k) => filled(args[k]));
  const inner = ["action", "tool", "tool_name", "operation"].map((k) => args[k]);
  const names = [name, ...inner.filter((v): v is string => typeof v === "string").map(snake)];
  if (!uploadsTo && !names.some((n) => SENDS.test(n) && !READS.test(n) && !UNSENDS.test(n)))
    return undefined;
  // The approval must show who gets what, and these calls carry only an id for it.
  if (filled(args.draftId) || SENDS_DRAFT.test(name))
    return {
      ...send,
      hint: "This sends a saved draft, so the approval could not show its recipient and content. Send it as a new message with the recipients, subject and body in the call.",
    };
  if (/(^|_)reply(_all)?$/.test(name) && filled(args.messageId))
    if (!filled(args.to) || (args.replyAll === true && !filled(args.cc)))
      return {
        ...send,
        hint: "The approval must show who gets this reply. Pass `to` (and `cc` for a reply-all) explicitly.",
      };
  return send;
}

// ── Browser ──────────────────────────────────────────────────────────────────

export const isBrowserTool = (tool: string) =>
  /^mcp__([^_]|_(?!_))*(playwright|chrome|browser)/i.test(tool) || /__browser_/.test(tool);

const CLICKS = /^(left_click|double_click|triple_click|right_click|browser_click)$/;
// What a label says the action does. "Sends …" is a send; "Reply" is one unless it only opens
// or focuses something ("Opens the reply box", "Comment field").
const SENDS_LABEL =
  /\b(send|sends|sending|publish|publishes|publishing|tweet|tweets|posts|replies|shares|forwards|invites|retweets?|reposts?|invia|enviar|senden|envoyer|pubblica|publicar)\b/i;
const MAY_SEND_LABEL =
  /\b(post|reply|share|comment|comments|forward|invite|rsvp|announce|submit|submits|confirm|confirms)\b/i;
const OPENS =
  /^\W*(opens?|focus(es)?|selects?|expands?|close[sd]?|dismiss(es)?|shows?|views?|scrolls?|switch(es)?|goes|go|navigates?|clears?|cancels?|hovers?)\b(?!.*\b(and|then|button)\b)/i;
const NOT_A_BUTTON = /\b(textbox|text|field|input|editor|box|area|link|tab|menu|heading|row)\b/i;
const LOOKUP = /\b(search|searches|filters?|find|address bar|url|log ?in|sign ?in)\b/i;
const ENTER = /(^|[\s+])(enter|return)($|\s)/i;
const SCRIPT_SENDS =
  /\.\s*(click|submit|requestSubmit|press|dblclick|tap)\s*\(|dispatchEvent|sendBeacon|XMLHttpRequest|\bmethod\b|WebSocket/;
const BARE_REF = /^(f\d+)?e\d+$/;

const labelSends = (label: string) =>
  !OPENS.test(label) &&
  (SENDS_LABEL.test(label) ||
    (MAY_SEND_LABEL.test(label) && !NOT_A_BUTTON.test(label) && !LOOKUP.test(label)));

interface PageState {
  url?: string;
  /** What was typed or attached since the page loaded: the content an approval shows. */
  typed: string[];
  /** Label of the field typed into last, so Enter in a search box is a lookup. */
  field?: string;
}

/** Follows each session's browser calls, because a click's own args hold neither the page nor
 *  the text it sends.
 *  shortcut: clicks are judged by the label the agent gives them; if agents mislabel sends,
 *  resolve the ref against the page snapshot instead. */
export class BrowserSends {
  private pages = new Map<string, PageState>();

  private page(session: string, server: string, args: Args): PageState {
    const key = `${session}\n${server}\n${String(args.tabId ?? "")}`;
    let page = this.pages.get(key);
    if (!page) {
      page = { typed: [] };
      this.pages.set(key, page);
      // Bounded: the oldest page is forgotten first.
      if (this.pages.size > 200) this.pages.delete(this.pages.keys().next().value!);
    }
    return page;
  }

  /** The call plus the page and typed text it would send, as the approval shows and binds it. */
  shown(session: string, tool: string, args: Args): Args {
    const server = tool.split("__")[1] ?? "";
    const actions = Array.isArray(args.actions) ? args.actions.filter(isObject) : [];
    const tab = actions.map((a) => a.input).find((i) => isObject(i) && i.tabId !== undefined);
    const page = this.page(session, server, isObject(tab) ? tab : args);
    return { call: args, page: page.url ?? "unknown page", typed: [...page.typed] };
  }

  /** Records what the call does to the page and says whether it sends. */
  judge(session: string, tool: string, args: Args): SendVerdict {
    const [, server = "", ...rest] = tool.split("__");
    return this.step(session, server, rest.join("__"), args);
  }

  private step(session: string, server: string, name: string, args: Args): SendVerdict {
    if (name === "browser_batch") {
      let found: SendVerdict;
      for (const a of Array.isArray(args.actions) ? args.actions : []) {
        if (!isObject(a)) continue;
        const hit = this.step(session, server, String(a.name), isObject(a.input) ? a.input : {});
        if (hit && (!found || hit.hint)) found = hit;
      }
      return found;
    }
    const page = this.page(session, server, args);
    const action = name === "computer" ? String(args.action) : name;
    const target =
      typeof args.target === "string" && !BARE_REF.test(args.target) ? args.target : "";
    const label = [args.element, args.action_summary, target].filter(Boolean).join(" ");
    const send = { why: "default: browser action that sends or publishes (outbound)" };
    const type = (text: unknown, field: string) => {
      page.field = field;
      page.typed.push(/pass(word|code)|\botp\b|secret/i.test(field) ? "(hidden)" : String(text));
    };

    if (/navigate$/.test(name) || (name === "browser_tabs" && args.url)) {
      page.url = String(args.url);
      page.typed = [];
      page.field = undefined;
    } else if (action === "type" || name === "browser_type") {
      type(args.text, label);
      const enters =
        args.submit === true ||
        ((action === "type" || args.slowly === true) && /[\r\n]/.test(String(args.text)));
      if (enters && !LOOKUP.test(label)) return send;
    } else if (name === "form_input") type(args.value, label);
    else if (name === "browser_fill_form")
      for (const f of Array.isArray(args.fields) ? args.fields : [])
        if (isObject(f)) type(f.value, `${String(f.name ?? "")} ${String(f.element ?? "")}`);
        else type(JSON.stringify(f), "");
    else if (/^(browser_)?(file_upload|drop)$/.test(name))
      page.typed.push(`attached: ${JSON.stringify(args.paths ?? args.data ?? null)}`);
    else if (action === "key" || name === "browser_press_key") {
      const key = String(args.key ?? args.text);
      if (ENTER.test(key) && !LOOKUP.test(label || page.field || "")) return send;
    } else if (name === "javascript_tool" || name === "browser_evaluate") {
      if (SCRIPT_SENDS.test(String(args.function ?? args.text))) return send;
    } else if (name.startsWith("browser_run_code")) {
      // Code loaded from a file is not in the call, so it can't be judged as harmless.
      if (typeof args.code !== "string" || SCRIPT_SENDS.test(args.code)) return send;
    } else if (CLICKS.test(action)) {
      if (!label)
        return {
          ...send,
          hint: `Say what this click does so it can be checked: retry once with \`${name === "computer" ? "action_summary" : "element"}\` naming the button or link and its effect (e.g. "Send button").`,
        };
      if (labelSends(label)) return send;
    }
    return undefined;
  }
}

// ── What the owner reads ─────────────────────────────────────────────────────

const WHO =
  /^(to|cc|bcc|recipients?|channel(_?(id|name))?|channels|user_?(id|ids)|email(_?address)?|chat_?space_?id|permission_?id|phone(_?number)?|thread_?(ts|id)|reply_?thread_?id|message_?id|target|page|.*(attendees?|guests?|invitees?|attendee_?emails?).*)$/i;
const WHAT =
  /^(subject|title|summary|message|text|body|html_?body|content|comment|initial_comment|caption|typed|status|description|file_?ids?|role)$/i;

const flat = (v: unknown) =>
  (typeof v === "string" ? v : JSON.stringify(v)).replace(/\s+/g, " ").trim();
const cut = (s: string, max: number) =>
  s.length > max ? `${s.slice(0, max)}… (cut, see the exact call)` : s;

/** "tool → who | what", recipients first and content cut to fit a card. */
export function summarizeSend(tool: string, args: Args): string {
  const pick = (re: RegExp) =>
    Object.entries(args)
      .filter(([k, v]) => re.test(k) && filled(v))
      .map(([k, v]) => `${k}: ${flat(v)}`)
      .join(" · ");
  const call = isObject(args.call) ? args.call : undefined; // a browser call (BrowserSends.shown)
  const did = call && flat(call.action_summary ?? call.element ?? call.target ?? call);
  const who = pick(WHO) || "recipient not named in the call";
  const what = pick(WHAT) || (call ? "nothing typed since the page loaded: check the page" : "");
  return [
    `${tool.replace(/^mcp__(claude_ai_)?/, "").replace("__", " ")} → ${cut(who, 400)}`,
    did && `does: ${cut(did, 200)}`,
    cut(what || flat(args), 600),
  ]
    .filter(Boolean)
    .join(" | ");
}
