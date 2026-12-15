import { defineExtension, defineTool, type Extension } from "@earendil-works/pi-durable";
import { Type } from "typebox";
import type { BotManager } from "./bots.ts";
import { REASONING } from "./config.ts";
import type { Forum } from "./forum.ts";
import { describeProfile, type ProfileStore } from "./profiles.ts";
import type { SettingsService } from "./settings/service.ts";
import type { BotRecord } from "./storage/registry.ts";
import { displayEntry } from "./transcript.ts";

/**
 * What bot tools reach: the bot manager and settings. Late-bound, because the app opens the
 * manager before settings exist.
 */
export type BotPlatform = {
  readonly manager: () => BotManager;
  readonly settings?: () => SettingsService | undefined;
  /** `[bot_to_bot] max_messages_per_hour_per_pair`: a guard against runaway bot loops. */
  readonly maxMessagesPerHourPerPair?: number;
  /** `[bot_to_bot] max_rounds_per_request`: bot-to-bot hops after one user message. */
  readonly maxRoundsPerRequest?: number;
  /** The Forum, once it is open (it opens after the bots do). */
  readonly forum?: () => Forum | undefined;
  /** What bots call the user; undefined: no name yet. */
  readonly userName?: () => Promise<string | undefined>;
  /** Save what bots call the user ("" clears it). Returns the saved name. */
  readonly setUserName?: (name: string) => Promise<string>;
};

/** The user's name as stored: trimmed, at most 80 characters, "" for none. */
export function checkUserName(name: string): string {
  const trimmed = name.trim().replace(/\s+/g, " ");
  if (trimmed.length > 80) throw new Error("that name is too long (80 characters at most)");
  return trimmed;
}

type Result = { output: { type: "text"; text: string }[]; isError?: boolean };

const text = (value: unknown): Result => ({
  output: [
    { type: "text", text: typeof value === "string" ? value : JSON.stringify(value, null, 2) },
  ],
});

/** A tool result from `body`'s value; a throw becomes an error result with its message. */
export async function run(body: () => Promise<unknown>): Promise<Result> {
  try {
    return text(await body());
  } catch (error) {
    return { ...text(error instanceof Error ? error.message : String(error)), isError: true };
  }
}

/** How a bot appears to other bots. */
export function describeBot(record: BotRecord) {
  return {
    id: record.id,
    name: record.name,
    ...(record.manager ? { manager: true } : {}),
    ...(record.managerId ? { managerID: record.managerId } : {}),
    ...(record.orchestrator ? { orchestrator: true } : {}),
  };
}

/** Sliding one-hour window of bot-to-bot messages per (sender, target) pair. */
export class MessageLimiter {
  readonly #sent = new Map<string, number[]>();
  readonly #limit: number;
  readonly #now: () => number;

  constructor(limit: number, now: () => number = Date.now) {
    this.#limit = limit;
    this.#now = now;
  }

