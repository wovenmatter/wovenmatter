// The work checklist, shown to the person as the plan's progress. Channels have the same tool
// (channels/src/checklist.ts), so no package is imported here: each runtime runs it on its own SDK.
export const checklistName = 'update_checklist';

export const checklistTool = {
  name: checklistName,
  description: 'Replace the checklist for the current task. Use stable IDs and report only actual progress; mark an item completed only after the work is done. Send every item on each update, or an empty list to clear it.',
  parameters: {
    type: 'object',
    properties: {
      todos: {
        type: 'array',
        items: {
          type: 'object',
          properties: {
            id: { type: 'string', minLength: 1 },
            content: { type: 'string', minLength: 1 },
            status: { enum: ['pending', 'in_progress', 'completed'] },
          },
          required: ['id', 'content', 'status'],
          additionalProperties: false,
        },
        maxItems: 64,
      },
    },
    required: ['todos'],
    additionalProperties: false,
  },
  replay: 'safe',
  execute: async ({ todos }) => {
    if (new Set(todos.map(item => item.id)).size !== todos.length) throw new Error('Checklist IDs must be unique.');
    return { output: [{ type: 'text', text: 'Checklist updated.' }], details: { checklist: todos } };
  },
};

// The checklist a transcript message set: a successful call's, empty when it cleared it.
export function checklistOf(message) {
  if (message.role !== 'toolResult' || message.toolName !== checklistName || message.isError) return undefined;
  return Array.isArray(message.details?.checklist) ? message.details.checklist : undefined;
}
