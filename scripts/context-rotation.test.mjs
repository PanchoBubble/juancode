import assert from "node:assert/strict";
import { test } from "node:test";
import { readTranscript, windows } from "./context-rotation.mjs";

const call = (id, cached, content = []) =>
  JSON.stringify({
    type: "assistant",
    message: {
      id,
      model: "m",
      content,
      usage: { input_tokens: 1, cache_read_input_tokens: cached, output_tokens: 2 },
    },
  });
const calls = (prefix, cached) => Array.from({ length: 20 }, (_, i) => call(prefix + i, cached));
const search = [{ type: "tool_use", name: "mcp__oracle__oracle_session_search" }];
const user = (content) => JSON.stringify({ type: "user", message: { content } });

test("splits a session at its compact, and recognizes a handoff successor", () => {
  const old = readTranscript([
    call("x", 900),
    JSON.stringify({
      type: "system",
      subtype: "compact_boundary",
      compactMetadata: { trigger: "manual" },
    }),
    user(
      "<command-name>/compact</command-name><command-args>use oracle_session_search</command-args>",
    ),
    ...calls("y", 100),
    call("y0", 100, search), // the same request again: not a second call
  ]);
  const next = readTranscript([
    user('You are taking over from the juancode session "T" (aaaaaaaa), which handed off'),
    call("z0", 50),
    ...calls("z", 50),
  ]);
  const rows = windows([old, next]);
  assert.deepEqual(
    rows.map((r) => [r.kind, r.first, r.cached, r.searched]),
    [
      ["juancode compact", 101, 2000, 1],
      ["handoff", 51, 1000, 0],
    ],
  );
});
