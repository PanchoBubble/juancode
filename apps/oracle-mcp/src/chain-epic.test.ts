import { describe, expect, it } from "vitest";
import { chainSetEpic, type ChainEpicDeps } from "./chain-epic.ts";
import type { ChainResult } from "./native-events.ts";
import type { SessionSummary } from "./telegram-format.ts";

const orch: SessionSummary = {
  id: "orch-1",
  provider: "claude",
  cwd: "/repo",
  title: "Orchestrator",
  status: "running",
  archived: false,
  updatedAt: 0,
  cliSessionId: "cli-1",
};

function deps(types: Record<string, string>, result: ChainResult = { ok: true, op: "setEpic" }) {
  const sent: [string, string][] = [];
  const d: ChainEpicDeps = {
    sessions: async () => [orch],
    issueType: async (cwd, id) => (cwd === "/repo" ? (types[id] ?? null) : null),
    setEpic: async (sessionId, epic) => {
      sent.push([sessionId, epic]);
      return result;
    },
  };
  return { d, sent };
}

describe("chain_set_epic (juancode-hd99.8)", () => {
  it("links an epic of the caller's own project, by its CLI session id", async () => {
    const { d, sent } = deps({ "proj-7": "epic" });
    await expect(chainSetEpic(d, { fromSessionId: "cli-1", epic: " proj-7 " })).resolves.toMatch(
      /Linked epic proj-7/,
    );
    expect(sent).toEqual([["orch-1", "proj-7"]]);
  });

  it("sends nothing for an id that is unknown in the project or not an epic", async () => {
    const { d, sent } = deps({ "proj-8": "task" });
    await expect(chainSetEpic(d, { fromSessionId: "orch-1", epic: "other-1" })).rejects.toThrow(
      /No issue other-1/,
    );
    await expect(chainSetEpic(d, { fromSessionId: "orch-1", epic: "proj-8" })).rejects.toThrow(
      /not an epic/,
    );
    expect(sent).toEqual([]);
  });

  it("reports the daemon's refusal instead of claiming success", async () => {
    const { d } = deps({ "proj-7": "epic" }, { ok: false, op: "setEpic", error: "chain-epic-conflict" });
    await expect(chainSetEpic(d, { fromSessionId: "orch-1", epic: "proj-7" })).rejects.toThrow(
      /different epic/,
    );
  });
});
