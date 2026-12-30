// Types of checklist.mjs for the channels runtime (channels/src/checklist.ts), which imports it.
// No package is imported here: each runtime checks it against its own SDK.

export type ChecklistItem = { id: string; content: string; status: "pending" | "in_progress" | "completed" };

export declare const checklistName: "update_checklist";
export declare const checklistTool: {
  name: typeof checklistName;
  description: string;
  parameters: Record<string, unknown>;
  replay: "safe";
  execute(args: { todos: ChecklistItem[] }): Promise<{
    output: { type: "text"; text: string }[];
    details: { checklist: ChecklistItem[] };
  }>;
};
export declare function checklistOf(message: { readonly role: string }): ChecklistItem[] | undefined;
