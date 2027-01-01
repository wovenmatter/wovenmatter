import type { JsonValue } from "@earendil-works/chord/json";
import { z } from "zod";
import { type FileAttachment, messageAttachments } from "./attachments.ts";
import { REASONING, SPEEDS } from "./config.ts";
import { MAX_EDITED_FACT_CHARS } from "./memory.ts";
import { MAX_CONTEXT_LENGTH } from "./message-context.ts";
import { type DisplayEntry, type MessageSender, REPORT_OUTCOMES } from "./transcript.ts";

const channelId = z.string().uuid();
const conversationId = z.number().int().nonnegative();
/** A Woven machine's identifier. */
const machineId = z.string().min(1).max(200);

/** A channel's main chat or one of its threads. */
export type ChannelConversation = { readonly id: number; readonly threadTitle?: string };

/** Who sent a message the server passes on: an agent session, or a timer or wake-up the channel set. */
const messageFrom = z.union([
  z.strictObject({ name: z.string().trim().min(1).max(200), sessionId: z.string().min(1).max(200) }),
  z.strictObject({ name: z.string().trim().min(1).max(200), source: z.enum(["timer", "wakeUp"]) }),
]);
const messageRouting = z.enum(["thread", "reply"]);
export type MessageRouting = z.infer<typeof messageRouting>;
const modelRefText = z.string().min(3).max(200);
const requestId = z.union([z.string().max(64), z.number().int()]);
const factText = z.string().min(1).max(MAX_EDITED_FACT_CHARS);

