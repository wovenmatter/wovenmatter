import { z } from "zod";
import { type FileAttachment, messageAttachments } from "./attachments.ts";
import { REASONING } from "./config.ts";
import { MAX_EDITED_FACT_CHARS } from "./memory.ts";
import { MAX_CONTEXT_LENGTH } from "./message-context.ts";
import type { DisplayEntry } from "./transcript.ts";

const botId = z.string().uuid();
const conversationId = z.number().int().nonnegative();
/** A Woven machine's identifier. */
const machineId = z.string().min(1).max(200);

/** A bot's main chat or one of its threads. A Forum seat is neither. */
export type BotConversation = { readonly id: number; readonly threadTitle?: string };

const messageRouting = z.enum(["thread", "reply"]);
export type MessageRouting = z.infer<typeof messageRouting>;
const modelRefText = z.string().min(3).max(200);
const requestId = z.union([z.string().max(64), z.number().int()]);
const roomId = z.number().int().positive();
const postId = z.number().int().positive();
const factText = z.string().min(1).max(MAX_EDITED_FACT_CHARS);

/** Client → server requests. Every request carries an `id` echoed in its result or error. */
export const requestSchema = z.discriminatedUnion("type", [
  z.strictObject({ id: requestId, type: z.literal("groups.list") }),
  z.strictObject({
    id: requestId,
    type: z.literal("groups.create"),
    name: z.string().trim().min(1).max(80),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("groups.rename"),
    groupId: botId,
    name: z.string().trim().min(1).max(80),
  }),
  z.strictObject({ id: requestId, type: z.literal("groups.delete"), groupId: botId }),
  z.strictObject({
    id: requestId,
    type: z.literal("groups.reorder"),
    groupIds: z.array(botId).max(1000),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("bots.setGroup"),
    botId,
    groupId: botId.nullable(),
  }),
  z.object({ id: requestId, type: z.literal("bots.list") }),
  z.object({
    id: requestId,
    type: z.literal("bots.create"),
    name: z.string().min(1).max(80),
    managerId: botId.optional(),
  }),
  z.object({ id: requestId, type: z.literal("bots.delete"), botId }),
  // User-only, from Settings → Bots → Deleted bots. Never exposed to agent tools.
  z.object({ id: requestId, type: z.literal("bots.listDeleted") }),
  z.object({ id: requestId, type: z.literal("bots.restore"), botId }),
  // User-only "Delete permanently": a soft-deleted bot's data, container and workspace volume.
  // Live bots are refused. Never exposed to agent tools.
  z.strictObject({ id: requestId, type: z.literal("bots.purge"), botId }),
  z.strictObject({
    id: requestId,
    type: z.literal("bots.rename"),
    botId,
    name: z.string().min(1).max(80),
  }),
  // Every live bot exactly once, in the order the sidebar and Settings → Bots show.
  z.strictObject({
    id: requestId,
    type: z.literal("bots.reorder"),
    botIds: z.array(botId).max(1000),
  }),
  // Teams (sidebar and Settings → Bots). One level: a manager has no manager, and a bot manages
  // a team exactly while someone is on it.
  z.strictObject({
    id: requestId,
    type: z.literal("bots.setTeam"),
    botId,
    managerId: botId.nullable(),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("bots.replaceManager"),
    managerId: botId,
    newManagerId: botId,
  }),
  // The optional orchestrator (at most one, above every team). null clears it.
  z.strictObject({
    id: requestId,
    type: z.literal("bots.setOrchestrator"),
    botId: botId.nullable(),
  }),
  // First-run onboarding: sign in to a provider, then (if the default profile's main model is
  // not available) pick that main model; the first bot then greets the user and helps with setup.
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
    type: z.literal("bots.setProfile"),
    botId: z.string(),
    profileId: z.string().max(40).nullable(),
  }),
  // A bot's memory (Settings → Bots → Memory), user-only. Facts are named by their current text;
  // each change pushes `memory.changed`. Results are the bot's facts after the change.
  z.strictObject({ id: requestId, type: z.literal("memory.list"), botId }),
  z.strictObject({ id: requestId, type: z.literal("memory.add"), botId, text: factText }),
  z.strictObject({
    id: requestId,
    type: z.literal("memory.update"),
    botId,
    fact: factText,
    text: factText,
  }),
  z.strictObject({ id: requestId, type: z.literal("memory.delete"), botId, fact: factText }),
  z.strictObject({ id: requestId, type: z.literal("account.notes") }),
  z.strictObject({
    id: requestId,
    type: z.literal("account.setNotes"),
    notes: z.string().max(8000),
  }),
  z.object({
    id: requestId,
    type: z.literal("conversation.open"),
    botId,
    conversationId: conversationId.optional(),
  }),
  z.object({
    id: requestId,
    type: z.literal("conversation.close"),
    botId,
    conversationId,
    subscriptionId: requestId.optional(),
  }),
  // Stop the conversation's reply (the main channel when `conversationId` is omitted) and drop
  // its queued follow-ups. The partial reply stays, marked `stopped`.
  z.strictObject({
    id: requestId,
    type: z.literal("conversation.abort"),
    botId,
    conversationId: conversationId.optional(),
  }),
  z.object({
    id: requestId,
    type: z.literal("message.send"),
    botId,
    conversationId: conversationId.optional(),
    /** An explicit thread must exist; a reply falls back to the main channel. */
    routing: messageRouting.optional(),
    /** May be empty when the message is images alone. */
    text: z.string().max(100_000),
    /** Images the person attached, in the host server's content store. */
    attachments: messageAttachments.optional(),
    context: z.string().max(MAX_CONTEXT_LENGTH).optional(),
    /** The machine whose app the person sent it from: the reply's Woven browser calls use its window. */
    fromMachine: machineId.optional(),
    /** Set by the server: an agent session sent this (`message_bot`), saved as from it. */
    from: z
      .strictObject({ name: z.string().trim().min(1).max(200), sessionId: z.string().min(1).max(200) })
      .optional(),
    /** Set by the server: a retry with the same id is accepted without submitting again. */
    deliveryId: z.string().min(1).max(128).optional(),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("thread.fork"),
    botId,
    conversationId: conversationId.optional(),
    entryId: z.number().int().nonnegative(),
    // Strict: a fork takes no title (`thread.setTitle` names a thread).
  }),
  // A title the person gives a thread in Woven; it replaces the generated one.
  z.strictObject({
    id: requestId,
    type: z.literal("thread.setTitle"),
    botId,
    conversationId,
    title: z.string().trim().min(1).max(200),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("thread.setPinned"),
    botId,
    conversationId,
    pinned: z.boolean(),
  }),
  // Delete a thread at the source, stopping its turn first; the main channel is refused.
  z.strictObject({ id: requestId, type: z.literal("thread.delete"), botId, conversationId }),
  z.object({
    id: requestId,
    type: z.literal("threads.list"),
    botId,
    /** Search thread titles (every term must match). */
    query: z.string().max(200).optional(),
  }),
  // Read-only connection status: provider connections live in Woven settings.
  z.strictObject({ id: requestId, type: z.literal("settings.accounts") }),
  z.strictObject({ id: requestId, type: z.literal("models.catalog") }),
  z.strictObject({
    id: requestId,
    type: z.literal("models.setRoles"),
    titles: modelRefText.optional(),
    titlesReasoning: z.string().max(16).optional(),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("models.setContextWindow"),
    model: modelRefText,
    contextWindow: z.number().int().positive(),
  }),
  // A bot's container: state, idle status and restart list.
  z.strictObject({ id: requestId, type: z.literal("bots.environment"), botId }),
  // Recreate a bot's container from a clean image, keeping its storage.
  z.strictObject({ id: requestId, type: z.literal("bots.rebuild"), botId }),
  // Stop a bot's container now (it starts again on the next tool call).
  z.strictObject({ id: requestId, type: z.literal("bots.stop"), botId }),
  // Update bots in place (all, or the listed ones): stop running work, snapshot, update,
  // health-check, roll back on failure. Progress arrives as `runtime.update` pushes.
  z.strictObject({
    id: requestId,
    type: z.literal("runtime.update"),
    botIds: z.array(botId).max(1000).optional(),
  }),
  z.strictObject({ id: requestId, type: z.literal("runtime.status") }),
  // The server's `bots.wovenTools` changed: every bot asks for its Woven tools again (`tools.list`).
  z.strictObject({ id: requestId, type: z.literal("tools.refresh") }),
  // The Forum: one group chat of the user and every bot, with threads (`forum.ts`).
  z.strictObject({ id: requestId, type: z.literal("forum.get") }),
  z.strictObject({ id: requestId, type: z.literal("forum.open"), roomId: roomId.optional() }),
  // Stop the turns bots are running in one room, as a chat's Stop does (not Pause).
  z.strictObject({ id: requestId, type: z.literal("forum.abort"), roomId }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.close"),
    roomId,
    subscriptionId: requestId.optional(),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.posts"),
    roomId,
    before: postId,
    limit: z.number().int().min(1).max(200).optional(),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.post"),
    /** The Forum itself when omitted, otherwise a thread. */
    roomId: roomId.optional(),
    /** May be empty when the post is images alone. */
    text: z.string().max(100_000),
    /** Images the person attached, in the host server's content store. */
    attachments: messageAttachments.optional(),
    /** Bots the user asks for a reply. */
    mentions: z.array(botId).max(1000).optional(),
    /** Ask every bot in the room. */
    everyone: z.boolean().optional(),
    /** The person's open notes when they posted, for the bots in the room, as a chat message's. */
    context: z.string().max(MAX_CONTEXT_LENGTH).optional(),
    /** The machine whose app the person posted from: the replies' Woven browser calls use its window. */
    fromMachine: machineId.optional(),
    deliveryId: z.string().min(1).max(128).optional(),
  }),
  z.strictObject({ id: requestId, type: z.literal("forum.thread.create"), postId }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.thread.setTitle"),
    roomId,
    title: z.string().trim().min(1).max(200),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.thread.setPinned"),
    roomId,
    pinned: z.boolean(),
  }),
  // Delete a Forum thread with its posts, stopping its turns first; the Forum itself is refused.
  z.strictObject({ id: requestId, type: z.literal("forum.thread.delete"), roomId }),
  z.strictObject({ id: requestId, type: z.literal("forum.setPaused"), paused: z.boolean() }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.setBotActive"),
    botId,
    active: z.boolean(),
  }),
  z.strictObject({ id: requestId, type: z.literal("forum.schedules.list") }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.schedules.save"),
    schedule: z.strictObject({
      id: z.string().min(1).max(64).optional(),
      text: z.string().min(1).max(100_000),
      mentions: z.array(botId).max(1000).optional(),
      everyone: z.boolean().optional(),
      repeat: z.enum(["once", "daily", "weekdays", "weekly"]),
      /** `HH:MM` in `timeZone`, for a repeating post. */
      time: z.string().max(5).optional(),
      weekday: z.number().int().min(0).max(6).optional(),
      /** Epoch ms, for `once`. */
      at: z.number().int().positive().optional(),
      timeZone: z.string().min(1).max(64),
    }),
  }),
  z.strictObject({
    id: requestId,
    type: z.literal("forum.schedules.delete"),
    scheduleId: z.string().min(1).max(64),
  }),
  // Every bot's chats and Forum room with a turn running now; `runs.changed` and
  // `runs.forumChanged` pushes follow.
  z.strictObject({ id: requestId, type: z.literal("runs.list") }),
  // What bots call the user ("" clears it).
  z.strictObject({ id: requestId, type: z.literal("user.get") }),
  z.strictObject({ id: requestId, type: z.literal("user.setName"), name: z.string().max(80) }),
]);

