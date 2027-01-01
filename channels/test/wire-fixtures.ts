// One example of each shape the UI decodes, typed against protocol.ts so tsc breaks when they
// drift. Run `node test/wire-fixtures.ts` to write test/fixtures/wire.json, which the server's
// Swift test decodes with its copies of these types; wire.test.ts fails when the committed file
// differs from what this writes. Every optional field is filled in at least one example.
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import type { DisplayEntry } from "../src/transcript.ts";
import type {
  AccountsSummary,
  ChannelSummary,
  ConversationSnapshot,
  DeletedChannelSummary,
  HostMethod,
  HostMethods,
  HostReply,
  HostRequest,
  ModelCatalog,
  OnboardingStatus,
  ProfileSummary,
  ProfilesList,
  Replies,
  RequestType,
  ServerMessage,
  StreamEvent,
  ThreadSummary,
} from "../src/protocol.ts";

export const FIXTURES = fileURLToPath(new URL("./fixtures/wire.json", import.meta.url));

const ADA = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
const FIRST = "0b9e1c2d-3f4a-4b5c-8d6e-7f8091a2b3c4";
const MAX = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d";
const AT = "2026-11-19T09:30:00.000Z";
const MS = 1_795_080_600_000;

const channel = {
  id: ADA,
  name: "Ada",
  createdAt: AT,
  profileId: "default",
  profileName: "Default",
  defaultProfile: true,
  modelStatus: {
    kind: "fallback",
    at: MS,
    primary: "openai-codex/gpt-6-sol",
    active: "anthropic/claude-opus-5",
    limits: [
      {
        model: "openai-codex/gpt-6-sol",
        account: "ChatGPT account",
        kind: "five_hour",
        resetsAt: MS + 3_600_000,
        retryAt: MS + 3_600_000,
      },
    ],
  },
} satisfies ChannelSummary;

const first = {
  id: FIRST,
  name: "Channel",
  createdAt: AT,
  profileId: "default",
  profileName: "Default",
  defaultProfile: true,
} satisfies ChannelSummary;

const deleted = { ...channel, id: MAX, name: "Max", deletedAt: AT } satisfies DeletedChannelSummary;

const thread = {
  pinned: true,
  conversationId: 4,
  parentConversationId: 1,
  forkedAt: 12,
  title: "Build failures",
  createdAt: AT,
} satisfies ThreadSummary;

const userEntry = {
  id: 12, conversationId: 1, role: "user", text: "Why does the build fail?", createdAt: MS, clientId: "m-1",
} satisfies DisplayEntry;
const failedEntry = {
  id: 13,
  conversationId: 4,
  role: "assistant",
  text: "Partial answer",
  createdAt: MS + 1_000,
  error: "openai-codex/gpt-6-sol hit its 5-hour usage limit.",
  issue: "limit",
  stopped: true,
  visualReplies: [{ title: "Build times", height: 320, digest: "c".repeat(64), size: 2048 }],
  sessions: [{
    kind: "subagentStarted", text: "Started “Fix the build”.",
    subagents: [{ sessionID: "s-7", started: { runtime: "codex", model: "gpt-6-sol", modelName: "GPT-6 Sol" }, permission: "full" }],
  }],
} satisfies DisplayEntry;

const snapshot = {
  subscriptionId: "s-1",
  channelId: ADA,
  conversationId: 4,
  mainConversationId: 1,
  threadOrigin: userEntry,
  entries: [failedEntry, {
    id: 14, conversationId: 4, role: "assistant", text: "Checking again.", createdAt: MS + 2_000, commentary: true,
  }, {
    id: 15, conversationId: 4, role: "user", text: "Check iOS too.", createdAt: MS + 3_000, steering: true,
    from: { name: "Fix the build", sessionId: "s-7", source: "subagent", outcome: "finished" },
  }, {
    id: 16, conversationId: 4, role: "user", text: `[Message from channel "Max" (id ${MAX}) in its main chat (conversation 1)]\nDone.`,
    createdAt: MS + 4_000, from: { name: "Max", channelId: MAX, conversationId: 1 },
  }, {
    id: 17, conversationId: 4, role: "user", text: "Check the build again.", createdAt: MS + 5_000,
    from: { name: "Build check", source: "timer" },
  }, {
    id: 18, conversationId: 4, role: "user", text: "Continue toward the goal.", createdAt: MS + 6_000,
    from: { name: "Goal", source: "goal" },
  }, {
    id: 19, conversationId: 4, role: "assistant", text: "Goal met: The build passes.", createdAt: MS + 7_000, notice: true,
  }],
  running: true,
  streaming: "Looking at the log",
  plan: [
    { text: "Read the log", status: "completed" },
    { text: "Fix the test", status: "inProgress" },
    { text: "Run the build", status: "pending" },
  ],
  goal: "Get the build to pass.",
  waiting: ["m-2"],
  revision: 7,
} satisfies ConversationSnapshot;