/** Client → server requests. Every request carries an `id` echoed in its result or error. */
export const requestSchema = z.discriminatedUnion("type", [
  z.object({ id: requestId, type: z.literal("channels.list") }),
  z.object({
    id: requestId,
    type: z.literal("channels.create"),
    name: z.string().min(1).max(80),
    /** The person's first channel: onboarding greets them with it. */
    first: z.boolean().optional(),
  }),
  // Moving a channel to another machine (the server's requests). `channels.suspend` stops it here
  // until `channels.resume`; `channels.export` writes it to `dir`, `channels.import` reads one so written,
  // and `channels.remove` drops it once it runs on the other machine.
  z.strictObject({ id: requestId, type: z.literal("channels.suspend"), channelId }),
  z.strictObject({ id: requestId, type: z.literal("channels.resume"), channelId }),
  z.strictObject({ id: requestId, type: z.literal("channels.export"), channelId, dir: z.string().min(1).max(4096) }),
  z.strictObject({ id: requestId, type: z.literal("channels.import"), dir: z.string().min(1).max(4096) }),
  z.strictObject({ id: requestId, type: z.literal("channels.remove"), channelId }),
  // The shared settings (`channels.settings`) changed in the library.
  z.strictObject({ id: requestId, type: z.literal("settings.changed"), settings: z.unknown() }),
  z.object({ id: requestId, type: z.literal("channels.delete"), channelId }),
  // User-only, from Settings → Channels → Deleted channels. Never exposed to agent tools.
  z.object({ id: requestId, type: z.literal("channels.listDeleted") }),
  z.object({ id: requestId, type: z.literal("channels.restore"), channelId }),
  // User-only "Delete permanently": a soft-deleted channel's data and files.
  // Live channels are refused. Never exposed to agent tools.
  z.strictObject({ id: requestId, type: z.literal("channels.purge"), channelId }),
  z.strictObject({
    id: requestId,
    type: z.literal("channels.rename"),
    channelId,
    name: z.string().min(1).max(80),
  }),
  // First-run onboarding: sign in to a provider, then (if the default profile's main model is
  // not available) pick that main model; the first channel then greets the user and helps with setup.
  z.strictObject({ id: requestId, type: z.literal("onboarding.status") }),
  z.strictObject({
    id: requestId,
    type: z.literal("onboarding.setMainModel"),
    model: modelRefText,
  }),
  // Model profiles (live, no restart).
  z.strictObject({ id: requestId, type: z.literal("profiles.list") }),
  z.strictObject({
    id: requestId,
    type: z.literal("profiles.save"),
    create: z.boolean().optional(),
    profile: z.strictObject({
      id: z.string().max(40),
      name: z.string().max(80),
      main: modelRefText,
      /** The main model's and fallbacks' reasoning level; omitted: unchanged (new: high). */
      reasoning: z.enum(REASONING).optional(),
      /**
       * The main model's and fallbacks' speed; omitted: unchanged, or standard when the main model
       * changes to one that doesn't offer it (new: standard).
       */
      speed: z.enum(SPEEDS).optional(),
      fallbacks: z.array(modelRefText).max(5).optional(),
      /** Memory extraction model; omitted or null: the active main model. */
      memoryModel: modelRefText.nullable().optional(),
      /** Memory extraction's reasoning level; omitted: unchanged (new: medium). */
      memoryReasoning: z.enum(REASONING).optional(),
      /** Model preferences. */
      guidance: z.string().max(4000).optional(),
      pool: z
        .array(z.strictObject({ model: modelRefText, useFor: z.string().max(500).optional() }))
        .max(50),
    }),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("profiles.delete"),
    profileId: z.string().max(40),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("profiles.setDefault"),
    profileId: z.string().max(40),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("channels.setProfile"),
    channelId: z.string(),
    profileId: z.string().max(40).nullable(),
  }),
  // A channel's memory (Settings → Channels → Memory), user-only. Facts are named by their current text;
  // each change pushes `memory.changed`. Results are the channel's facts after the change.
  z.strictObject({ id: requestId, type: z.literal("memory.list"), channelId }),
  z.strictObject({ id: requestId, type: z.literal("memory.add"), channelId, text: factText }),
  z.strictObject({
    id: requestId,
    type: z.literal("memory.update"),
    channelId,
    fact: factText,
    text: factText,
  }),
  z.strictObject({ id: requestId, type: z.literal("memory.delete"), channelId, fact: factText }),
  z.strictObject({ id: requestId, type: z.literal("account.notes") }),
  z.strictObject({
    id: requestId,
    type: z.literal("account.setNotes"),
    notes: z.string().max(8000),
  }),
  z.object({
    id: requestId,
    type: z.literal("conversation.open"),
    channelId,
    conversationId: conversationId.optional(),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("conversation.history"),
    channelId,
    /** The main chat when omitted. */
    conversationId: conversationId.optional(),
    beforeEntryId: z.number().int().positive(),
  }),
  z.object({
    id: requestId,
    type: z.literal("conversation.close"),
    channelId,
    conversationId,
    subscriptionId: requestId.optional(),
  }),
  // Stop the conversation's reply (the main chat when `conversationId` is omitted) and drop
  // its queued follow-ups. The partial reply stays, marked `stopped`.
  z.strictObject({
    id: requestId,
    type: z.literal("conversation.abort"),
    channelId,
    conversationId: conversationId.optional(),
  }),
  // The goal the person sets for the conversation (the main chat when `conversationId` is omitted), in
  // place of any earlier one; without `goal`, it is cleared.
  z.strictObject({
    id: requestId,
    type: z.literal("conversation.goal"),
    channelId,
    conversationId: conversationId.optional(),
    goal: z.string().trim().min(1).max(100_000).optional(),
    /** As a message's: the machine whose app the person set it from. */
    fromMachine: machineId.optional(),
  }),
  z.object({
    id: requestId,
    type: z.literal("message.send"),
    channelId,
    conversationId: conversationId.optional(),
    /** An explicit thread must exist; a reply falls back to the main chat. */
    routing: messageRouting.optional(),
    /** May be empty when the message is files alone. */
    text: z.string().max(100_000),
    /** Files the person attached, in the content store of the channel's machine. */
    attachments: messageAttachments.optional(),
    /**
     * The app's own name for the message, which its entry carries: the app shows it as waiting until that entry comes.
     * Sent again with the same name, a message that is there or still waits is not added again.
     */
    clientId: z.string().min(1).max(128).optional(),
    context: z.string().max(MAX_CONTEXT_LENGTH).optional(),
    /** The machine whose app the person sent it from: the reply's Woven browser calls use its window. */
    fromMachine: machineId.optional(),
    /** Set by the server: who sent this, when not the person. Saved with the message. */
    from: messageFrom.optional(),
    /**
     * Set by the server: the message is the report of the session `from` names, and what its turn came
     * to. Beside `from`, not in it, so a runtime of another release still takes the message.
     */
    report: z.enum(REPORT_OUTCOMES).optional(),
    /** Set by the server: an agent outside Woven Matter sent this, by what it is called. */
    outsideAgent: z.string().trim().min(1).max(200).optional(),
    /** Set by the server for a timer: a message that finds a turn running is not sent (`busy`), instead of steering it. */
    whenBusy: z.literal("reject").optional(),
    /** Set by the server: a retry with the same id is accepted without submitting again. */
    deliveryId: z.string().min(1).max(128).optional(),
    /** Set by the server for a timer: after this time, in epoch milliseconds, the message is not sent (`expired`). */
    expiresAt: z.number().int().optional(),
  }),
  // A channel on another machine messaged this one (`message_channel`), passed on by the servers.
  z.strictObject({
    id: requestId,
    type: z.literal("message.fromChannel"),
    channelId,
    text: z.string().min(1).max(100_000),
    conversationId: conversationId.optional(),
    routing: messageRouting,
    round: z.number().int().min(1).max(100),
    fromChannel: z.strictObject({ channelId, conversationId: conversationId.optional() }),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("thread.fork"),
    channelId,
    conversationId: conversationId.optional(),
    entryId: z.number().int().nonnegative(),
    // Strict: a fork takes no title (`thread.setTitle` names a thread).
  }),
  // A title the person gives a thread in Woven; it replaces the generated one.
  z.strictObject({
    id: requestId,
    type: z.literal("thread.setTitle"),
    channelId,
    conversationId,
    title: z.string().trim().min(1).max(200),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("thread.setPinned"),
    channelId,
    conversationId,
    pinned: z.boolean(),
  }),
  // Delete a thread at the source, stopping its turn first; the main chat is refused.
  z.strictObject({ id: requestId, type: z.literal("thread.delete"), channelId, conversationId }),
  z.object({
    id: requestId,
    type: z.literal("threads.list"),
    channelId,
    /** Search thread titles (every term must match). */
    query: z.string().max(200).optional(),
  }),
  // Read-only connection status: provider connections live in Woven settings.
  z.strictObject({ id: requestId, type: z.literal("settings.accounts") }),
  z.strictObject({ id: requestId, type: z.literal("models.catalog") }),
  z.strictObject({
    id: requestId,
    type: z.literal("models.setContextWindow"),
    model: modelRefText,
    contextWindow: z.number().int().positive(),
  }),
  // The server's `channels.wovenTools` changed: every channel asks for its Woven tools again (`tools.list`).
  z.strictObject({ id: requestId, type: z.literal("tools.refresh") }),
  // This machine's local model servers changed: the runtime reads them again (`localServers`).
  z.strictObject({ id: requestId, type: z.literal("localServers.changed") }),
  // Every channel's chats with a turn running now; `runs.changed` pushes follow.
  z.strictObject({ id: requestId, type: z.literal("runs.list") }),
  // What channels call the user ("" clears it).
  z.strictObject({ id: requestId, type: z.literal("user.get") }),
  z.strictObject({ id: requestId, type: z.literal("user.setName"), name: z.string().max(80) }),
]);

