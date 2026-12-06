import type { Router } from "express";

/** The JSON Claude Code pipes to a hook command (only the fields handlers read are typed). */
export type AssistantHookInput = Record<string, unknown> & {
  hook_event_name?: string;
  tool_name?: string;
  tool_input?: unknown;
  prompt?: string;
  session_id?: string;
};

/** Returns the hook's JSON output; `{}` passes the call through unchanged. */
export type AssistantHookHandler = (input: AssistantHookInput) => unknown;

/** One line per event; later tickets (trust gate, memory recall) add theirs here. */
export const assistantHookHandlers: Partial<Record<string, AssistantHookHandler>> = {};

/** POST /hook/:event, mounted inside the owner-local assistant router. */
export function registerAssistantHookRoutes(
  router: Router,
  handlers: Partial<Record<string, AssistantHookHandler>> = assistantHookHandlers,
) {
  router.post("/hook/:event", async (req, res) => {
    const handler = Object.hasOwn(handlers, req.params.event)
      ? handlers[req.params.event]
      : undefined;
    const input = (req.body && typeof req.body === "object" ? req.body : {}) as AssistantHookInput;
    res.json(handler ? ((await handler(input)) ?? {}) : {});
  });
}