const profile = {
  id: "default",
  name: "Default",
  main: "openai-codex/gpt-6-sol",
  reasoning: "high",
  speed: "fast",
  fallbacks: ["anthropic/claude-opus-5"],
  memoryModel: "openai/gpt-6-mini",
  memoryReasoning: "medium",
  guidance: "Prefer the cheaper model for research.",
  pool: [{ model: "openrouter/qwen-4", useFor: "bulk summaries" }],
  default: true,
} satisfies ProfileSummary;

const profiles = { defaultId: "default", profiles: [profile] } satisfies ProfilesList;

const onboarding = {
  profileId: "default",
  mainModel: "openai-codex/gpt-6-sol",
  mainModelAvailable: true,
  signedIn: true,
  needed: false,
} satisfies OnboardingStatus;

const catalog = {
  providers: [
    {
      id: "openai-codex",
      name: "OpenAI (ChatGPT)",
      access: { kind: "subscription", label: "ChatGPT subscription" },
      models: [
        {
          id: "gpt-6-sol",
          name: "GPT-6 Sol",
          reasoning: true,
          contextWindow: 400_000,
          contextWindows: [400_000, 1_000_000],
          maxTokens: 128_000,
          input: ["text", "image"],
          unsupportedReasoning: ["minimal"],
          speeds: ["standard", "fast", "ultrafast"],
          pricing: {
            status: "listed",
            rates: { input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 0 },
            tiers: [{ input: 2.5, output: 20, cacheRead: 0.25, cacheWrite: 0, inputTokensAbove: 272_000 }],
            source: "pi-ai catalog",
          },
          limit: { kind: "five_hour", label: "5-hour limit", account: "ChatGPT account", resetsAt: MS },
        },
        {
          id: "gpt-6-mini",
          name: "GPT-6 Mini",
          reasoning: false,
          contextWindow: 200_000,
          pricing: { status: "zero", source: "pi-ai catalog" },
        },
        { id: "codex-x", name: "Codex X", reasoning: true, contextWindow: 200_000, pricing: { status: "unknown" } },
      ],
    },
    {
      id: "local-server-0190a000-0000-7000-8000-000000000001",
      name: "127.0.0.1:10100",
      access: { kind: "api_key", label: "Local model server" },
      models: [
        // A local model whose window was neither set nor reported.
        { id: "hf:magnitudedev/Qwen4-35B-A3B-GGUF", name: "Qwen4 35B-A3B", reasoning: false, contextWindow: 0, input: ["text"], pricing: { status: "zero", source: "pi-ai catalog" } },
      ],
    },
  ],
  reasoningLevels: ["minimal", "low", "medium", "high", "xhigh", "max"],
} satisfies ModelCatalog;

const accounts = {
  accounts: [{ id: "openai-codex", label: "OpenAI · ChatGPT subscription", group: "OpenAI", method: "oauth", configured: true }],
  search: { provider: "exa", providers: [{ id: "exa", label: "Exa", group: "Search", method: "api_key", configured: false }] },
} satisfies AccountsSummary;

const event = (stream: StreamEvent) => ({ type: "event", channelId: ADA, conversationId: 4, event: stream }) satisfies ServerMessage;

