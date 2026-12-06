import type { Router } from "express";
import { trustGate } from "./assistant-gate.ts";
import { recallForPrompt } from "./assistant-recall.ts";
import type { AssistantService } from "./assistant-service.ts";

/** The JSON Claude Code pipes to a hook command (only the fields handlers read are typed). */
export type AssistantHookInput = Record<string, unknown> & {
  hook_event_name?: string;
  tool_name?: string;
  tool_input?: unknown;
  prompt?: string;
  session_id?: string;
};

/** Returns the hook's JSON output; `{}` passes the call through unchanged. */
export type AssistantHookHandler = (input: AssistantHookInput, signal: AbortSignal) => unknown;

/** One line per event; later tickets (trust gate, memory recall) add theirs here. */
export const assistantHookHandlers = (
  service?: AssistantService,
): Partial<Record<string, AssistantHookHandler>> => ({
  PreToolUse: (input, signal) => trustGate().preToolUse(input, signal),
  UserPromptSubmit: (input) => (service ? recallForPrompt(service, input.prompt) : {}),
});

/** POST /hook/:event, mounted inside the owner-local assistant router. */
export function registerAssistantHookRoutes(
  router: Router,
  handlers: Partial<Record<string, AssistantHookHandler>> = assistantHookHandlers(),
) {
  router.post("/hook/:event", async (req, res) => {
    const handler = Object.hasOwn(handlers, req.params.event)
      ? handlers[req.params.event]
      : undefined;
    const input = (req.body && typeof req.body === "object" ? req.body : {}) as AssistantHookInput;
    // The trust gate long-polls for an approval; a hook that gives up cancels it.
    const controller = new AbortController();
    res.once("close", () => controller.abort());
    const out = handler ? ((await handler(input, controller.signal)) ?? {}) : {};
    if (!res.writableEnded && !controller.signal.aborted) res.json(out);
  });
}
