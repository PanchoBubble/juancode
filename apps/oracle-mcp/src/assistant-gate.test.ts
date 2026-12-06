import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { readTrustRules, TrustGate } from "./assistant-gate.ts";

const decision = (out: unknown) =>
  (out as { hookSpecificOutput?: { permissionDecision?: string } }).hookSpecificOutput
    ?.permissionDecision ?? "pass";

describe("trust gate", () => {
  it("allows reads, approves a send once, 'always' adds a rule, deny rules block", async () => {
    const rules = join(mkdtempSync(join(tmpdir(), "assistant-gate-")), "assistant-rules.json");
    const gate = new TrustGate(
      ":memory:",
      () => readTrustRules(rules),
      5_000,
      () => rules,
    );
    const send = {
      tool_name: "mcp__claude_ai_Slack__slack_send_message",
      tool_input: { channel_id: "C1", text: "hi" },
      session_id: "s1",
    };
    const pending = async () => {
      for (let i = 0; i < 100 && gate.approvals("pending").length === 0; i++)
        await new Promise((r) => setTimeout(r, 5));
      return gate.approvals("pending");
    };

    expect(
      decision(await gate.preToolUse({ tool_name: "Bash", tool_input: { command: "ls" } })),
    ).toBe("pass");

    // Approve once: that exact call goes through, the same call again asks again.
    let call = gate.preToolUse(send);
    let [ask] = await pending();
    expect(gate.approvals("pending")).toHaveLength(1);
    gate.resolve(ask!.id, "approve");
    expect(decision(await call)).toBe("allow");
    call = gate.preToolUse(send);
    [ask] = await pending();
    gate.resolve(ask!.id, "deny");
    expect(decision(await call)).toBe("deny");

    // Always: appends an exact-args allow rule; the next identical call passes unasked.
    call = gate.preToolUse(send);
    [ask] = await pending();
    gate.resolve(ask!.id, "always");
    expect(decision(await call)).toBe("allow");
    expect(JSON.parse(readFileSync(rules, "utf8")).allow).toHaveLength(1);
    expect(decision(await gate.preToolUse(send))).toBe("allow");
    expect(gate.approvals("pending")).toHaveLength(0);

    // A deny rule beats everything, including the allow rule above.
    writeFileSync(
      rules,
      JSON.stringify({ ...JSON.parse(readFileSync(rules, "utf8")), deny: ["mcp__*Slack*"] }),
    );
    expect(decision(await gate.preToolUse(send))).toBe("deny");

    expect(gate.activity().map((a) => a.decision)).toEqual([
      "deny",
      "allow",
      "allow",
      "deny",
      "allow",
      "allow",
    ]);
    gate.close();
  });

  it("denies and logs a write into a learned skill the owner locked", async () => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-skills-"));
    const skill = join(dir, ".claude", "skills", "weekly-report");
    mkdirSync(skill, { recursive: true });
    const gate = new TrustGate(":memory:", () => readTrustRules(join(dir, "none.json")));
    const write = (file_path: string) =>
      gate.preToolUse({ tool_name: "Write", tool_input: { file_path, content: "x" }, cwd: dir });

    expect(decision(await write(".claude/skills/weekly-report/SKILL.md"))).toBe("pass");
    writeFileSync(join(skill, "LOCKED"), "");
    expect(decision(await write(".claude/skills/weekly-report/SKILL.md"))).toBe("deny");
    expect(decision(await write(join(skill, "LOCKED")))).toBe("deny");
    expect(decision(await write(".claude/skills/other/SKILL.md"))).toBe("pass");
    expect(gate.activity()[1]).toMatchObject({ decision: "deny", why: `locked skill ${skill}` });
    gate.close();
  });
});
