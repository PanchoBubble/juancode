import { randomUUID } from "node:crypto";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AssistantService } from "./assistant-service.ts";
import { fail, ok } from "./tool-result.ts";

const OPEN = ["proposed", "accepted", "snoozed", "dispatched"];

/** The Today board's open cards, minimized: no source text or evidence bodies. */
export function todayItems(service: AssistantService) {
  return service
    .snapshot()
    .items.filter((i) => OPEN.includes(i.state))
    .map(({ id, kind, state, whyNow, dueAt }) => ({ id, kind, state, whyNow, dueAt }));
}

/** Done through the same item mutation the Mac and phone use. Agents get Done only. */
export async function todayItemDone(service: AssistantService, itemId: string) {
  const item = service.snapshot().items.find((i) => i.id === itemId);
  if (!item) throw new Error(`No Today item ${itemId}`);
  if (!OPEN.includes(item.state)) return `Already ${item.state}; unchanged`;
  await service.mutate({ version: 1, key: randomUUID(), type: "item", itemId, action: "done" });
  return "Marked done";
}

export function registerTodayTools(server: McpServer, service: AssistantService): void {
  server.registerTool(
    "today_items",
    {
      title: "Today's open cards",
      description:
        "List the open cards on the user's Today board (id, kind, state, whyNow, dueAt). Use an id with today_item_done once you have finished that task.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    async () => ok(JSON.stringify(todayItems(service))),
  );
  server.registerTool(
    "today_item_done",
    {
      title: "Mark a Today card done",
      description:
        "Move one Today card to Done after you have actually finished the work it describes. Only marks done; never dismisses or snoozes.",
      inputSchema: { itemId: z.string().min(1).max(128) },
    },
    async ({ itemId }) => {
      try {
        return ok(await todayItemDone(service, itemId));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );
}
