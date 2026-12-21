// Shared labels for the composer, task editor, agent settings and usage.
export const runtimes = [
  ['piDurable', 'Pi Durable'], ['codex', 'Codex'], ['claudeCode', 'Claude Code'],
  ['grokBuild', 'Grok Build'], ['openCode', 'OpenCode']
]
export const runtimeNames = { ...Object.fromEntries(runtimes), standIn: 'Stand-in' }
export const toolGroups = [
  ['notes', 'Notes'], ['history', 'Conversation history'], ['sessions', 'Session management'],
  ['timers', 'Timers'], ['scheduledTasks', 'Scheduled tasks'], ['library', 'Library'],
  ['browser', 'Browser Use'], ['computer', 'Computer Use']
]
export const standardTools = toolGroups.map(([key]) => key).filter(key => key !== 'computer')