export type Request = z.infer<typeof requestSchema>;
export type RequestType = Request["type"];

export type ChannelSummary = {
  id: string;
  name: string;
  createdAt: string;
  /** Stopped while it moves to another machine. */
  moving?: true;
  /** The profile this channel runs (its own or the default). */
  profileId: string;
  profileName: string;
  /** Runs the default profile (no profile of its own). */
  defaultProfile: boolean;
  /** Set while the main model is out (fallback or paused), and briefly after it returns. */
  modelStatus?: ModelStatusSummary;
};

/** A limited main model: only what the provider said (kind, and reset when it gave one). */
export type ModelLimitSummary = {
  model: string;
  /** e.g. "ChatGPT account", "OpenRouter key". */
  account: string;
  kind: "five_hour" | "weekly" | "usage" | "credits";
  /** Epoch ms, only when the provider returned it. */
  resetsAt?: number;
  /** Epoch ms: when it is tried again (the reset, or a cooldown when unknown). */
  retryAt: number;
};
export type ModelStatusSummary = {
  kind: "fallback" | "paused" | "returned";
  /** Epoch ms of the change. */
  at: number;
  primary: string;
  active: string;
  limits: ModelLimitSummary[];
};

export type PoolModelSummary = { model: string; useFor: string };
export type ProfileSummary = {
  id: string;
  name: string;
  main: string;
  /** The main model's and fallbacks' reasoning level. */
  reasoning: string;
  /** The main model's and fallbacks' speed, on a machine whose sign-in offers it (absent: standard). */
  speed?: string;
  /** Ordered main-model fallbacks for usage limits (absent: none). */
  fallbacks?: string[];
  /** Memory extraction model (absent: the active main model). */
  memoryModel?: string;
  /** Memory extraction's reasoning level, on whichever model extracts. */
  memoryReasoning: string;
  /** Model preferences. */
  guidance?: string;
  pool: PoolModelSummary[];
  default?: boolean;
};
export type ProfilesList = { defaultId: string; profiles: ProfileSummary[] };