export type Request = z.infer<typeof requestSchema>;
export type RequestType = Request["type"];

export type BotSummary = {
  id: string;
  name: string;
  createdAt: string;
  manager: boolean;
  managerId?: string;
  groupId?: string;
  /** The one optional orchestrator, above every team. */
  orchestrator: boolean;
  /** The profile this bot runs (its own or the default). */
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
export type DeletedBotSummary = BotSummary & { deletedAt: string };
export type ThreadSummary = {
  pinned?: true;
  conversationId: number;
  parentConversationId: number;
  forkedAt: number;
  /** Generated from the first message (empty until then); shown in the sidebar and header. */
  title?: string;
  createdAt: string;
};

/** One Forum post, in the Forum itself or in a thread. */
export type ForumPost = {
  /** Grows across every room; a post never changes its id or text. */
  id: number;
  roomId: number;
  author: "user" | "bot";
  botId?: string;
  /** The author's name when it posted ("" for a user without one). */
  name: string;
  text: string;
  /** Images the person attached to the post, or the file a bot handed back with `send_file`. */
  attachments?: FileAttachment[];
  /** A visual reply the bot published with `render_html` in this room; the post has no text then. */
  visualReply?: VisualReply;
  /** Bots the user asked for a reply. */
  mentions?: string[];
  /** Posted by the runtime at a time the user set. */
  scheduled?: true;
  /** A bot's final message, posted for it because it owed the user a reply. */
  auto?: true;
  createdAt: string;
  /** A Forum post's thread and how many posts it holds. */
  thread?: { roomId: number; replies: number };
  /** Mentioned bots that could not answer, and why. */
  unanswered?: { botId: string; name: string; reason: string; issue?: "signIn" | "limit" }[];
};

export type ForumThreadSummary = {
  roomId: number;
  parentPostId: number;
  /** Generated from the thread's first post (absent until then). */
  title?: string;
  /** The start of the thread's first post, or of the post it came from while it is empty. */
  preview: string;
  createdAt: string;
  pinned?: true;
  replies: number;
  /** Bots that hear the thread. */
  botIds: string[];
};

export type ForumState = {
  mainRoomId: number;
  paused: boolean;
  latestPostId: number;
  /** Every live bot and whether it is in the Forum. */
  bots: { botId: string; active: boolean }[];
  threads: ForumThreadSummary[];
};

export type ForumRoomSnapshot = {
  subscriptionId?: string | number;
  roomId: number;
  mainRoomId: number;
  /** A thread's starting post. */
  parent?: ForumPost;
  /** The newest posts, oldest first. */
  posts: ForumPost[];
  hasEarlier: boolean;
  /** Bots with a turn running in this room. */
  thinking: string[];
};

export type ForumScheduleSummary = {
  id: string;
  text: string;
  mentions?: string[];
  everyone?: true;
  repeat: "once" | "daily" | "weekdays" | "weekly";
  time?: string;
  weekday?: number;
  at?: number;
  timeZone: string;
  /** Epoch ms of the next post, when there is one. */
  nextAt?: number;
};

/**
 * A bot's chats with a turn running: its main channel, and its own threads by conversation id,
 * ascending. Never its Forum seats, subagents or background work.
 */
export type BotRun = { botId: string; main: boolean; threads: number[] };

export type ConversationSnapshot = {
  subscriptionId?: string | number;
  botId: string;
  conversationId: number;
  mainConversationId: number;
  /** The starting message, also included when it falls outside the recent history window. */
  threadOrigin?: DisplayEntry;
  /** Oldest first; inherited entries carry their parent's conversationId. */
  entries: DisplayEntry[];
  running: boolean;
  /** Text of an assistant message still being generated when the conversation was opened. */
  streaming?: string;
};

export type StreamEvent =
  | { kind: "run"; state: "start" | "end" }
  | { kind: "assistant_start"; text: string }
  | { kind: "delta"; text: string }
  | { kind: "entry"; entry: DisplayEntry }
  | { kind: "error"; message: string };

/** Runtime → server messages on the one connection: replies, pushes and host requests. */
export type ServerMessage =
  | { type: "runtime.updating" }
  | { type: "result"; id: string | number; data: unknown }
  | { type: "error"; id?: string | number; message: string }
  | { type: "event"; botId: string; conversationId: number; event: StreamEvent }
  /** The bot list changed (a bot created one, a team changed): clients refetch `bots.list`. */
  | { type: "bots.changed" }
  | { type: "groups.changed" }
  /** A bot's thread list changed (a title was generated): clients refetch `threads.list`. */
  | { type: "threads.changed"; botId: string }
  /** A bot's memory changed (a user edit or an extraction): clients refetch `memory.list`. */
  | { type: "memory.changed"; botId: string }
  /** A Forum post is new, or changed (a thread's reply count, an `unanswered` note). */
  | { type: "forum.post"; post: ForumPost }
  /** The bots with a turn running in a Forum room changed. */
  | { type: "forum.thinking"; roomId: number; botIds: string[] }
  /** What `forum.get` returns changed: clients refetch it. */
  | { type: "forum.changed" }
  /** The user's name changed: clients refetch `user.get`. */
  | { type: "user.changed" }
  /** A bot's container changed state (started, stopped, updated, rebuilt). */
  | { type: "bots.environment.changed"; botId: string; state: EnvironmentState }
  /** Progress of `runtime.update`, per bot, then `phase: "done"` once for the whole run. */
  | {
      type: "runtime.update";
      botId?: string;
      phase: "stopping" | "updating" | "updated" | "rolledBack" | "skipped" | "done";
      error?: string;
    }
  /** A bot's chats with a turn running changed; `main: false, threads: []` when none is. */
  | ({ type: "runs.changed" } & BotRun)
  /**
   * The Forum rooms where some bot has a turn running changed: the Forum's and its threads', by
   * room id, ascending. Sent to every client, unlike `forum.thinking`.
   */
  | { type: "runs.forumChanged"; roomIds: number[] }
  | HostRequest;

export type EnvironmentState = "missing" | "running" | "stopped" | "unavailable";

export type EnvironmentSummary = {
  botId: string;
  state: EnvironmentState;
  /** Why the bot is not idle now (shown while running), if known. */
  busy?: string;
  /** Epoch ms of the last activity the runtime saw. */
  lastActivity?: number;
  /** Its restart list (helper/supervisor.mjs), while it runs. */
  services?: ServiceSummary[];
};

/** One entry of a bot's restart list (`keep_running`). */
export type ServiceSummary = {
  name: string;
  command: string;
  cwd: string;
  running: boolean;
  pid?: number;
  /** ISO 8601: when the running process started. */
  since?: string;
  restarts: number;
  lastExit?: { code: number | null; signal: string | null; at: string };
};

// --- Replies -------------------------------------------------------------------------------------

export type SidebarGroup = { id: string; name: string; position: number };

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
  pricing: ModelPricing;
  limit?: { kind: ModelLimitSummary["kind"]; label: string; account: string; resetsAt?: number };
};
export type ProviderModels = { id: string; name: string; access: ModelAccess; models: ModelOption[] };
/** The title model ("" when unset: the default profile's main model) and its reasoning level. */
export type Roles = { titles: string; titlesReasoning: string };
export type ModelCatalog = { providers: ProviderModels[]; roles: Roles; reasoningLevels: string[] };

