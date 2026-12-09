import { describe, expect, it } from "vitest";
import { expandTicketIds } from "./ticket-titles.ts";

describe("expandTicketIds", () => {
  const titles = new Map([["juancode-abc", "Cleanup of sessions"]]);
  it("names known ids once and leaves unknown or already-named ids alone", () => {
    expect(expandTicketIds("juancode-abc done; juancode-zzz open.", titles)).toBe(
      "juancode-abc (Cleanup of sessions) done; juancode-zzz open.",
    );
    expect(expandTicketIds("juancode-abc (mine).", titles)).toBe("juancode-abc (mine).");
  });
});