const pushes = {
  "message.event.run": event({ kind: "run", state: "start" }),
  "message.event.assistant_start": event({ kind: "assistant_start", text: "Looking" }),
  "message.event.delta": event({ kind: "delta", text: " at the log" }),
  "message.event.entry": event({ kind: "entry", entry: failedEntry }),
  "message.event.waiting": event({ kind: "waiting", waiting: ["m-2"], revision: 7 }),
  "message.event.plan": event({ kind: "plan", plan: snapshot.plan }),
  "message.event.goal": event({ kind: "goal", goal: "Get the build to pass." }),
  "message.event.goal.cleared": event({ kind: "goal" }),
  "message.event.error": event({ kind: "error", message: "retrying: overloaded" }),
  "message.channels.changed": { type: "channels.changed" },
  "message.threads.changed": { type: "threads.changed", channelId: ADA },
  "message.memory.changed": { type: "memory.changed", channelId: ADA },
  "message.user.changed": { type: "user.changed" },
  "message.runs.changed": { type: "runs.changed", channelId: ADA, main: true, threads: [4, 9] },
} satisfies Record<string, ServerMessage>;

const replies = {
  "channels.list": { channels: [first, channel] },
  "channels.create": { channel },
  "channels.delete": { deleted: true },
  "channels.listDeleted": { channels: [deleted] },
  "channels.restore": { restored: true, channel },
  "channels.purge": { purged: true, tables: 9, environment: { removed: false, error: "permission denied" } },
  "channels.rename": { channel },
  "channels.suspend": { suspended: true },
  "channels.resume": { resumed: true },
  "channels.export": { exported: true },
  "channels.import": { channelId: ADA },
  "channels.remove": { removed: true },
  "settings.changed": { applied: true },
  "onboarding.status": onboarding,
  "onboarding.setMainModel": { profile },
  "profiles.list": profiles,
  "profiles.save": profiles,
  "profiles.delete": profiles,
  "profiles.setDefault": profiles,
  "channels.setProfile": { channel },
  "memory.list": { facts: ["Prefers short answers."] },
  "memory.add": { facts: ["Prefers short answers."] },
  "memory.update": { facts: ["Prefers short answers."] },
  "memory.delete": { facts: [] },
  "account.notes": { notes: "ChatGPT Pro; keep API spend under $20 a month.", updatedAt: AT },
  "account.setNotes": { saved: true },
  "conversation.open": { ...snapshot, beforeEntryId: 13 },
  "conversation.history": { entries: [userEntry], beforeEntryId: 12 },
  "conversation.close": { closed: true },
  "conversation.abort": { conversationId: 1, stopped: true },
  "conversation.goal": { conversationId: 1, goal: "Get the build to pass." },
  "message.send": { conversationId: 4, submissionId: 31 },
  "message.fromChannel": { conversationId: 1, name: "Ada" },
  "thread.fork": { thread },
  "thread.setTitle": { thread },
  "thread.setPinned": { thread },
  "thread.delete": { deleted: true },
  "threads.list": { threads: [thread] },
  "settings.accounts": accounts,
  "models.catalog": catalog,
  "models.setContextWindow": { saved: true },
  "tools.refresh": { refreshing: true },
  "localServers.changed": { refreshing: true },
  "runs.list": { runs: [{ channelId: ADA, main: false, threads: [4] }] },
  "user.get": { name: "Sam" },
  "user.setName": { name: "Sam" },
} satisfies Replies;

/** The other variants of replies that have two. */
const replyVariants = {
  "reply.message.send.duplicate": { duplicate: true },
  "reply.message.send.again": { duplicate: true, entry: 12, revision: 7 },
} satisfies Record<string, Replies["message.send"]>;

const host = <M extends HostMethod>(method: M, params: HostMethods[M]["params"], data: HostMethods[M]["data"]) => ({
  [`host.${method}`]: { type: "host", id: `h-${method}`, method, params } as HostRequest,
  [`host.${method}.result`]: { type: "host.result", id: `h-${method}`, data } satisfies HostReply,
});