export type RuntimeStatus = {
  /** Where bots' tools run: `none`, `linux-dockerd` or `mac-vm`. */
  environment: string;
  bots: number;
  /**
   * The tools every bot container gets, the bots an update moves to a new base image
   * (`staleBots`), and the bots an update changes at all (`outdatedBots`).
   */
  image?: {
    tag: string;
    base?: string;
    node?: string;
    playwright?: string;
    staleBots: number;
    outdatedBots: number;
  };
};

/** What each request returns in its `result`. */
export type Replies = {
  "groups.list": { groups: SidebarGroup[] };
  "groups.create": { group: SidebarGroup };
  "groups.rename": { group: SidebarGroup };
  "groups.delete": { deleted: true };
  "groups.reorder": { groups: SidebarGroup[] };
  "bots.setGroup": { bot: BotSummary };
  "bots.reorder": { bots: BotSummary[] };
  "bots.list": { bots: BotSummary[] };
  "bots.create": { bot: BotSummary };
  "bots.delete": { deleted: boolean };
  "bots.listDeleted": { bots: DeletedBotSummary[] };
  "bots.restore": { restored: boolean; bot?: BotSummary };
  "bots.purge": {
    purged: true;
    /** Tables of the bot's Pi Durable session that were dropped. */
    tables: number;
    /** Whether its container and files were removed (absent without a container engine). */
    environment?: { removed: boolean; error?: string };
  };
  "bots.rename": { bot: BotSummary };
  "bots.setTeam": { bot: BotSummary };
  "bots.replaceManager": { bot: BotSummary };
  "bots.setOrchestrator": { bot: BotSummary | null };
  "onboarding.status": OnboardingStatus;
  "onboarding.setMainModel": { profile: ProfileSummary };
  "profiles.list": ProfilesList;
  "profiles.save": ProfilesList;
  "profiles.delete": ProfilesList;
  "profiles.setDefault": ProfilesList;
  "bots.setProfile": { bot: BotSummary };
  "memory.list": { facts: string[] };
  "memory.add": { facts: string[] };
  "memory.update": { facts: string[] };
  "memory.delete": { facts: string[] };
  "account.notes": { notes: string; updatedAt?: string };
  "account.setNotes": { saved: true };
  "conversation.open": ConversationSnapshot;
  "conversation.close": { closed: boolean };
  "conversation.abort": { conversationId: number; stopped: true };
  /** `duplicate`: a retry of a delivery id already accepted. */
  "message.send": { conversationId: number; submissionId: number } | { duplicate: true };
  "thread.fork": { thread: ThreadSummary };
  "thread.setTitle": { thread: ThreadSummary };
  "thread.setPinned": { thread: ThreadSummary };
  "thread.delete": { deleted: true };
  "threads.list": { threads: ThreadSummary[] };
  "settings.accounts": AccountsSummary;
  "models.catalog": ModelCatalog;
  "models.setRoles": { roles: Roles; restartRequired: false };
  "models.setContextWindow": { saved: true };
  "bots.environment": { environment: EnvironmentSummary };
  "bots.rebuild": { rebuilt: true };
  "bots.stop": { stopped: true };
  "runtime.update": { started: true };
  "runtime.status": RuntimeStatus;
  "tools.refresh": { refreshing: true };
  "forum.get": ForumState;
  "forum.open": ForumRoomSnapshot;
  "forum.close": { closed: boolean };
  "forum.abort": { roomId: number; stopped: string[] };
  "forum.posts": { posts: ForumPost[]; hasEarlier: boolean };
  "forum.post": { post: ForumPost } | { duplicate: true };
  "forum.thread.create": { thread: ForumThreadSummary };
  "forum.thread.setTitle": { thread: ForumThreadSummary };
  "forum.thread.setPinned": { thread: ForumThreadSummary };
  "forum.thread.delete": { deleted: true };
  "forum.setPaused": ForumState;
  "forum.setBotActive": ForumState;
  "forum.schedules.list": { schedules: ForumScheduleSummary[] };
  "forum.schedules.save": { schedules: ForumScheduleSummary[] };
  "forum.schedules.delete": { schedules: ForumScheduleSummary[] };
  /** Only the bots with something running, and the Forum rooms where a bot has a turn running. */
  "runs.list": { runs: BotRun[]; forumRoomIds: number[] };
  "user.get": { name: string };
  "user.setName": { name: string };
};

