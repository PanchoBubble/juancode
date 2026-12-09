// Decides, per notification, whether Telegram hears about it now, later or never
// (juancode-spvz.2, docs/presence-aware-notifications.md §3). Producers hand over an
// item instead of sending. Away (or mode=always): send now. At desk: info is not sent
// to Telegram (the Mac already banners it); blocking is held and sent after
// escalateMinutes if still unresolved, or at once when presence flips to away.
// Quiet hours (juancode-spvz.3) hold blocking and info from every producer, away or
// not; they are routed afresh when quiet hours end. Urgent ignores them.
// Held items live in memory: after a restart the activity stream replays
// waiting_input, which re-holds session items. A sent item's Telegram messages are
// remembered until it resolves, then edited to say so with their buttons dropped
// (juancode-spvz.5, CLEARED in §3). An item with a `notice` is also listed as open
// (openItems, GET /api/notifications) until it resolves, so the Mac can banner it and
// withdraw the banner when it is handled anywhere (juancode-spvz.4). Every item with a
// notice or summary also lands in the Today feed (feedItems, GET /api/notifications/feed)
// until the owner clears it; clearing resolves it (juancode-la7e).
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export type NotifyClass = "urgent" | "blocking" | "info";

/** One Telegram message an item sent; `text` is what an edit appends the handled line to. */
export type SentMessage = { chatId: number; messageId: number; text: string };

/** Replace a message's text and drop its keyboard (telegram.ts editMessageText). */
export type EditMessage = (chatId: number, messageId: number, text: string) => Promise<void>;

export const HANDLED_LINE = "✓ Handled";

export interface NotifyItem {
  /** Identity of the thing being notified about; a newer item with the same key
   *  replaces a held one but keeps its escalation deadline (WS replays don't reset it). */
  key: string;
  class: NotifyClass;
  /** The eventual Telegram send, including its dedupe and reply-routing record. Returns
   *  the messages to clear when the item resolves (none for an item with nothing to act on). */
  send: () => Promise<SentMessage[] | void>;
  /** Read at escalation time; a resolved held item is dropped, never sent. */
  isResolved?: () => boolean;
  /** What the Mac shows for an item it has no banner of its own for. */
  notice?: Notice;
  /** What the Today feed shows when there is no notice (the item has a Mac surface of its own). */
  summary?: Notice;
}

export type Notice = { title: string; body: string; sessionId?: string };

/** One open item as the app reads it. `id` is stable while the item stays open, so the
 *  app banners it once; `heldUntil` is when a held item escalates to Telegram (ms). */
export type OpenItem = Notice & { id: string; class: NotifyClass; heldUntil: number | null };

/** One row of the Today feed (juancode-la7e): every routed item with a notice or summary,
 *  kept until the owner clears it. A newer item with the same key updates its row. */
export type FeedEntry = Notice & {
  id: string;
  key: string;
  class: NotifyClass;
  at: number;
  /** Handled elsewhere (answered, approved, closed); the row stays until cleared. */
  resolved: boolean;
};

export const FEED_MAX = 200;

/** An item that can never report itself resolved leaves the open list after this. */
export const OPEN_TTL_MS = 60 * 60_000;

export type RoutingConfig = {
  mode: "auto" | "always" | "never";
  idleMinutes: number;
  escalateMinutes: number;
  digestMinutes: number;
};

export const DEFAULT_ROUTING: RoutingConfig = {
  mode: "auto",
  idleMinutes: 3,
  escalateMinutes: 5,
  digestMinutes: 10,
};

export const routingConfigPath = () => join(homedir(), ".juancode", "notify-routing.json");

/** Missing or unreadable file = defaults; a bad field falls back to its default alone. */
export function readRoutingConfig(path = routingConfigPath()): RoutingConfig {
  let raw: Record<string, unknown> = {};
  try {
    const parsed: unknown = JSON.parse(readFileSync(path, "utf8"));
    if (parsed && typeof parsed === "object") raw = parsed as Record<string, unknown>;
  } catch {
    return { ...DEFAULT_ROUTING };
  }
  const minutes = (k: "idleMinutes" | "escalateMinutes" | "digestMinutes") => {
    const v = raw[k];
    return typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : DEFAULT_ROUTING[k];
  };
  const mode = raw.mode === "always" || raw.mode === "never" ? raw.mode : "auto";
  return {
    mode,
    idleMinutes: minutes("idleMinutes"),
    escalateMinutes: minutes("escalateMinutes"),
    digestMinutes: minutes("digestMinutes"),
  };
}

/** The slice of presence.ts the router needs, so tests inject their own. */
export type PresenceSource = {
  isAway(): Promise<boolean>;
  /** Optional: the reason behind isAway, for the decision log. */
  awayReason?(): Promise<string>;
  onAway(listener: () => void): () => void;
};