const hostCalls = {
  ...host("credentials", { provider: "web-search" }, { credential: { type: "apiKey", key: "exa-key" }, searchProvider: "exa" }),
  ...host(
    "localServers",
    {},
    {
      servers: [
        {
          id: "local-server-0190a000-0000-7000-8000-000000000001",
          url: "http://127.0.0.1:10100/inference/v1",
          models: ["qwen", "flash"],
          contextWindows: { qwen: 65_536 },
          maxOutputTokens: { qwen: 16_384 },
          names: { qwen: "Qwen4 35B-A3B", flash: "flash" },
          reasoning: { qwen: { efforts: ["none", "low", "high"], defaultEffort: "high", defaultEnabled: true, mandatory: false } },
        },
      ],
    },
  ),
  ...host("mirror.checkpoints", {}, { channels: { [ADA]: 12 } }),
  ...host(
    "mirror.channel",
    {
      channel: { id: ADA, name: "Ada", deleted: false, createdAt: AT },
      conversations: [
        { conversationId: 1, kind: "main", createdAt: AT },
        { conversationId: 4, kind: "thread", parentConversationId: 1, title: "Build failures", pinned: true, createdAt: AT },
      ],
      deletedThreads: [{ conversationId: 3, deletedAt: MS }],
      items: [
        { key: "13", conversationId: 4, createdAt: MS, kind: "user", text: "Why does the build fail?" },
        {
          key: "13.1",
          conversationId: 4,
          createdAt: MS,
          kind: "user",
          steering: true,
          text: "The tests pass now.",
          from: { name: "Fix the build", sessionId: "s-7" },
        },
        { key: "13.2", conversationId: 4, createdAt: MS, kind: "thinking", text: "The log names the failing test." },
        {
          key: "14",
          conversationId: 4,
          createdAt: MS,
          kind: "assistant",
          text: "Looking at the log.",
        },
        {
          key: "14.1",
          conversationId: 4,
          createdAt: MS,
          kind: "tool",
          tool: { name: "bash", input: '{"command":"npm test"}', output: "1 failing", failed: true },
        },
        { key: "15", conversationId: 4, createdAt: MS, kind: "error", text: "overloaded" },
        { key: "15.1", conversationId: 4, createdAt: MS, kind: "stopped" },
        {
          key: "16", conversationId: 4, createdAt: MS, kind: "goalMet", text: "Goal met: The build passes.",
          from: { name: "Goal", source: "goal" },
        },
      ],
      upTo: 15,
    },
    {},
  ),
  ...host("sessions.owed", { channelId: ADA, conversationId: 4 }, { owed: true }),
  ...host("mirror.purge", { channelId: MAX }, {}),
  ...host(
    "settings.write",
    { settings: { userName: "Sam", accountNotes: "" }, replacing: null },
    { settings: { userName: "Sam", accountNotes: "" } },
  ),
  ...host(
    "layout.carry",
    { groups: [{ id: "3c4d5e6f-7a8b-4c9d-8e0f-1a2b3c4d5e6f", name: "Research" }], order: [ADA, MAX], groupOf: { [ADA]: "3c4d5e6f-7a8b-4c9d-8e0f-1a2b3c4d5e6f" } },
    {},
  ),
  ...host("channels.list", {}, { channels: [{ id: ADA, name: "Ada", machine: "Studio", here: true }, { id: MAX, name: "Max", machine: "Laptop", here: false }] }),
  ...host("channels.call", { request: { type: "channels.rename", channelId: MAX, name: "Maxine" } }, { channel: { id: MAX, name: "Maxine" } }),
  ...host("titles.generate", { text: "Plan the move to Lisbon" }, { title: "Lisbon move plan" }),
  "host.error": { type: "host.error", id: "h-credentials", message: "No machine runs the channels." } satisfies HostReply,
};

/** Every fixture, keyed by shape name. */
export function wireFixtures(): Record<string, unknown> {
  return {
    ChannelSummary: channel,
    DeletedChannelSummary: deleted,
    ThreadSummary: thread,
    DisplayEntry: failedEntry,
    ConversationSnapshot: snapshot,
    ProfilesList: profiles,
    OnboardingStatus: onboarding,
    ModelCatalog: catalog,
    AccountsSummary: accounts,
    ...pushes,
    ...Object.fromEntries(
      (Object.entries(replies) as [RequestType, unknown][]).map(([type, value]) => [`reply.${type}`, value]),
    ),
    ...replyVariants,
    ...hostCalls,
  };
}

export const wireJSON = () => `${JSON.stringify(wireFixtures(), null, 2)}\n`;

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  writeFileSync(FIXTURES, wireJSON());
  console.log(`wrote ${FIXTURES}`);
}
