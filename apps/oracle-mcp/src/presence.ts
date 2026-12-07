// Is the owner at the Mac? (juancode-spvz.1, docs/presence-aware-notifications.md §3)
// Read on demand when a notification is routed; nothing polls. Away when the console
// is locked, input has been idle past the threshold, the app reported the display
// asleep, or the app is not connected (nothing could show a banner). A failed lock/idle
// read counts as present (atDesk in notify-router.ts) and logs its error once.
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { nativeConnected } from "./native-events.ts";
import { atDesk, readRoutingConfig } from "./notify-router.ts";

const run = promisify(execFile);
const ioreg = async (...args: string[]) =>
  (await run("ioreg", args, { timeout: 2_000, maxBuffer: 4 << 20 })).stdout;

export type AwayReason =
  | "present"
  | "locked"
  | "idle"
  | "display asleep"
  | "app disconnected"
  | "read failure";

export type PresenceReaders = {
  locked(): Promise<boolean>;
  idleSeconds(): Promise<number>;
  appConnected(): boolean;
};

/** Parses `"IOConsoleLocked" = Yes|No` out of `ioreg -n Root -d1`. */
export function parseLocked(out: string): boolean {
  const m = /"IOConsoleLocked" = (Yes|No)/.exec(out);
  if (!m) throw new Error("IOConsoleLocked not found");
  return m[1] === "Yes";
}

/** Parses `"HIDIdleTime" = <ns>` out of `ioreg -c IOHIDSystem -d4`, in seconds. */
export function parseIdleSeconds(out: string): number {
  const m = /"HIDIdleTime" = (\d+)/.exec(out);
  if (!m) throw new Error("HIDIdleTime not found");
  return Number(m[1]) / 1e9;
}

export const macReaders: PresenceReaders = {
  locked: async () => parseLocked(await ioreg("-n", "Root", "-d1")),
  idleSeconds: async () => parseIdleSeconds(await ioreg("-c", "IOHIDSystem", "-d4")),
  appConnected: nativeConnected,
};

export class Presence {
  private displayAsleep = false;
  private awayListeners = new Set<() => void>();
  private loggedErrors = new Set<string>();

  constructor(
    private readers: PresenceReaders = macReaders,
    private idleMinutes = 3,
  ) {}

  /** The app's POST /api/phone-alerts/presence (locked or display asleep). Going away
   *  fires onAway listeners, so held items can be flushed the moment the screen locks. */
  reportFromApp(away: boolean): void {
    this.displayAsleep = away;
    if (!away) return;
    for (const listener of this.awayListeners) {
      try {
        listener();
      } catch (e) {
        console.warn("presence away listener failed:", e);
      }
    }
  }

  onAway(listener: () => void): () => void {
    this.awayListeners.add(listener);
    return () => {
      this.awayListeners.delete(listener);
    };
  }

  /** Why the owner counts as away, or "present". The router logs it per decision. */
  async awayReason(): Promise<AwayReason> {
    if (this.displayAsleep) return "display asleep";
    if (!this.readers.appConnected()) return "app disconnected";
    try {
      const [locked, idle] = await Promise.all([this.readers.locked(), this.readers.idleSeconds()]);
      if (locked) return "locked";
      return idle >= this.idleMinutes * 60 ? "idle" : "present";
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      if (!this.loggedErrors.has(msg)) {
        this.loggedErrors.add(msg);
        console.warn("presence read failed (counted as present):", msg);
      }
      return "read failure";
    }
  }

  async isAway(): Promise<boolean> {
    return !atDesk(await this.awayReason());
  }
}

// shortcut: idleMinutes is read once at startup; a changed file needs a sidecar restart.
export const presence = new Presence(macReaders, readRoutingConfig().idleMinutes);