  take(from: string, to: string): boolean {
    const key = `${from}>${to}`;
    const now = this.#now();
    const recent = (this.#sent.get(key) ?? []).filter((at) => now - at < 3_600_000);
    if (recent.length >= this.#limit) {
      this.#sent.set(key, recent);
      return false;
    }
    recent.push(now);
    this.#sent.set(key, recent);
    return true;
  }

  /** Drop every pair a purged bot was part of. */
  forget(botId: string): void {
    for (const key of [...this.#sent.keys()]) {
      const [from, to] = key.split(">");
      if (from === botId || to === botId) this.#sent.delete(key);
    }
  }

  get size(): number {
    return this.#sent.size;
  }
}

const limiters = new WeakMap<BotPlatform, MessageLimiter>();

/** A bot was purged: forget its bot-to-bot message counts. */
export function forgetBotMessages(platform: BotPlatform, botId: string): void {
  limiters.get(platform)?.forget(botId);
}

function limiter(platform: BotPlatform): MessageLimiter {
  let found = limiters.get(platform);
  if (!found) {
    found = new MessageLimiter(platform.maxMessagesPerHourPerPair ?? 30);
    limiters.set(platform, found);
  }
  return found;
}

/** Tools every bot has: list bots, create a bot, message a bot. */
function commonTools(botId: string, platform: BotPlatform) {
  return [
    defineTool({
      name: "list_channels",
      description:
        "List every channel on this machine: id, name, whether it is the orchestrator or a team manager, and its manager.",
      parameters: Type.Object({}),
      replay: "safe",
      execute: () => run(async () => (await platform.manager().list()).map(describeBot)),
    }),
    defineTool({
      name: "create_channel",
      description:
        "Create a new channel when the user asks for one. A channel created by a team manager or a team member joins that team automatically.",
      parameters: Type.Object({
        name: Type.String({ description: "Name of the new channel (1-80 characters)" }),
      }),
      execute: (args) =>
        run(async () =>
          describeBot(await platform.manager().create(args.name, { createdBy: botId })),
        ),
    }),
    defineTool({
      name: "message_channel",
      description:
        "Send a message to another channel without waiting for a reply. By default it goes to the chat the target channel most recently messaged this chat from. If that chat is gone, the message came from the Forum, or the channel has never messaged this chat, it goes to the target's main chat. Set threadID to send to an existing thread or mainChat to send straight to the main chat. These choices are mutually exclusive.",
      parameters: Type.Object({
        channelID: Type.String({ description: "Target channel id (from list_channels)" }),
        text: Type.String({ description: "The message" }),
        threadID: Type.Optional(Type.Integer({ minimum: 0, description: "An existing thread of the target channel" })),
        mainChat: Type.Optional(Type.Boolean({ description: "Send to the main chat" })),
      }),
      execute: (args, api) =>
        run(async () => {
          if (args.mainChat && args.threadID !== undefined) {
            throw new Error("Choose either `threadID` or `mainChat`.");
          }
          if (args.channelID === botId) throw new Error("a channel cannot message itself");
          const manager = platform.manager();
          const sender = await manager.get(botId);
          const target = await manager.get(args.channelID);
          // A request is the chain of bot-to-bot messages after one user message.
          const round = (await sender.round(api.conversationId)) + 1;
          const maxRounds = platform.maxRoundsPerRequest ?? 5;
          if (round > maxRounds) {
            throw new Error(
              `channel-to-channel round limit reached (${maxRounds} per request); reply to the user instead`,
            );
          }
          if (!limiter(platform).take(botId, args.channelID)) {
            throw new Error(
              `message limit reached: at most ${platform.maxMessagesPerHourPerPair ?? 30} messages per hour to ${target.record.name}`,
            );
          }
          const chat = await sender.chat(api.conversationId);
          const destination = args.mainChat
            ? undefined
            : args.threadID ?? (await sender.replyTo(api.conversationId, target.id));
          const origin = chat?.threadTitle
            ? ` in its thread “${chat.threadTitle}” (conversation ${chat.id})`
            : chat ? ` in its main chat (conversation ${chat.id})` : "";
          const { conversation } = await target.send(
            `[Message from channel "${sender.record.name}" (id ${sender.id})${origin}]\n${args.text}`,
            destination,
            round,
            undefined,
            {
              routing: args.threadID === undefined ? "reply" : "thread",
              fromBot: { botId, ...(chat ? { conversationId: chat.id } : {}) },
            },
          );
          return `Delivered to ${target.record.name} (conversation ${conversation.id}).`;
        }),
    }),
  ];
}

const MAX_SHOWN_CHARS = 2000;
const SNIPPET_CHARS = 80;

const clip = (text: string, max: number) => (text.length > max ? `${text.slice(0, max)}…` : text);

/** A snippet of `text` around the first `needle` (lowercase), on one line. */
function snippet(text: string, needle: string): string {
  const flat = text.replace(/\s+/g, " ");
  const at = flat.toLowerCase().indexOf(needle);
  const start = Math.max(0, at - SNIPPET_CHARS);
  const end = Math.min(flat.length, at + needle.length + SNIPPET_CHARS);
  return `${start > 0 ? "…" : ""}${flat.slice(start, end)}${end < flat.length ? "…" : ""}`;
}

/** Every bot: read and search its own main chat and threads (never another bot's). */
function historyTools(botId: string, platform: BotPlatform) {
  return [
    defineTool({
      name: "read_thread",
      description:
        "Read one of your own threads (or your main chat) as a compact transcript: its own messages, newest last. Pass the conversation id from search_history as threadID.",
      parameters: Type.Object({
        threadID: Type.Integer({ description: "Conversation id of your thread or main chat" }),
        limit: Type.Optional(
          Type.Integer({ minimum: 1, maximum: 200, description: "Newest messages (default 40)" }),
        ),
      }),
      replay: "safe",
      execute: (args) =>
        run(async () => {
          const bot = await platform.manager().get(botId);
          const conversation = await bot.conversation(args.threadID);
          const thread = (await bot.conversations()).find(
            (item) => item.conversationId === conversation.id,
          );
          const limit = Math.min(Math.max(args.limit ?? 40, 1), 200);
          const lines: string[] = [];
          for await (const entry of bot.ownEntries(conversation.id, 0, "descending")) {
            const shown = displayEntry(entry);
            if (!shown || (!shown.text.trim() && !shown.error)) continue;
            const body = shown.text.trim() || `(error: ${shown.error})`;
            lines.push(`[${shown.id}] ${shown.role}: ${clip(body, MAX_SHOWN_CHARS)}`);
            if (lines.length >= limit) break;
          }
          const main = (await bot.main()).id === conversation.id;
          const header = main
            ? `Main chat (conversation ${conversation.id})`
            : `Thread ${conversation.id}: ${thread?.title || "Untitled thread"}`;
          return [header, ...(lines.length ? lines.reverse() : ["(no messages yet)"])].join("\n");
        }),
    }),
    defineTool({
      name: "search_history",
      description:
        "Search your own main chat and threads for text (case-insensitive substring). Returns snippets with the conversation id and thread title, newest first; open one with read_thread.",
      parameters: Type.Object({
        query: Type.String({ description: "Text to look for" }),
        limit: Type.Optional(
          Type.Integer({ minimum: 1, maximum: 50, description: "Most results (default 10)" }),
        ),
      }),
      replay: "safe",
      execute: (args) =>
        run(async () => {
          const needle = args.query.trim().toLowerCase();
          if (!needle) throw new Error("query is empty");
          const limit = Math.min(Math.max(args.limit ?? 10, 1), 50);
          const bot = await platform.manager().get(botId);
          const hits: {
            conversationId: number;
            title: string;
            entryId: number;
            role: string;
            snippet: string;
          }[] = [];
          for (const { conversationId, title } of await bot.conversations()) {
            let found = 0;
            for await (const entry of bot.ownEntries(conversationId, 0, "descending")) {
              const shown = displayEntry(entry);
              if (!shown?.text.toLowerCase().includes(needle)) continue;
              hits.push({
                conversationId,
                title,
                entryId: shown.id,
                role: shown.role,
                snippet: snippet(shown.text, needle),
              });
              if (++found >= limit) break;
            }
          }
          const main = (await bot.main()).id;
          const results = hits
            .sort((a, b) => b.entryId - a.entryId)
            .slice(0, limit)
            .map((hit) => ({
              ...hit,
              title: hit.conversationId === main ? "Main chat" : hit.title || "Untitled thread",
            }));
          return results.length ? results : `No messages contain "${args.query.trim()}".`;
        }),
    }),
  ];
}

/** Every bot: bots and teams on the user's behalf, model profiles, and account/config management. */
function setupTools(botId: string, platform: BotPlatform) {
  const settings = () => {
    const found = platform.settings?.();
    if (!found) throw new Error("settings are not available on this server");
    return found;
  };
  return [
    defineTool({
      name: "rename_channel",
      description:
        "Rename a channel (id from list_channels), or yourself, when the user asks. Roles stay as they are.",
      parameters: Type.Object({
        channelID: Type.Optional(Type.String({ description: "The channel to rename; omit for yourself" })),
        name: Type.String({ description: "The new name (1-80 characters)" }),
      }),
      execute: (args) =>
        run(async () =>
          describeBot(await platform.manager().rename(args.channelID ?? botId, args.name)),
        ),
    }),
    defineTool({
      name: "set_team",
      description:
        "Organize teams when the user asks. channelID and managerID default to yourself. Teams are one level deep, and a channel manages a team exactly while someone is on it. join: put channelID on managerID's team (managerID becomes its manager; it must not be on a team itself, and channelID must not manage one). leave: take channelID off its team (a manager whose last member leaves no longer manages). replace_manager: make channelID the new manager of managerID's team (the old manager stays as a member). make_orchestrator: make channelID the one optional orchestrator, which oversees every channel and team (replaces the current one, which keeps its team; the new one leaves any team it is on and keeps a team it manages). clear_orchestrator: no orchestrator (channelID is ignored).",
      parameters: Type.Object({
        action: Type.Union([
          Type.Literal("join"),
          Type.Literal("leave"),
          Type.Literal("replace_manager"),
          Type.Literal("make_orchestrator"),
          Type.Literal("clear_orchestrator"),
        ]),
        channelID: Type.Optional(Type.String({ description: "The channel; omit for yourself" })),
        managerID: Type.Optional(
          Type.String({ description: "The team's manager; omit for yourself" }),
        ),
      }),
      execute: (args) =>
        run(async () => {
          const manager = platform.manager();
          if (args.action === "clear_orchestrator") {
            await manager.setOrchestrator(undefined);
            return "There is no orchestrator now.";
          }
          const target = args.channelID ?? botId;
          const lead = args.managerID ?? botId;
          switch (args.action) {
            case "make_orchestrator":
              await manager.setOrchestrator(target);
              return describeBot(await manager.record(target));
            case "leave":
              return describeBot(await manager.setTeam(target, undefined));
            case "join":
              return describeBot(await manager.setTeam(target, lead));
            case "replace_manager":
              return describeBot(await manager.replaceManager(lead, target));
          }
        }),
    }),
    defineTool({
      name: "settings_status",
      description:
        "Read the current setup: which Woven Matter provider connections and search keys are available to channels (never the secrets), the thread-title model and every available model. Model profiles: list_profiles.",
      parameters: Type.Object({}),
      replay: "safe",
      execute: () =>
        run(async () => {
          const service = settings();
          const [accounts, catalog] = await Promise.all([service.accounts(), service.modelCatalog()]);
          return {
            connections: accounts.accounts.map((a) => ({
              id: a.id,
              label: a.label,
              configured: a.configured,
            })),
            search: {
              provider: accounts.search.provider,
              configured: accounts.search.providers.filter((p) => p.configured).map((p) => p.id),
            },
            titles: { model: catalog.roles.titles, reasoning: catalog.roles.titlesReasoning },
            models: catalog.providers.map((p) => ({
              provider: p.id,
              models: p.models.map((m) => `${p.id}/${m.id}`),
            })),
          };
        }),
    }),
    ...profileTools(platform, settings),
  ];
}

const poolEntry = Type.Object({
  model: Type.String({ description: "provider/model-id" }),
  useFor: Type.Optional(
    Type.String({ description: "Optional notes on this model, shown to the main model" }),
  ),
});

/** Model profiles, which bot runs which, and the user's account notes. */
function profileTools(platform: BotPlatform, settings: () => SettingsService) {
  const store = (): ProfileStore => {
    const found = platform.manager().profiles;
    if (!found) throw new Error("model profiles are not available on this server");
    return found;
  };
  const confirm = "Confirm with the user first unless they asked for this change.";
  return [
    defineTool({
      name: "list_profiles",
      description:
        "List the model profiles (main model, its reasoning level, its ordered fallbacks, memory extraction model, model pool with optional notes, model preferences), which is the default, and which profile each channel runs.",
      parameters: Type.Object({}),
      replay: "safe",
      execute: () =>
        run(async () => {
          const profiles = store();
          const manager = platform.manager();
          return {
            defaultProfile: profiles.defaultId,
            profiles: profiles.list().map((p) => describeProfile(p, profiles.defaultId)),
            bots: (await manager.list()).map((bot) => ({
              id: bot.id,
              name: bot.name,
              profile: profiles.resolve(bot.profile).id,
              ...(bot.profile ? {} : { usesDefault: true }),
            })),
          };
        }),
    }),
    defineTool({
      name: "save_profile",
      description: `Create (create: true) or replace a model profile. main runs the main chat and threads of every channel on it; reasoning (optional; new profiles: high) is the reasoning level of main and its fallbacks, each running its nearest supported level; omit it to keep the current one; fallbacks (optional, ordered, at most 5) are main models to switch to when main hits a usage limit or runs out of credits (none: the channel is out of usage until the limit resets); pool lists additional models for subagents (run_subagent; the main model can always run subagents on itself, so pool may be empty); guidance is the model preferences: the user's own words about the models (e.g. "Opus writes nicer code", "double-check Astra"), weighed by the main model, never enforced; memoryModel (optional) is the memory extraction model, which reviews new conversation messages and saves useful facts into the channel's memory on the extraction schedule and when idle; omit it to use the active main model. It never affects chat or subagents. memoryReasoning (optional; new profiles: medium) is memory extraction's reasoning level on whichever model extracts; omit it to keep the current one. Models must be listed by settings_status. Changes apply from each channel's next reply. ${confirm}`,
      parameters: Type.Object({
        id: Type.String({ description: "lowercase letters, digits, - and _" }),
        name: Type.String(),
        main: Type.String({ description: "provider/model-id" }),
        reasoning: Type.Optional(
          Type.Union(
            REASONING.map((level) => Type.Literal(level)),
            { description: "Reasoning level of main and its fallbacks" },
          ),
        ),
        fallbacks: Type.Optional(
          Type.Array(Type.String({ description: "provider/model-id" }), {
            maxItems: 5,
            description: "Ordered main-model fallbacks for usage limits; omit or [] for none",
          }),
        ),
        pool: Type.Array(poolEntry),
        guidance: Type.Optional(
          Type.String({
            description:
              "Model preferences: the user's preferences and experiences with the models",
          }),
        ),
        memoryModel: Type.Optional(
          Type.String({
            description:
              "Memory extraction model, provider/model-id; omit for the active main model",
          }),
        ),
        memoryReasoning: Type.Optional(
          Type.Union(
            REASONING.map((level) => Type.Literal(level)),
            { description: "Reasoning level of memory extraction" },
          ),
        ),
        create: Type.Optional(Type.Boolean()),
      }),
      execute: (args) =>
        run(async () => {
          const service = settings();
          service.checkModel(args.main);
          for (const ref of args.fallbacks ?? []) service.checkModel(ref);
          for (const entry of args.pool) service.checkModel(entry.model);
          if (args.memoryModel) service.checkModel(args.memoryModel);
          const profiles = store();
          const saved = await profiles.save(
            {
              id: args.id,
              name: args.name,
              main: args.main,
              ...(args.reasoning ? { reasoning: args.reasoning } : {}),
              ...(args.fallbacks ? { fallbacks: args.fallbacks } : {}),
              pool: args.pool,
              ...(args.memoryModel ? { memoryModel: args.memoryModel } : {}),
              ...(args.memoryReasoning ? { memoryReasoning: args.memoryReasoning } : {}),
              ...(args.guidance !== undefined ? { guidance: args.guidance } : {}),
            },
            { create: args.create === true },
          );
          return describeProfile(saved, profiles.defaultId);
        }),
    }),
    defineTool({
      name: "delete_profile",
      description: `Delete a model profile (not the default). Channels on it go back to the default profile. ${confirm}`,
      parameters: Type.Object({ id: Type.String() }),
      execute: (args) =>
        run(async () => {
          await store().remove(args.id);
          return `Deleted profile "${args.id}".`;
        }),
    }),
    defineTool({
      name: "set_default_profile",
      description: `Make a profile the default: every channel without its own profile, and every new channel, runs it. ${confirm}`,
      parameters: Type.Object({ id: Type.String() }),
      execute: (args) =>
        run(async () => {
          await store().setDefault(args.id);
          return `"${args.id}" is now the default profile.`;
        }),
    }),
    defineTool({
      name: "set_channel_profile",
      description: `Choose which profile a channel runs (channel ids from list_channels); omit profileID for the default. Applies from the channel's next reply. ${confirm}`,
      parameters: Type.Object({
        channelID: Type.String(),
        profileID: Type.Optional(Type.String()),
      }),
      execute: (args) =>
        run(async () => {
          const record = await platform.manager().setProfile(args.channelID, args.profileID);
          return `${record.name} now runs profile "${store().resolve(record.profile).id}".`;
        }),
    }),
    defineTool({
      name: "set_user_name",
      description:
        "Save what the user wants to be called. Every channel is told this name. Call it when the user tells you their name or asks to be called something else.",
      parameters: Type.Object({
        name: Type.String({ description: "The name (80 characters at most)" }),
      }),
      execute: (args) =>
        run(async () => {
          const save = platform.setUserName;
          if (!save) throw new Error("the user's name can't be saved on this server");
          const saved = await save(args.name);
          return saved ? `Saved: every channel now calls the user ${saved}.` : "Cleared the user's name.";
        }),
    }),
    defineTool({
      name: "read_account_notes",
      description:
        "Read the account notes: the user's subscriptions and tiers, API keys, and rough monthly comfort spend (guidance for model choices, not hard caps).",
      parameters: Type.Object({}),
      replay: "safe",
      execute: () =>
        run(async () => {
          const note = await platform.manager().registry.note(ACCOUNT_NOTES);
          return note ? { notes: note.text, updatedAt: note.updatedAt } : "No account notes yet.";
        }),
    }),
    defineTool({
      name: "write_account_notes",
      description:
        "Replace the account notes with the full text (plans and tiers, API keys by name only, comfort spend). Never include secrets.",
      parameters: Type.Object({ notes: Type.String() }),
      execute: (args) =>
        run(async () => {
          if (args.notes.length > 8000) throw new Error("account notes are too long (max 8000)");
          await platform.manager().registry.setNote(ACCOUNT_NOTES, args.notes);
          return "Saved the account notes.";
        }),
    }),
  ];
}

/** The account notes record (`bot_notes`). */
export const ACCOUNT_NOTES = "account";

/** The `bot-tools` extension for one bot. */
export function botTools(record: BotRecord, platform: BotPlatform): Extension {
  return defineExtension({
    name: "bot-tools",
    tools: [
      ...commonTools(record.id, platform),
      ...historyTools(record.id, platform),
      ...setupTools(record.id, platform),
    ],
  });
}