export type OnboardingStatus = {
  /** The default profile and its main model ("" until one is chosen). */
  profileId: string;
  mainModel: string;
  /** The main model belongs to a signed-in (or keyed) provider. */
  mainModelAvailable: boolean;
  /** Any model provider account is configured. */
  signedIn: boolean;
  /** Show onboarding: nothing is signed in, or the default main model is not available. */
  needed: boolean;
};
export type DeletedChannelSummary = ChannelSummary & { deletedAt: string };
export type ThreadSummary = {
  pinned?: true;
  conversationId: number;
  parentConversationId: number;
  forkedAt: number;
  /** Generated from the first message (empty until then); shown in the sidebar and header. */
  title?: string;
  createdAt: string;
};

/**
 * A channel's chats with a turn running: its main chat, and its own threads by conversation id,
 * ascending. Never its subagents or background work.
 */
export type ChannelRun = { channelId: string; main: boolean; threads: number[] };

/** One item of the running reply's checklist: only its words and how far it is, never the tool call behind it. */
export type PlanItem = { text: string; status: "pending" | "inProgress" | "completed" };

export type ConversationHistory = {
  /** Oldest first, without inherited messages. */
  entries: DisplayEntry[];
  /** Ask for entries strictly before this raw id. Absent at the start of the chat. */
  beforeEntryId?: number;
};

export type ConversationSnapshot = ConversationHistory & {
  subscriptionId?: string | number;
  channelId: string;
  conversationId: number;
  mainConversationId: number;
  /** The starting message, also included when it falls outside the recent history window. */
  threadOrigin?: DisplayEntry;
  running: boolean;
  /** Text of an assistant message still being generated when the conversation was opened. */
  streaming?: string;
  /** The running reply's checklist, when it has made one. */
  plan?: PlanItem[];
  /** The goal the conversation works toward, until it is met or cleared. */
  goal?: string;
  /** The messages queued behind the running reply, by the name their app gave them (`clientId`). */
  waiting: string[];
  /** How new that list is, against the `revision` in the answer to a `message.send`. */
  revision: number;
};

export type StreamEvent =
  | { kind: "run"; state: "start" | "end" }
  | { kind: "assistant_start"; text: string }
  | { kind: "delta"; text: string }
  | { kind: "entry"; entry: DisplayEntry }
  /** The running reply's checklist, whole each time; empty: none. A run's start and end clear it too. */
  | { kind: "plan"; plan: PlanItem[] }
  /** The conversation's goal was set, met or cleared: without `goal` it has none. */
  | { kind: "goal"; goal?: string }
  /**
   * The queued messages, whole each time. One that was taken by this `revision`, and is neither named here nor came
   * as an entry before this event, will not come.
   */
  | { kind: "waiting"; waiting: string[]; revision: number }
  | { kind: "error"; message: string };