// --- The host interface: runtime → server, on the same connection --------------------------------

/**
 * A provider credential as the server stores it for Pi Durable: an API key, a subscription's OAuth
 * credential (Pi Durable's JSON, renewed here and reported back with `credentials.update`), or
 * `native`: Claude Code's own sign-in on this machine, used with its default configuration.
 */
export type HostCredential =
  | { type: "apiKey"; key: string }
  | { type: "oauth"; access: string; refresh: string; expires: number; [field: string]: unknown }
  | { type: "native" };

export type SearchProviderId = "exa" | "brave" | "firecrawl";

/** Settings → GitHub for one bot, without secret values. */
export type GitSetup = {
  readonly publicKey: string | null;
  readonly hasToken: boolean;
  readonly identity: { readonly name: string; readonly email: string } | null;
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

/** A visual reply a bot published with `render_html` (not a note or app); its HTML is in the server's content store. */
export type VisualReply = { title: string; height: number; width?: number; digest: string; size: number };

export type MirrorItem = {
  /** Stable forever, unique within the bot: `<entryId>` or `<entryId>.<n>`. */
  key: string;
  conversationId: number;
  /** Epoch ms. */
  createdAt: number;
  kind: "user" | "assistant" | "thinking" | "tool" | "visualReply" | "error" | "stopped";
  /** user, assistant, thinking (the model's reasoning, as sessions save it), error. */
  text?: string;
  tool?: { name: string; input: string; output?: string; failed: boolean };
  /** visualReply: shown in place of the `render_html` call that published it. */
  visualReply?: VisualReply;
  /** user: an agent session that sent it (`message_bot`), not the person. */
  from?: { name: string; sessionId: string };
  /**
   * user: images the person attached; assistant: the file the bot handed back with `send_file`. In
   * the server's content store.
   */
  attachments?: FileAttachment[];
};

/** One bot's conversations and the finished items above the server's checkpoint. */
export type MirrorBot = {
  bot: {
    id: string;
    name: string;
    manager: boolean;
    managerId?: string;
    orchestrator: boolean;
    deleted: boolean;
    /** ISO 8601. */
    createdAt: string;
  };
  /** The main channel and every thread (Forum seats go with the Forum; subagents are never mirrored). */
  conversations: MirrorConversation[];
  /** Sorted by entry, then n. At most 200. */
  items: MirrorItem[];
  /** Entries through this id are covered. */
  upTo: number;
};

export type MirrorForum = {
  rooms: { roomId: number; parentPostId?: number; title?: string; pinned?: boolean; createdAt: string }[];
  /** Sorted by id. At most 200. */
  posts: {
    id: number;
    roomId: number;
    author: "user" | "bot";
    botId?: string;
    name: string;
    text: string;
    /** Images the person attached, or the file a bot handed back; in the server's content store. */
    attachments?: FileAttachment[];
    /** A visual reply the bot published here, saved as a reference to the server's content. */
    visualReply?: VisualReply;
    /** Epoch ms. */
    createdAt: number;
  }[];
  /**
   * What bots did in their seats for these rooms: their tool calls and thinking (not their private
   * words, nor the posts and visual replies they made, which are posts), saved in the room in time
   * order with the posts, under the bot's name. `conversationId` is the seat's room.
   */
  seatItems?: { botId: string; name: string; item: MirrorItem }[];
  /** Each bot's seat entries through this id are covered. */
  seats?: Record<string, number>;
  /** Posts through this id are covered. */
  upTo: number;
};

/** The server's checkpoints: what it already holds of each bot, of the Forum and of each bot's seats. */
export type MirrorCheckpoints = { bots: Record<string, number>; forum: number; seats?: Record<string, number> };

type Empty = Record<string, never>;

/** Each host method's params and the `data` of its reply. */
export type HostMethods = {
  credentials: {
    params: { provider: string };
    /** `searchProvider` only for `provider: "web-search"`. */
    data: { credential: HostCredential | null; searchProvider?: SearchProviderId };
  };
  "credentials.update": { params: { provider: string; credential: HostCredential }; data: Empty };
  "git.setup": { params: { botId: string }; data: GitSetup };
  /** One SSH agent request from the bot's container, answered by the machine's signing agent. */
  "git.agent": { params: { botId: string; message: string }; data: { message: string } };
  /** Whether the bot may use Woven tools (`bots.wovenTools`). */
  "tools.access": { params: { botId: string }; data: { allowed: boolean } };
  /**
   * The Woven tools the bot may use (the groups it may not are left out) and their instructions,
   * when it may use them; asked on every connection and on `tools.refresh`.
   */
  "tools.list": {
    params: { botId: string };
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
      botId: string;
      name: string;
      arguments: Record<string, unknown>;
      forum?: true;
      conversation?: BotConversation;
      /** `send_file`: the file at `path` in the bot's files, as the runtime read it (base64). */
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
       * What the bot is not shown: the visual reply `render_html` published, and the file `send_file`
       * handed back with its caption.
       */
      _meta?: { wovenVisualReply?: VisualReply; wovenAttachment?: FileAttachment; wovenCaption?: string };
    };
  };
  /**
   * The MCP gateway's servers every bot gets, each with its tools as the server lists them (MCP's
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
   * The file the server keeps content in, by its digest (an image attached to a message or post),
   * fetched from another machine first when this one lacks it.
   */
  "content.file": { params: { digest: string }; data: { path: string } };
  "mirror.checkpoints": { params: Empty; data: MirrorCheckpoints };
  "mirror.bot": { params: MirrorBot; data: Empty };
  "mirror.forum": { params: MirrorForum; data: Empty };
  "mirror.purge": { params: { botId: string }; data: Empty };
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