/** Reasons that count as at the desk. A failed lock/idle read is only reported with the app
 *  connected, which can banner: a false "away" pages the phone for every item, a false
 *  "present" only delays a blocking item by escalateMinutes. */
export const atDesk = (reason: string) => reason === "present" || reason === "read failure";

/** What route() did now: sent to Telegram, held for later, dropped, or the send threw. */
export type RouteOutcome = "sent" | "held" | "dropped" | "failed";

const QUIET_POLL_MS = 60_000;

type Held = { item: NotifyItem; timer: ReturnType<typeof setTimeout>; until: number };
type Open = { item: NotifyItem; id: string; at: number };

export class NotifyRouter {
  private held = new Map<string, Held>();
  // shortcut: in memory, so a restart forgets them and those messages keep their keypad;
  // approvals persist theirs in telegram_approval_refs (telegram.ts), not here. Persist these
  // too if stale ask/session keypads turn out to matter.
  private sent = new Map<string, SentMessage[]>();
  private quietHeld = new Map<string, NotifyItem>();
  private quietTimer: ReturnType<typeof setInterval> | null = null;
  private open = new Map<string, Open>();
  // shortcut: in memory, so a sidecar restart empties the Today feed; persist if that bites.
  private feed = new Map<string, Open>();

  constructor(
    private presence: PresenceSource,
    private config: () => RoutingConfig = readRoutingConfig,
    /** Set by the Telegram bridge once it has a token (telegram.ts defaultDeps). */
    public edit?: EditMessage,
    /** Owner quiet hours; index.ts sets the real one once the assistant store exists. */
    public quietNow: () => boolean = () => false,
    /** Called after each Telegram send; index.ts sets it so the owner's Today inbox gets a
     *  card for everything Telegram got (oracle-20h). */
    public onSent?: (item: NotifyItem) => void,
  ) {
    presence.onAway(() => {
      for (const key of [...this.held.keys()]) void this.release(key, "presence went away");
    });
  }

  async route(item: NotifyItem): Promise<RouteOutcome> {
    const { mode, escalateMinutes } = this.config();
    if (item.notice) this.markOpen(item);
    if (item.notice ?? item.summary) this.markFeed(item);
    if (item.class === "urgent") return this.deliver(item, "sent", "urgent");
    if (mode === "never") return this.decided(item, "dropped", "mode=never");
    if (this.quiet()) {
      this.holdQuiet(item);
      return this.decided(item, "held", "quiet hours");
    }
    if (mode === "always") return this.deliver(item, "sent", "mode=always");
    const reason = await this.awayReason();
    if (!atDesk(reason)) {
      this.forget(item.key); // superseded by this send; must not escalate a duplicate
      return this.deliver(item, "sent", `away: ${reason}`);
    }
    if (item.class === "info") return this.decided(item, "dropped", reason);

    const existing = this.held.get(item.key);
    if (existing) {
      existing.item = item;
      return this.decided(item, "held", `${reason}, already held`);
    }
    const ms = escalateMinutes * 60_000;
    const timer = setTimeout(() => void this.release(item.key, `after ${escalateMinutes}min`), ms);
    this.held.set(item.key, { item, timer, until: Date.now() + ms });
    return this.decided(item, "held", reason);
  }

  /** Remember messages sent for `key` outside route() (e.g. a chain_ask ping), so
   *  resolve() clears them too. Already resolved = cleared at once. */
  async track(key: string, messages: SentMessage[], isResolved?: () => boolean): Promise<void> {
    if (messages.length === 0) return;
    this.sent.set(key, [...(this.sent.get(key) ?? []), ...messages]);
    // The item can resolve while its send was in flight; resolve() then found nothing.
    if (isResolved?.()) await this.resolve(key);
  }

  /** The item is handled: a held one is dropped, a sent one's messages are edited once
   *  to say so and lose their buttons. Unknown key = nothing to do. */
  async resolve(key: string): Promise<void> {
    const held = this.forget(key)?.item ?? this.quietHeld.get(key);
    this.quietHeld.delete(key);
    if (held) this.decided(held, "dropped", "resolved while held");
    this.open.delete(key);
    const messages = this.sent.get(key);
    if (!messages) return;
    this.sent.delete(key);
    for (const m of messages) {
      try {
        await this.edit?.(m.chatId, m.messageId, `${m.text}\n\n${HANDLED_LINE}`);
      } catch (e) {
        console.warn(`notify ${key} edit failed:`, e instanceof Error ? e.message : e);
      }
    }
  }

  /** Items with a notice that are not handled yet, oldest first. Resolved ones are
   *  dropped here, since nothing else polls them; so are unresolvable ones past OPEN_TTL_MS. */
  openItems(now = Date.now()): OpenItem[] {
    const out: OpenItem[] = [];
    for (const [key, o] of this.open) {
      const { isResolved } = o.item;
      if (isResolved ? isResolved() : now - o.at > OPEN_TTL_MS) {
        this.open.delete(key);
        continue;
      }
      out.push({
        ...o.item.notice!,
        id: o.id,
        class: o.item.class,
        heldUntil: this.held.get(key)?.until ?? null,
      });
    }
    return out;
  }