/** Runtime → server messages on the one connection: replies, pushes and host requests. */
export type ServerMessage =
  | { type: "runtime.updating" }
  | { type: "result"; id: string | number; data: unknown }
  /** `notFound`: the thread asked for is gone, so asking again is no use. */
  | { type: "error"; id?: string | number; message: string; code?: "notFound" }
  | { type: "event"; channelId: string; conversationId: number; event: StreamEvent }
  /** An open conversation is no longer followed: the server ends it for its viewers, who open it again. */
  | { type: "conversation.closed"; channelId: string; conversationId: number }
  /** The channel list changed (a channel created one): clients refetch `channels.list`. */
  | { type: "channels.changed" }
  /** A channel's thread list changed (a title was generated): clients refetch `threads.list`. */
  | { type: "threads.changed"; channelId: string }
  /** A channel's memory changed (a user edit or an extraction): clients refetch `memory.list`. */
  | { type: "memory.changed"; channelId: string }
  /** The user's name changed: clients refetch `user.get`. */
  | { type: "user.changed" }
  /** A channel's chats with a turn running changed; `main: false, threads: []` when none is. */
  | ({ type: "runs.changed" } & ChannelRun)
  | HostRequest;

// --- Replies -------------------------------------------------------------------------------------

export type AccountStatus = {
  id: string;
  label: string;
  group: string;
  method: "oauth" | "api_key";
  configured: boolean;
};
export type AccountsSummary = {
  accounts: AccountStatus[];
  search: { provider: string; providers: AccountStatus[] };
};

/** USD per million tokens. */
export type PriceRates = { input: number; output: number; cacheRead: number; cacheWrite: number };
/**
 * A model's raw API price. `listed`: the catalog gives per-token prices. `zero`: the catalog lists
 * $0 for everything, which pi-ai also uses for models it has no price for. `unknown`: no entry.
 */
export type ModelPricing =
  | {
      status: "listed";
      rates: PriceRates;
      /** Higher rates once a request's input passes `inputTokensAbove` tokens. */
      tiers?: (PriceRates & { inputTokensAbove: number })[];
      source: string;
    }
  | { status: "zero"; source: string }
  | { status: "unknown" };
/** How the provider is reached. */
export type ModelAccess = {
  kind: "subscription" | "api_key" | "unknown";
  /** e.g. "ChatGPT subscription", "OpenRouter API key". */
  label: string;
};
export type ModelOption = {
  id: string;
  name: string;
  reasoning: boolean;
  contextWindow: number;
  /** The windows it can run with, when there is a choice (`models.setContextWindow`). */
  contextWindows?: number[];
  maxTokens?: number;
  input?: string[];
  unsupportedReasoning?: string[];
  /** The speeds it offers this machine's sign-in, standard first, when there is a choice. */
  speeds?: string[];
  pricing: ModelPricing;
  limit?: { kind: ModelLimitSummary["kind"]; label: string; account: string; resetsAt?: number };
};
export type ProviderModels = { id: string; name: string; access: ModelAccess; models: ModelOption[] };
export type ModelCatalog = { providers: ProviderModels[]; reasoningLevels: string[] };

