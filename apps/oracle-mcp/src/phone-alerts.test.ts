import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { PhoneAlerts } from "./phone-alerts.ts";

const waiting = (id: string, notify = true) => ({
  sessionId: id,
  state: "waiting_input" as const,
  notify,
});

function setup() {
  const sent: string[] = [];
  const path = join(mkdtempSync(join(tmpdir(), "pa-")), "pa.json");
  const presence = { away: false };
  const alerts = new PhoneAlerts(
    path,
    async (_t, id) => void sent.push(id),
    async () => presence.away,
  );
  return { alerts, sent, path, presence };
}

describe("phone alerts", () => {
  it("stays quiet while the Mac is attended and the session is not phone-driven", async () => {
    const { alerts, sent } = setup();
    await alerts.onEvent(waiting("a"));
    expect(sent).toEqual([]);
  });

  it("alerts once per entry when away, or when phone-driven; never when muted", async () => {
    const { alerts, sent, path, presence } = setup();
    presence.away = true;
    await alerts.onEvent(waiting("a"));
    await alerts.onEvent(waiting("a")); // repeat frame, same wait
    presence.away = false;
    alerts.markDriven("b");
    await alerts.onEvent(waiting("b"));
    await alerts.onEvent(waiting("c", false)); // connect-time snapshot
    await alerts.onEvent({ ...waiting("d"), dispatchId: "phone-1" }); // created from the phone
    alerts.setEnabled("b", false);
    await alerts.onEvent({ sessionId: "b", state: "busy", notify: false });
    await alerts.onEvent(waiting("b"));
    expect(sent).toEqual(["a", "b", "d"]);
    // topic and mutes survive a restart
    const again = new PhoneAlerts(path);
    expect(again.state()).toMatchObject({ topic: alerts.topic, muted: ["b"] });
  });
});
