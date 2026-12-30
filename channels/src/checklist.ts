import { defineExtension, defineTool, type EntryRecord } from "@earendil-works/pi-durable";
import { Type } from "typebox";
// Shared with Pi Durable, which ships beside the runtime (`<Resources>/default-agent`), as it sits beside it here.
import { type ChecklistItem, checklistOf, checklistTool } from "../../default-agent/src/checklist.mjs";
import type { PlanItem } from "./protocol.ts";

/** Pi Durable's checklist. A channel mostly chats, so it is also told when not to make one. */
export const Checklist = defineExtension({
  name: "channel-checklist",
  tools: [
    defineTool({
      ...checklistTool,
      description: `${checklistTool.description} Make one only for longer work with several distinct steps, never for conversation, a question or a small request. The user sees its progress above the message box while you work, so do not repeat it in your messages.`,
      parameters: Type.Unsafe<{ todos: ChecklistItem[] }>(checklistTool.parameters),
    }),
  ],
});

const STATUS = { pending: "pending", in_progress: "inProgress", completed: "completed" } as const;

/** The plan an entry set with the checklist tool: empty when it cleared it, undefined when it set none. */
export function entryPlan(entry: EntryRecord): PlanItem[] | undefined {
  const checklist = entry.model?.map(checklistOf).findLast((found) => found !== undefined);
  return checklist?.map((item) => ({ text: item.content, status: STATUS[item.status] }));
}