/** What each request returns in its `result`. */
export type Replies = {
  "channels.list": { channels: ChannelSummary[] };
  "channels.create": { channel: ChannelSummary };
  "channels.suspend": { suspended: true };
  "channels.resume": { resumed: true };
  "channels.export": { exported: true };
  "channels.import": { channelId: string };
  "channels.remove": { removed: true };
  "settings.changed": { applied: boolean };
  "channels.delete": { deleted: boolean };
  "channels.listDeleted": { channels: DeletedChannelSummary[] };
  "channels.restore": { restored: boolean; channel?: ChannelSummary };
  "channels.purge": {
    purged: true;
    /** Tables of the channel's Pi Durable session that were dropped. */
    tables: number;
    /** Whether its files were removed (absent when channels have no tools). */
    environment?: { removed: boolean; error?: string };
  };
  "channels.rename": { channel: ChannelSummary };
  "onboarding.status": OnboardingStatus;
  "onboarding.setMainModel": { profile: ProfileSummary };
  "profiles.list": ProfilesList;
  "profiles.save": ProfilesList;
  "profiles.delete": ProfilesList;
  "profiles.setDefault": ProfilesList;
  "channels.setProfile": { channel: ChannelSummary };
  "memory.list": { facts: string[] };
  "memory.add": { facts: string[] };
  "memory.update": { facts: string[] };
  "memory.delete": { facts: string[] };
  "account.notes": { notes: string; updatedAt?: string };
  "account.setNotes": { saved: true };
  "conversation.open": ConversationSnapshot;
  "conversation.history": ConversationHistory;
  "conversation.close": { closed: boolean };
  "conversation.abort": { conversationId: number; stopped: true };
  "conversation.goal": { conversationId: number; goal?: string };
  /**
   * `acceptedAt`: when a message with a delivery id was added, in epoch milliseconds. `duplicate`: a retry of one
   * already accepted, then. For a message with a `clientId`, `revision` is that of the first list of queued messages that
   * can name it, and `entry` that of a repeated one which waits no more. `busy` and `expired`: not sent, as `whenBusy` and `expiresAt` asked. `notRunning`: a
   * timer's message is refused, as the channel does not run here now: it is stopped for a move, in the Trash or not
   * on this machine. `pending`: a timer's message sent before with the same id still waits.
   */
  "message.send":
    | { conversationId: number; submissionId: number; revision?: number; acceptedAt?: number }
    | { duplicate: true; entry?: number; revision?: number; acceptedAt?: number }
    | { busy: true }
    | { expired: true }
    | { notRunning: "moving" | "deleted" | "unknown" }
    | { pending: true };
  "message.fromChannel": { conversationId: number; name: string };
  "thread.fork": { thread: ThreadSummary };
  "thread.setTitle": { thread: ThreadSummary };
  "thread.setPinned": { thread: ThreadSummary };
  "thread.delete": { deleted: true };
  "threads.list": { threads: ThreadSummary[] };
  "settings.accounts": AccountsSummary;
  "models.catalog": ModelCatalog;
  "models.setContextWindow": { saved: true };
  "tools.refresh": { refreshing: true };
  "localServers.changed": { refreshing: true };
  /** Only the channels with something running. */
  "runs.list": { runs: ChannelRun[] };
  "user.get": { name: string };
  "user.setName": { name: string };
};

// --- The host interface: runtime → server, on the same connection --------------------------------

/**
 * A provider credential as the server gives it to Pi Durable: an API key; a subscription's current
 * access token, borrowed from the harness that owns the sign-in (Codex for ChatGPT, Grok Build for
 * Grok), which alone renews it, so it comes without a refresh token; or `native`: Claude Code's own
 * sign-in on this machine, used with its default configuration.
 */
export type HostCredential =
  | { type: "apiKey"; key: string }
  | { type: "oauth"; access: string; expires: number; accountId?: string; email?: string }
  | { type: "native" };

export type SearchProviderId = "exa" | "brave" | "firecrawl";

/** One local model server, as the server describes it (`Secrets.piLocalServers`). */
export type LocalServerSettings = {
  id: string;
  url: string;
  models: string[];
  /** Only the models with a limit set or reported. */
  contextWindows: Record<string, number>;
  maxOutputTokens: Record<string, number>;
  names: Record<string, string>;
  reasoning: Record<
    string,
    { efforts: string[]; defaultEffort?: string; defaultEnabled?: boolean; mandatory?: boolean }
  >;
};

export type MirrorConversation = {
  conversationId: number;
  kind: "main" | "thread";
  parentConversationId?: number;
  title?: string;
  pinned?: boolean;
  /** ISO 8601. */
  createdAt: string;
};

/** A visual reply a channel published with `render_html` (not a note or app); its HTML is in the server's content store. */
export type VisualReply = { title: string; height: number; width?: number; digest: string; size: number };

/** A session a channel started with `start_session`: the notice the server saves in a chat for one (its `Notice`), kept as it is. */
export type StartedSession = { kind: string; text: string; subagents: { sessionID: string; [detail: string]: JsonValue }[] };