  /** The Today feed, oldest first. */
  feedItems(): FeedEntry[] {
    return [...this.feed.entries()].map(([key, o]) => ({
      ...(o.item.notice ?? o.item.summary)!,
      id: o.id,
      key,
      class: o.item.class,
      at: o.at,
      resolved: o.item.isResolved?.() ?? false,
    }));
  }

  /** The owner cleared these rows (all of them when `ids` is undefined): each is resolved,
   *  so a held one never reaches Telegram and a sent one is marked handled there. */
  async dismiss(ids?: string[]): Promise<FeedEntry[]> {
    const gone = this.feedItems().filter((e) => !ids || ids.includes(e.id));
    for (const e of gone) {
      this.feed.delete(e.key);
      // Not awaited: resolve() edits Telegram, and a slow Telegram must not hold the app's Clear/Task.
      void this.resolve(e.key);
    }
    return gone;
  }

  /** Keys currently held, for escalation or until quiet hours end. */
  heldKeys(): string[] {
    return [...new Set([...this.held.keys(), ...this.quietHeld.keys()])];
  }

  /** Once quiet hours are over, routes every item they held, as if it arrived now. */
  async flushQuiet(): Promise<void> {
    if (this.quiet()) return;
    const items = [...this.quietHeld.values()];
    this.quietHeld.clear();
    this.stopQuietTimer();
    for (const item of items) if (!item.isResolved?.()) await this.route(item);
  }

  /** A newer item for an open key keeps its id (a WS replay is not a new banner). */
  private markOpen(item: NotifyItem) {
    const o = this.open.get(item.key);
    if (o) o.item = item;
    else this.open.set(item.key, { item, id: randomUUID(), at: Date.now() });
  }

  /** An update moves the row to the end (newest), keeping its id. */
  private markFeed(item: NotifyItem) {
    const id = this.feed.get(item.key)?.id ?? randomUUID();
    this.feed.delete(item.key);
    this.feed.set(item.key, { item, id, at: Date.now() });
    for (const key of this.feed.keys()) {
      if (this.feed.size <= FEED_MAX) break;
      this.feed.delete(key);
    }
  }

  private quiet(): boolean {
    try {
      return this.quietNow();
    } catch (e) {
      console.warn("quiet hours read failed:", e instanceof Error ? e.message : e);
      return false;
    }
  }

  private holdQuiet(item: NotifyItem) {
    this.forget(item.key);
    this.quietHeld.set(item.key, item);
    this.quietTimer ??= setInterval(() => void this.flushQuiet(), QUIET_POLL_MS);
    this.quietTimer.unref?.();
  }

  private stopQuietTimer() {
    if (this.quietTimer) clearInterval(this.quietTimer);
    this.quietTimer = null;
  }

  private forget(key: string): Held | undefined {
    const h = this.held.get(key);
    if (h) {
      clearTimeout(h.timer);
      this.held.delete(key);
    }
    return h;
  }

  private async release(key: string, why: string): Promise<void> {
    const h = this.forget(key);
    if (!h) return;
    if (h.item.isResolved?.()) {
      this.decided(h.item, "dropped", `resolved before escalation (${why})`);
    } else if (this.quiet()) {
      this.holdQuiet(h.item);
      this.decided(h.item, "held", `quiet hours (${why})`);
    } else await this.deliver(h.item, "escalated", why);
  }

  private async deliver(
    item: NotifyItem,
    outcome: "sent" | "escalated",
    why: string,
  ): Promise<RouteOutcome> {
    try {
      const messages = await item.send();
      if (messages) await this.track(item.key, messages, item.isResolved);
      try {
        this.onSent?.(item);
      } catch (e) {
        console.warn(`notify ${item.key} today card failed:`, e instanceof Error ? e.message : e);
      }
      this.decided(item, outcome, why);
      return "sent";
    } catch (e) {
      console.warn(`notify ${item.key} failed:`, e instanceof Error ? e.message : e);
      this.decided(item, "failed", why);
      return "failed";
    }
  }

  private async awayReason(): Promise<string> {
    if (this.presence.awayReason) return this.presence.awayReason();
    return (await this.presence.isAway()) ? "away" : "present";
  }

  /** One log line per route decision, so the live sidecar's choice can be read back. */
  private decided<O extends RouteOutcome | "escalated">(
    item: NotifyItem,
    outcome: O,
    why: string,
  ): O {
    console.log(
      `notify-router key=${item.key} class=${item.class} outcome=${outcome} why="${why}"${item.notice ? " mac=banner" : ""}`,
    );
    return outcome;
  }
}