export type MirrorItem = {
  /** Stable forever, unique within the channel: `<entryId>` or `<entryId>.<n>`. */
  key: string;
  conversationId: number;
  /** Epoch ms. */
  createdAt: number;
  kind: "user" | "assistant" | "thinking" | "tool" | "visualReply" | "session" | "error" | "stopped" | "ended";
  /** user, assistant, thinking (the model's reasoning, as sessions save it), error. */
  text?: string;
  tool?: { name: string; input: string; output?: string; failed: boolean };
  /** visualReply: shown in place of the `render_html` call that published it. */
  visualReply?: VisualReply;
  /** session: shown after the `start_session` call that started it. */
  session?: StartedSession;
  /** user: joined a turn that was already running. */
  steering?: true;
  /** user: who sent it, when not the person. */
  from?: MessageSender;
  /**
   * user: files the person attached; assistant: the file the channel handed back with `send_file`. In
   * the server's content store.
   */
  attachments?: FileAttachment[];
};

/** The goal's own line in its chat: it was met, or paused for doing nothing. Saved as a notice from the goal. */
export type MirrorGoalLine = Omit<MirrorItem, "kind"> & {
  kind: "goalMet" | "goalPaused";
  text: string;
  from: MessageSender;
};

/** One channel's conversations and the finished items above the server's checkpoint. */
export type MirrorChannel = {
  channel: {
    id: string;
    name: string;
    deleted: boolean;
    /** ISO 8601. */
    createdAt: string;
  };
  /** The main chat and every thread (subagents are never mirrored). */
  conversations: MirrorConversation[];
  /**
   * Every thread deleted so far, and when (Unix ms): the server deletes the copy it has of any.
   * Left out once this connection's server has them.
   */
  deletedThreads?: { conversationId: number; deletedAt: number }[];
  /** Sorted by entry, then n. At most 200. */
  items: (MirrorItem | MirrorGoalLine)[];
  /** Entries through this id are covered. */
  upTo: number;
};

/** The server's checkpoints: what it already holds of each channel. */
export type MirrorCheckpoints = { channels: Record<string, number> };

type Empty = Record<string, never>;

/** Each host method's params and the `data` of its reply. */
export type HostMethods = {
  credentials: {
    params: { provider: string };
    /** `searchProvider` only for `provider: "web-search"`. */
    data: { credential: HostCredential | null; searchProvider?: SearchProviderId };
  };
  /**
   * This machine's local model servers (Settings → Subscriptions & API Keys → Local model servers),
   * as Pi Durable gets them: each `local-server-<uuid>` with its URL, its models, their names, the
   * context window and output limit set or reported for each, and the reasoning each reported. Their
   * keys come through `credentials`, under each server's id. Asked on every connection and on
   * `localServers.changed`.
   */
  localServers: { params: Empty; data: { servers: LocalServerSettings[] } };
  /**
   * The Woven tools the channel may use (the groups it may not are left out) and their instructions,
   * when it may use them; asked on every connection and on `tools.refresh`.
   */
  "tools.list": {
    params: { channelId: string };
    data:
      | { allowed: false }
      | {
          allowed: true;
          tools: {
            name: string;
            description: string;
            inputSchema: Record<string, unknown>;
            /** The JSON Schema of each success's `structuredContent`, always an object. */
            outputSchema?: Record<string, unknown>;
            annotations?: { readOnlyHint?: boolean };
            /** `wovenImages`: its results can hold images beside its value. */
            _meta?: { wovenImages?: boolean };
          }[];
          instructions: string;
        };
  };
  /** One Woven tool call, carried out by the server (which checks access again). */
  "tools.call": {
    params: {
      channelId: string;
      name: string;
      arguments: Record<string, unknown>;
      /** The chat the call is made from. */
      conversation: ChannelConversation;
      /** The turn of the chat it came in, as `turn.ended` names it: its first entry, so a later turn's is higher. */
      turn?: number;
      /** `send_file`: the file at `path` in the channel's files, as the runtime read it (base64). */
      file?: { path: string; data: string };
      /** The machine whose app the person sent the message this turn answers from. */
      fromMachine?: string;
    };
    data: {
      /** A success's value as JSON text first, then any images; a failure's text. */
      content: ({ type: "text"; text: string } | { type: "image"; data: string; mimeType: string })[];
      isError: boolean;
      /** A success's value, which the tool's `outputSchema` describes; none on a failure. */
      structuredContent?: Record<string, unknown>;
      /**
       * What the channel is not shown: the visual reply `render_html` published, the session `start_session`
       * started, and the file `send_file` handed back with its caption.
       */
      _meta?: { wovenVisualReply?: VisualReply; wovenSession?: StartedSession; wovenAttachment?: FileAttachment; wovenCaption?: string };
    };
  };
  /**
   * Whether a session the conversation started, whose result wakes it, still owes it that report: its goal
   * waits for it.
   */
  "sessions.owed": { params: { channelId: string; conversationId: number }; data: { owed: boolean } };
  /**
   * A chat's turn is over: said once for each turn, however it ended, before the chat's next turn can
   * call a tool. Without `turn`, the channel's harness closed, and every turn it ran with it.
   */
  "turn.ended": {
    params: { channelId: string; turn?: { conversationId: number; id: number } };
    data: Empty;
  };
  /**
   * The MCP gateway's servers every channel gets, each with its tools as the server lists them (MCP's
   * `tools/list` shape); a server that doesn't answer is left out. Asked on every connection and on
   * `tools.refresh`.
   */
  /** `incomplete`: a server didn't answer in time and was left out; ask again later. */
  "gateway.list": { params: Empty; data: { servers: { server: string; tools: GatewayTool[] }[]; incomplete?: boolean } };
  /** One tool call to a gateway server, relayed by the server; MCP's `tools/call` result. */
  "gateway.call": {
    params: { server: string; name: string; arguments: Record<string, unknown> };
    data: {
      content: (
        | { type: "text"; text: string }
        | { type: "image"; data: string; mimeType: string }
        | { type: string; [key: string]: unknown }
      )[];
      isError?: boolean;
      structuredContent?: Record<string, unknown>;
    };
  };
  /**
   * The file the server keeps content in, by its digest (a file attached to a message),
   * fetched from another machine first when this one lacks it.
   */
  "content.file": { params: { digest: string }; data: { path: string } };
  "mirror.checkpoints": { params: Empty; data: MirrorCheckpoints };
  "mirror.channel": { params: MirrorChannel; data: Empty };
  "mirror.purge": { params: { channelId: string }; data: Empty };
  /** Saves the shared settings (`channels.settings`) in the library, for every machine's channels. */
  /**
   * Saves the shared settings, only while the library still holds `replacing` (null: none). Replies with
   * what it holds then: `settings` when they were saved, else what another machine saved meanwhile.
   */
  "settings.write": { params: { settings: unknown; replacing: unknown }; data: { settings: unknown } };
  /** Earlier sidebar groups and order, kept in the library unless it has its own already. */
  "layout.carry": { params: CarriedLayout; data: Empty };
  /** The person's live channels on every machine. */
  "channels.list": { params: Empty; data: { channels: ChannelListing[] } };
  /** A request for a channel on another machine, run there through the servers. */
  "channels.call": { params: { request: Record<string, unknown> }; data: unknown };
  /**
   * A title for a thread from its first message, made the way Woven Matter titles every chat
   * (Settings → General); none when titles are off or none could be made.
   */
  "titles.generate": { params: { text: string }; data: { title?: string } };
};

/** A channel as every machine lists it. */
export type ChannelListing = { id: string; name: string; machine: string; here: boolean };

/** The sidebar layout earlier releases kept here (`channels.layout` in the library). */
export type CarriedLayout = {
  groups: { id: string; name: string }[];
  order: string[];
  groupOf: Record<string, string>;
};
export type HostMethod = keyof HostMethods;

/** One tool of a gateway server, as MCP's `tools/list` describes it. */
export type GatewayTool = {
  name: string;
  description?: string;
  inputSchema?: Record<string, unknown>;
  annotations?: { readOnlyHint?: boolean };
};

export type HostRequest = {
  [M in HostMethod]: { type: "host"; id: string; method: M; params: HostMethods[M]["params"] };
}[HostMethod];

export type HostReply =
  | { type: "host.result"; id: string; data: unknown }
  | { type: "host.error"; id: string; message: string };
