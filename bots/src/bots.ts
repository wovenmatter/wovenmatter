import { randomUUID } from "node:crypto";
import type { ImageContent } from "@earendil-works/pi-ai";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  AgentDoc,
  type Conversation,
  type ConversationRecord,
  configure,
  type EntryRecord,
  Harness,
} from "@earendil-works/pi-durable";
import { type SqliteDatabase, SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { type BotHarnessOptions, defaultAgent } from "./agent.ts";
import type { MessageAttachment } from "./attachments.ts";
import { type ModelRef, type Profile, parseModelRef, type Reasoning } from "./config.ts";
import { conversationId as toConversationId, entryId as toEntryId } from "./ids.ts";
import { fallbackNote, type Limit, type LimitEntry, type ModelAvailability } from "./limits.ts";
import { contextNote } from "./message-context.ts";
import type { ProfileStore } from "./profiles.ts";
import type { BotConversation, MessageRouting } from "./protocol.ts";
import { sharedDatabaseView } from "./storage/database.ts";
import {
  type BotRecord,
  BotRegistry,
  botPrefix,
  type DeletedBotRecord,
  type ThreadRecord,
} from "./storage/registry.ts";
import type { TitleGenerator } from "./titles.ts";
import { replyUsage } from "./usage.ts";
import { displayEntry } from "./transcript.ts";

const ctx = BACKGROUND_CONTEXT;

/** What `BotManager` found and repaired when it opened a bot after a restart or crash. */
export type RecoveryReport = {
  /** Forks found in the Pi Durable store but missing from the thread registry, now registered. */
  readonly adoptedThreads: readonly number[];
  /** Registered threads whose conversation is missing from the store (left as is, reported). */
  readonly missingThreads: readonly number[];
  /** Conversations with live runs or queued input at open; scheduling resumed them. */
  readonly resumedConversations: readonly number[];
  /** Untitled threads with a first message whose title generation was restarted. */
  readonly retitledThreads: readonly number[];
};

export class NotFoundError extends Error {
  override name = "NotFoundError";
}

/** A request that breaks a bot rule (teams are one level deep; one orchestrator). */
export class BotRuleError extends Error {
  override name = "BotRuleError";
}

/** The name of the bot made at first start, until the user names it. */
export const FIRST_BOT_NAME = "Bot";

/** A new bot's record, under a new id. */
function newRecord(name: string, managerId?: string): BotRecord {
  const id = randomUUID();
  return {
    id,
    name: checkName(name),
    prefix: botPrefix(id),
    createdAt: new Date().toISOString(),
    manager: false,
    orchestrator: false,
    ...(managerId ? { managerId } : {}),
  };
}

/** A bot name: trimmed, 1-80 characters. */
function checkName(name: string): string {
  const trimmed = name.trim();
  if (!trimmed) throw new Error("bot name is required");
  if (trimmed.length > 80) throw new Error("bot name is too long");
  return trimmed;
}

/** One bot: one Pi Durable session (Harness) over its prefixed tables in the shared database. */
export class Bot {
  /** The record as of opening, with the name kept current on rename. */
  record: BotRecord;
  readonly harness: Harness;
  readonly #registry: BotRegistry;
  readonly #titles: ThreadTitles | undefined;
  readonly #note: () => string | undefined;
  readonly #hasModel: () => boolean;
  /** Set before greet's first await: two setMainModel calls can't both greet. */
  #greeting = false;
  /** Per conversation, the machine the person sent its latest message from (`sendingMachine`). */
  readonly #sendingMachines = new Map<number, string>();
  /**
   * The conversations this bot hears the Forum through (set by the app). They are its own, like
   * the main channel and threads, but never listed with them: no client opens one.
   */
  forumConversations: () => Promise<readonly number[]> = async () => [];

  constructor(
    record: BotRecord,
    harness: Harness,
    registry: BotRegistry,
    titles?: ThreadTitles,
    /** The fallback note for new turns while the bot runs a fallback main model. */
    note: () => string | undefined = () => undefined,
    /** False while the bot's profile has no main model: messages are refused. */
    hasModel: () => boolean = () => true,
  ) {
    this.record = record;
    this.harness = harness;
    this.#registry = registry;
    this.#titles = titles;
    this.#note = note;
    this.#hasModel = hasModel;
  }

  get id(): string {
    return this.record.id;
  }

  /** The main channel: the session's root conversation, one long-lived conversation. */
  main(): Promise<Conversation> {
    return this.harness.root(ctx);
  }

  /**
   * Point the main channel, every thread and the Forum seats at `model` (a profile's main model)
   * at `reasoning`. Conversations already on both are left alone; a change
   * applies from each one's next request. Returns how many conversations changed.
   */
  async applyModel(model: ModelRef, reasoning: Reasoning): Promise<number> {
    const ids = [(await this.main()).id];
    for (const thread of await this.#registry.listThreads(this.id)) {
      ids.push(toConversationId(thread.conversationId));
    }
    for (const seat of await this.forumConversations()) ids.push(toConversationId(seat));
    let changed = 0;
    for (const id of ids) {
      const conversation = await this.harness.conversation(id, ctx);
      if (!conversation) continue;
      const agent = await conversation.agent(ctx);
      const current = agent.model;
      if (
        current?.provider === model.provider &&
        current.modelId === model.modelId &&
        agent.thinkingLevel === reasoning
      ) {
        continue;
      }
      await this.harness.commit((tx) => configure(tx, id, defaultAgent(model, reasoning)), ctx);
      changed += 1;
    }
    return changed;
  }

  /** Resolve a chat on this bot. Only a reply can fall back after a thread disappears. */
  async conversation(conversationId?: number, routing?: MessageRouting): Promise<Conversation> {
    const main = await this.main();
    if (conversationId === undefined || (conversationId === main.id && routing !== "thread")) return main;
    const thread = await this.#registry.getThread(this.id, conversationId);
    const conversation = thread && (await this.harness.conversation(toConversationId(conversationId), ctx));
    if (conversation) return conversation;
    if (routing === "reply") return main;
    throw new NotFoundError(`no thread ${conversationId} on bot "${this.record.name}" (${this.id})`);
  }

  /** The sender's chat as it was when it sent a message. */
  async chat(id: number): Promise<BotConversation | undefined> {
    if (id === (await this.main()).id) return { id };
    const thread = await this.#registry.getThread(this.id, id);
    if (thread) return { id, threadTitle: thread.title || "Untitled thread" };
    return undefined;
  }

  /** Where the most recent message from this bot to this chat came from. */
  async replyTo(conversationId: number, botId: string): Promise<number | undefined> {
    for await (const entry of this.ownEntries(conversationId, 0, "descending")) {
      const data = entry.data;
      if (entry.kind !== "bot.input" || !data || typeof data !== "object" || Array.isArray(data)) continue;
      const sender = data.fromBot;
      if (!sender || typeof sender !== "object" || Array.isArray(sender) || sender.botId !== botId) continue;
      return typeof sender.conversationId === "number" ? sender.conversationId : undefined;
    }
    return undefined;
  }

  /**
   * Round metadata belongs to the placed input, not a later queued follow-up. Any conversation of
   * the bot may ask (a Forum seat too): an input that is not a bot's message starts at round 0.
   */
  async round(conversationId: number): Promise<number> {
    const conversation = await this.harness.conversation(toConversationId(conversationId), ctx);
    if (!conversation) throw new NotFoundError(`no conversation ${conversationId} on bot ${this.id}`);
    let cursor: import("@earendil-works/pi-durable").Cursor | undefined;
    do {
      const page = await conversation.entries({ order: "descending" }, 100, cursor, ctx);
      for (const entry of page.items) {
        if (!entry.model?.some((message) => message.role === "user")) continue;
        const data = entry.data;
        const round =
          data && typeof data === "object" && !Array.isArray(data) ? data.round : undefined;
        return entry.kind === "bot.input" &&
          typeof round === "number" &&
          Number.isInteger(round) &&
          round >= 0
          ? round
          : 0;
      }
      cursor = page.next;
    } while (cursor !== undefined);
    return 0;
  }

  /**
   * Send a message to the main channel or a thread: a user message (round 0), or with `round` a
   * bot-to-bot message. While the bot works, it steers that turn, joining it after the current
   * tool round. The first message of an untitled thread also starts its title generation,
   * as Woven titles a conversation from its first prompt. While the bot runs a fallback main model,
   * the stored input starts with the fallback note (the chat hides it).
   */
  async send(
    text: string,
    conversationId?: number,
    round = 0,
    context?: string,
    options: {
      readonly hidden?: boolean;
      readonly routing?: MessageRouting;
      /** The bot and chat a bot-to-bot message came from, for routing replies. */
      readonly fromBot?: { readonly botId: string; readonly conversationId?: number };
      /** An agent session sent it: saved in the library as from that session. */
      readonly from?: { readonly name: string; readonly sessionId: string };
      /** The machine whose app the person sent it from (`sendingMachine`). */
      readonly fromMachine?: string;
      /** Images the person attached: what the model sees, and the references the entry keeps. */
      readonly images?: {
        readonly attachments: readonly MessageAttachment[];
        readonly content: readonly ImageContent[];
      };
    } = {},
  ) {
    const conversation = await this.conversation(conversationId, options.routing);
    if (!this.#hasModel()) throw new Error(NO_MODEL_MESSAGE);
    // A just-chosen model reaches each bot's conversations a moment after the profile saves.
    if (!(await conversation.agent(ctx)).model) throw new Error(NO_MODEL_MESSAGE);
    const note = this.#note();
    const words = [note, round === 0 && context ? contextNote(context) : undefined, text]
      .filter(Boolean)
      .join("\n\n");
    const images = options.images?.content ?? [];
    // Before the turn can call a tool.
    if (options.fromMachine) this.#sendingMachines.set(conversation.id, options.fromMachine);
    else this.#sendingMachines.delete(conversation.id);
    const submission = await conversation.submit(
      {
        type: "input",
        content: images.length
          ? [...(words ? [{ type: "text" as const, text: words }] : []), ...images]
          : words,
        whenBusy: "steer",
        // Hidden inputs reach the model but never the chat (transcript.ts).
        entry: {
          kind: "bot.input",
          data: {
            round,
            ...(options.hidden ? { hidden: true } : {}),
            ...(options.from ? { from: { ...options.from } } : {}),
            ...(options.fromBot ? { fromBot: { ...options.fromBot } } : {}),
            // The chat and the library copy show these; the model has the images themselves.
            ...(options.images?.attachments.length
              ? { attachments: options.images.attachments.map((attachment) => ({ ...attachment })) }
              : {}),
          },
        },
      },
      ctx,
    );
    const main = await this.main();
    if (conversation.id !== main.id && text.trim()) this.#titles?.request(this.id, conversation.id, text);
    return { conversation, submission };
  }

  /**
   * The machine whose app the person sent a conversation's latest message from, so the turn that
   * answers it uses that Mac's Woven browser window. Any other message (from a bot, a session or a
   * schedule) clears it. Kept in memory only.
   */
  sendingMachine(conversationId: number): string | undefined {
    return this.#sendingMachines.get(conversationId);
  }

  /**
   * Stop the main channel's or a thread's reply with Pi Durable's `Conversation.abort()`: queued
   * follow-ups are withdrawn (settled unanswered, never placed), the run and its tools and
   * subagents are aborted, and this resolves once the conversation is idle. A committed partial
   * reply stays in the transcript as an aborted assistant entry. Background work (compaction) is
   * left alone. A no-op on an idle conversation.
   */
  async abort(conversationId?: number): Promise<Conversation> {
    const conversation = await this.conversation(conversationId);
    await conversation.abort(ctx);
    return conversation;
  }

  /**
   * Delete one of this bot's threads (never the main channel) and stop its turn. The row goes
   * first, so nothing can send to the thread while it stops. Pi Durable keeps the conversation's
   * entries; nothing lists or mirrors it again.
   */
  async deleteThread(conversationId: number): Promise<void> {
    const main = await this.main();
    if (conversationId === main.id) throw new BotRuleError("the main channel cannot be deleted");
    const conversation = await this.conversation(conversationId);
    await this.#registry.deleteThread(this.id, conversationId);
    await conversation.abort(ctx);
  }

  /**
   * Fork a thread off any message of the main channel or another thread. The fork inherits the
   * context up to and including `entryId` as is: no compaction, no rewriting. Threads have no
   * user-visible name and cannot be renamed; a title is generated later from the first message.
   */
  async fork(options: {
    readonly fromConversationId?: number;
    readonly entryId: number;
  }): Promise<ThreadRecord> {
    const parent = await this.conversation(options.fromConversationId);
    const thread = await parent.fork(
      toEntryId(options.entryId),
      {
        ownership: { kind: "ownerless" },
        // Pi rewinds the agent along with the history. The bot's profile
        // applies now, even when this message predates a profile change.
        init: async (tx, id) => {
          const { model, thinkingLevel } = await tx.doc(AgentDoc, parent.id);
          await configure(tx, id, { model: model ?? null, thinkingLevel: thinkingLevel ?? null });
        },
      },
      ctx,
    );
    const record: ThreadRecord = {
      botId: this.id,
      conversationId: thread.id,
      parentConversationId: parent.id,
      forkedAt: options.entryId,
      title: "",
      createdAt: new Date().toISOString(),
    };
    await this.#registry.addThread(record);
    return record;
  }

  /**
   * Startup reconciliation, run before scheduling resumes. The Pi Durable store is the source of
   * truth, as in Woven Matter: a fork's parent edge is committed with the fork itself, so a crash
   * between `fork()` and the registry write leaves an ownerless fork that only the registry lacks.
   * Such forks are adopted as threads. Task-owned conversations (subagents) are not threads.
   */
  async reconcileThreads(): Promise<Pick<RecoveryReport, "adoptedThreads" | "missingThreads">> {
    const main = await this.main();
    const registered = new Map(
      (await this.#registry.listThreads(this.id)).map((thread) => [thread.conversationId, thread]),
    );
    // Read every conversation record in one read-only transaction; Session has no scan of its own.
    const records = await this.harness.commit(async (tx) => {
      const all: ConversationRecord[] = [];
      let cursor: Parameters<typeof tx.scanConversations>[2];
      do {
        const page = await tx.scanConversations({ order: "ascending" }, 200, cursor);
        all.push(...page.items);
        cursor = page.next;
      } while (cursor !== undefined);
      return all;
    }, ctx);
    const stored = new Set<number>(records.map((record) => record.id));
    const deleted = await this.#registry.deletedThreads(this.id);
    const adoptedThreads: number[] = [];
    for (const conversation of records) {
      if (!isThreadFork(conversation, main.id) || registered.has(conversation.id)) continue;
      if (deleted.has(conversation.id)) continue;
      await this.#registry.addThread({
        botId: this.id,
        conversationId: conversation.id,
        parentConversationId: conversation.parent.conversationId,
        forkedAt: conversation.parent.at,
        title: "",
        createdAt: new Date().toISOString(),
      });
      adoptedThreads.push(conversation.id);
    }
    const missingThreads = [...registered.keys()].filter((id) => !stored.has(id));
    return { adoptedThreads, missingThreads };
  }

  /** The text of a thread's first own user message, or undefined before it has one. */
  async firstUserText(conversationId: number): Promise<string | undefined> {
    for await (const entry of this.ownEntries(conversationId)) {
      const shown = displayEntry(entry);
      if (shown?.role === "user" && shown.text.trim()) return shown.text;
    }
    return undefined;
  }

  /** The bot's own history: the main channel, then every thread (newest first) with its title. */
  async conversations(): Promise<{ readonly conversationId: number; readonly title: string }[]> {
    const main = await this.main();
    return [
      { conversationId: main.id, title: "" },
      ...(await this.#registry.listThreads(this.id)).map((thread) => ({
        conversationId: thread.conversationId,
        title: thread.title,
      })),
    ];
  }

  /**
   * A conversation's own entries, oldest first (`order: "descending"`: newest first), after entry
   * `afterId`. Entries a thread inherited from its parent are skipped: they belong to the parent.
   */
  async *ownEntries(
    conversationId: number,
    afterId = 0,
    order: "ascending" | "descending" = "ascending",
  ): AsyncGenerator<EntryRecord> {
    const conversation = await this.harness.conversation(toConversationId(conversationId), ctx);
    if (!conversation) return;
    let cursor: Parameters<Conversation["entries"]>[2];
    do {
      const page = await conversation.entries(
        { order, ...(afterId > 0 ? { minEntryId: toEntryId(afterId + 1) } : {}) },
        200,
        cursor,
        ctx,
      );
      for (const entry of page.items) {
        if (entry.conversationId === conversationId) yield entry;
      }
      cursor = page.next;
    } while (cursor !== undefined);
  }

  /**
   * The first bot's first turn right after the user picks the default model in first-run setup,
   * so its greeting arrives without the user writing first. Only while its main channel is empty:
   * it happens once. Returns whether it started.
   */
  async greet(): Promise<boolean> {
    if (this.#greeting) return false;
    this.#greeting = true;
    try {
      const main = await this.main();
      const page = await main.entries({ order: "descending" }, 1, undefined, ctx);
      if (page.items.length > 0) return false;
      await this.send(greetingPrompt(this.record.name), undefined, 0, undefined, { hidden: true });
      return true;
    } catch (error) {
      this.#greeting = false;
      throw error;
    }
  }

  /** What memory extraction reads: the bot's own history and its Forum seats. */
  async memoryConversations(): Promise<{ readonly conversationId: number }[]> {
    return [
      ...(await this.conversations()),
      ...(await this.forumConversations()).map((conversationId) => ({ conversationId })),
    ];
  }

  /** The newest entry id across the main channel, threads and Forum seats (0 for an empty bot). */
  async latestEntryId(): Promise<number> {
    let latest = 0;
    for (const { conversationId } of await this.memoryConversations()) {
      const conversation = await this.harness.conversation(toConversationId(conversationId), ctx);
      const page = await conversation?.entries({ order: "descending" }, 1, undefined, ctx);
      latest = Math.max(latest, page?.items[0]?.id ?? 0);
    }
    return latest;
  }

  /** Every thread, newest first; with `query`, only threads whose title matches every term. */
  threads(query?: string): Promise<ThreadRecord[]> {
    return query?.trim()
      ? this.#registry.searchThreads(this.id, query)
      : this.#registry.listThreads(this.id);
  }
}

function isThreadFork(
  conversation: ConversationRecord,
  mainId: number,
): conversation is ConversationRecord & { parent: NonNullable<ConversationRecord["parent"]> } {
  return conversation.id !== mainId && conversation.parent !== undefined && !conversation.owner;
}

/**
 * Background thread titling. At most one request per thread at a time; the title is written only
 * while the thread is still untitled, so a late or repeated request never overwrites one.
 */
export class ThreadTitles {
  readonly #generator: TitleGenerator;
  readonly #registry: BotRegistry;
  readonly #onReport: (error: unknown) => void;
  readonly #onTitled: (botId: string, conversationId: number) => void;
  readonly #inFlight = new Map<string, Promise<void>>();
  readonly #abort = new AbortController();

  constructor(
    generator: TitleGenerator,
    registry: BotRegistry,
    onReport: (error: unknown) => void = () => {},
    onTitled: (botId: string, conversationId: number) => void = () => {},
  ) {
    this.#generator = generator;
    this.#registry = registry;
    this.#onReport = onReport;
    this.#onTitled = onTitled;
  }

  /** Title the thread from `firstPrompt` unless it already has a title or a request running. */
  request(botId: string, conversationId: number, firstPrompt: string): void {
    const key = `${botId}:${conversationId}`;
    if (this.#abort.signal.aborted || this.#inFlight.has(key) || !firstPrompt.trim()) return;
    const run = (async () => {
      const thread = await this.#registry.getThread(botId, conversationId);
      if (!thread || thread.title) return;
      const title = await this.#generator.generate(firstPrompt, this.#abort.signal, (reply) => {
        void this.#registry.recordUsage(botId, conversationId, "title", replyUsage(reply)).catch(this.#onReport);
      });
      if (await this.#registry.setThreadTitleIfUntitled(botId, conversationId, title)) {
        this.#onTitled(botId, conversationId);
      }
    })()
      .catch((error: unknown) => {
        if (!this.#abort.signal.aborted) this.#onReport(error);
      })
      .finally(() => this.#inFlight.delete(key));
    this.#inFlight.set(key, run);
  }

  /** Resolves once every running title request has settled (tests, shutdown). */
  async idle(): Promise<void> {
    while (this.#inFlight.size) await Promise.all(this.#inFlight.values());
  }

  get busy(): boolean { return this.#inFlight.size > 0; }

  async close(): Promise<void> {
    this.#abort.abort();
    await this.idle();
  }
}

export type BotManagerOptions = {
  /** The shared database. The manager never closes it. */
  readonly db: SqliteDatabase;
  /** Harness options for one bot (models, registry, default agent). */
  readonly harnessOptions: (bot: BotRecord, manager: BotManager) => BotHarnessOptions;
  readonly onBotClosed?: (bot: BotRecord, reason: string) => void;
  /** A bot's harness opened (at startup, on creation, after a restore or a reopen). */
  readonly onBotOpened?: (bot: Bot) => void;
  /** After a soft delete: release runtime resources (containers). Never delete bot data. */
  readonly onBotDeleted?: (bot: BotRecord) => Promise<void>;
  /**
   * After a purge: forget the bot elsewhere and remove its runtime environment and data (container,
   * workspace volume). Returns undefined without an environment; a throw is reported as not removed.
   */
  readonly onBotPurged?: (botId: string) => Promise<EnvironmentPurge | undefined>;
  /** After a restore: bring the bot's runtime environment (container) back up. */
  readonly onBotRestored?: (bot: BotRecord) => Promise<void>;
  /** Thread title generation (`[models.titles]`); threads stay untitled without it. */
  readonly titles?: TitleGenerator;
  readonly onReport?: (error: unknown) => void;
  /** Called once per opened bot with what startup recovery found. */
  readonly onRecovered?: (bot: BotRecord, report: RecoveryReport) => void;
  /** Create the first bot on the first open (the app does; most tests do not). */
  readonly createFirstBot?: boolean;
  /** A bot was created, deleted, restored or moved between teams (pushes a refresh to clients). */
  readonly onBotsChanged?: () => void;
  readonly onGroupsChanged?: () => void;
  /** A thread of this bot was titled (pushes a thread-list refresh to clients). */
  readonly onThreadsChanged?: (botId: string) => void;
  /**
   * Model profiles. With them, each open bot's main channel and threads follow its profile's main
   * model (on open, on `setProfile`, and on every profile change).
   */
  readonly profiles?: ProfileStore;
  /** Server-side log lines (model changes). */
  readonly log?: (message: string) => void;
  /**
   * Main-model usage limits shared by every bot. With it (and profiles), a bot whose main model is
   * out runs its profile's first available fallback, and goes back once the main model resets.
   */
  readonly availability?: ModelAvailability;
  /** A bot's main-model status changed (fallback, paused, returned). */
  readonly onModelStatus?: (botId: string, status: ModelStatus | undefined) => void;
  /** The conversations a bot hears the Forum through; they follow its profile's model too. */
  readonly forumConversations?: (botId: string) => Promise<readonly number[]>;
};

/**
 * A bot's main-model status, for the chat banner. `fallback`: the profile's main model (and maybe
 * earlier fallbacks) is out and `active` runs instead; `paused`: every model in the chain is out
 * (the wire's word; the app says "out of usage", and "paused" only of the Forum);
 * `returned`: back on the main model after a fallback or pause (shown briefly).
 */
export type ModelStatus = {
  readonly kind: "fallback" | "paused" | "returned";
  readonly at: number;
  readonly primary: string;
  readonly active: string;
  /** The limited models, in fallback order (empty for `returned`). */
  readonly limits: readonly LimitEntry[];
};

/** Whether a purge removed the bot's environment (container and workspace volume). */
export type EnvironmentPurge = { readonly removed: boolean; readonly error?: string };

export type PurgeResult = {
  /** Tables of the bot's Pi Durable session that were dropped. */
  readonly tables: number;
  /** Undefined when bots have no environment backend. */
  readonly environment?: EnvironmentPurge;
};

/** How long a `returned` status is reported after the switch back. */
export const RETURNED_STATUS_MS = 10 * 60_000;

/** The hidden input that starts the first bot's first conversation (`Bot.greet`). */
export const greetingPrompt = (name: string) => `[Automatic message from Woven Matter, not written by the user] The user just set up bots: they chose the default model in first-run setup and opened this chat. You are the first bot. Start your first conversation now: one short, friendly, non-technical message.
- Introduce yourself as ${name}: you will help them get set up, and afterwards you can become whatever bot they want.
- Ask what they would like to name you, then, if you do not know their name yet, what they would like to be called. When they answer, rename yourself (rename_bot) and save their name (set_user_name).
- Check settings_status and list_profiles, then say which providers are signed in and which model their bots use by default: the one they chose just now. If you run on a different one, say which. They can change models whenever they like, by asking you or in Settings → Bots → Profiles. If they have other subscriptions or API keys, they can add them in Settings → Subscriptions & API Keys.
- Say that new bots use this default model unless they name a model or profile when they ask for one, and offer to create more bots: ask what they would like help with.
End the message with these two links, each on its own line: [Subscriptions & API Keys](wovenmatter://settings/accounts) and [Bot profiles](wovenmatter://settings/bots/profiles).`;

/** Why a bot can't take a message: its profile has no main model yet. */
export const NO_MODEL_MESSAGE =
  "No model selected yet. Choose one in Settings → Bots → Profiles.";

/** The model a profile runs right now: the first available of main and its fallbacks. */
export function effectiveModel(
  profile: Profile & { readonly main: string },
  availability: ModelAvailability | undefined,
): { readonly model: string; readonly limits: LimitEntry[]; readonly paused: boolean } {
  const limits: LimitEntry[] = [];
  for (const ref of [profile.main, ...(profile.fallbacks ?? [])]) {
    const limit = availability?.limit(ref);
    if (!limit) return { model: ref, limits, paused: false };
    limits.push(limit);
  }
  return { model: profile.main, limits, paused: true };
}

const hasMain = (profile: Profile): profile is Profile & { readonly main: string } =>
  typeof profile.main === "string" && profile.main.length > 0;

/**
 * Hosts every bot in this process. Each opened Harness has scheduling enabled (`resume()`), so
 * its own timers drive sleeping and retried tasks; this replaces Durable Object alarms.
 */
export class BotManager {
  readonly registry: BotRegistry;
  readonly titles: ThreadTitles | undefined;
  readonly #bots = new Map<string, Promise<Bot>>();
  /** Each live bot's assigned profile id (undefined: the default), kept in step with the registry. */
  readonly #assigned = new Map<string, string | undefined>();
  readonly #status = new Map<string, ModelStatus>();
  /** Serializes re-applying every bot's model after a limit is marked or ends. */
  #reapplying: Promise<void> = Promise.resolve();
  #closed = false;

  readonly #options: BotManagerOptions;
  /** The tail of the team changes queued so far (see `#teamChange`). */
  #teams: Promise<unknown> = Promise.resolve();

  private constructor(options: BotManagerOptions) {
    this.#options = options;
    this.registry = new BotRegistry(options.db);
    this.titles = options.titles
      ? new ThreadTitles(options.titles, this.registry, options.onReport, (botId) =>
          options.onThreadsChanged?.(botId),
        )
      : undefined;
  }

  static async open(options: BotManagerOptions): Promise<BotManager> {
    const manager = new BotManager(options);
    await manager.registry.createTables();
    // The first bot and its note are one write. Opening it is like any bot's on every start: a
    // start that fails opens the same bot again next time.
    if (options.createFirstBot && !(await manager.registry.firstBot())) {
      await manager.registry.insertFirstBot(newRecord(FIRST_BOT_NAME));
    }
    options.profiles?.onChange(() => manager.#profilesChanged());
    options.availability?.onChange(() => void manager.#reapplyAll());
    // Live bots only: soft-deleted bots are neither loaded nor recovered.
    for (const record of await manager.registry.list()) await manager.get(record.id);
    return manager;
  }

  list(): Promise<BotRecord[]> {
    return this.registry.list();
  }

  get profiles(): ProfileStore | undefined {
    return this.#options.profiles;
  }

  /** The profile id a bot is assigned (undefined: the default profile). */
  assignedProfile(id: string): string | undefined {
    return this.#assigned.get(id);
  }

  /**
   * Assign a bot a profile (`undefined`: the default). Its main channel and threads switch to the
   * profile's main model from their next request.
   */
  async setProfile(id: string, profileId: string | undefined): Promise<BotRecord> {
    const profiles = this.#options.profiles;
    if (!profiles) throw new Error("model profiles are not available");
    await this.record(id);
    if (profileId !== undefined && !profiles.get(profileId)) {
      throw new NotFoundError(`no profile "${profileId}"`);
    }
    await this.registry.setProfile(id, profileId);
    this.#assigned.set(id, profileId);
    await this.#applyProfile(await this.get(id));
    this.#options.onBotsChanged?.();
    return this.record(id);
  }

  /** The profile a bot runs (undefined without profiles). */
  profileOf(id: string): Profile | undefined {
    return this.#options.profiles?.resolve(this.#assigned.get(id));
  }

  /**
   * Models for a bot's memory extraction, in order: its profile's memory extraction model, then the
   * main model it runs now (a fallback while main is limited), which is also the default when no
   * memory model is set. Limited models are skipped; the extractor tries the next one quietly.
   * Only memory extraction uses this: never chat, subagents or thread titles.
   */
  memoryModels(id: string): string[] {
    const profile = this.profileOf(id);
    if (!profile || !hasMain(profile)) return [];
    const availability = this.#options.availability;
    const candidates = [profile.memoryModel, effectiveModel(profile, availability).model].filter(
      (ref): ref is string => ref !== undefined && availability?.limit(ref) === undefined,
    );
    return [...new Set(candidates)];
  }

  /**
   * The note in front of a turn while a bot answers on a fallback main model because main is
   * limited (`fallbackNote`). With `conversationId`, only when that conversation runs the fallback
   * (subagent children do not).
   */
  async fallbackNote(id: string, conversationId?: number): Promise<string | undefined> {
    const note = this.#noteFor(id);
    if (!note || conversationId === undefined) return note;
    const bot = await this.#bots.get(id)?.catch(() => undefined);
    const conversation = await bot?.harness.conversation(toConversationId(conversationId), ctx);
    const model = conversation ? (await conversation.agent(ctx)).model : undefined;
    const active = this.#status.get(id)?.active;
    return model && `${model.provider}/${model.modelId}` === active ? note : undefined;
  }

  #hasModel(id: string): boolean {
    const profiles = this.#options.profiles;
    return !profiles || hasMain(profiles.resolve(this.#assigned.get(id)));
  }

  #noteFor(id: string): string | undefined {
    const status = this.#status.get(id);
    const limit = status?.limits[0];
    if (status?.kind !== "fallback" || !limit) return undefined;
    return fallbackNote(status.primary, limit.kind, status.active);
  }

  /** A bot's main-model status (fallback, paused, or recently returned); undefined: normal. */
  modelStatus(id: string): ModelStatus | undefined {
    const status = this.#status.get(id);
    if (status?.kind === "returned" && Date.now() - status.at > RETURNED_STATUS_MS)
      return undefined;
    return status;
  }

  /**
   * A request on `ref` hit a usage limit: mark it (for every bot) and move bots running it to their
   * next available fallback. Returns the model `conversationId` runs now when that changed, so the
   * failed request can be retried on it.
   */
  async reportLimit(
    botId: string,
    conversationId: number,
    ref: ModelRef,
    limit: Limit,
  ): Promise<string | undefined> {
    const availability = this.#options.availability;
    if (!availability) return undefined;
    const entry = availability.mark(ref, limit);
    this.#options.log?.(
      `usage limit: ${entry.model} (${entry.account}): ${entry.kind}${entry.resetsAt ? `, resets ${new Date(entry.resetsAt).toISOString()}` : ", reset unknown"}`,
    );
    await this.#reapplyAll();
    const bot = await this.#bots.get(botId)?.catch(() => undefined);
    const conversation = await bot?.harness.conversation(toConversationId(conversationId), ctx);
    const now = conversation ? (await conversation.agent(ctx)).model : undefined;
    if (!now || (now.provider === ref.provider && now.modelId === ref.modelId)) return undefined;
    return `${now.provider}/${now.modelId}`;
  }

  #reapplyAll(): Promise<void> {
    const run = async () => {
      if (this.#closed) return;
      for (const pending of [...this.#bots.values()]) {
        const bot = await pending.catch(() => undefined);
        if (bot) await this.#applyProfile(bot).catch((error) => this.#options.onReport?.(error));
      }
    };
    this.#reapplying = this.#reapplying.then(run, run);
    return this.#reapplying;
  }

  /** Re-apply a bot's model now (a conversation was just created for it). */
  async applyProfile(id: string): Promise<void> {
    await this.#applyProfile(await this.get(id));
  }

  async #applyProfile(bot: Bot): Promise<void> {
    const profiles = this.#options.profiles;
    if (!profiles) return;
    const profile = profiles.resolve(this.#assigned.get(bot.id));
    // No main model yet: nothing to apply until the user picks one.
    if (!hasMain(profile)) return;
    const effective = effectiveModel(profile, this.#options.availability);
    const changed = await bot.applyModel(parseModelRef(effective.model), profile.reasoning);
    if (changed) {
      this.#options.log?.(
        `bot "${bot.record.name}": profile "${profile.id}", main model ${effective.model}${effective.model === profile.main ? "" : ` (fallback for ${profile.main})`}, reasoning ${profile.reasoning} (${changed} conversation(s) updated)`,
      );
    }
    this.#updateStatus(bot, profile, effective);
  }

  #updateStatus(
    bot: Bot,
    profile: Profile & { readonly main: string },
    effective: ReturnType<typeof effectiveModel>,
  ): void {
    const previous = this.#status.get(bot.id);
    const kind = effective.paused
      ? "paused"
      : effective.model !== profile.main
        ? "fallback"
        : previous && previous.kind !== "returned"
          ? "returned"
          : undefined;
    if (!kind) return;
    const key = (status: Pick<ModelStatus, "kind" | "active" | "limits">) =>
      `${status.kind} ${status.active} ${status.limits.map((limit) => `${limit.model}@${limit.at}`).join(",")}`;
    const next: ModelStatus = {
      kind,
      at: Date.now(),
      primary: profile.main,
      active: effective.model,
      limits: kind === "returned" ? [] : effective.limits,
    };
    if (previous && key(previous) === key(next)) return;
    if (kind === "returned" && previous?.kind === "returned") return;
    this.#status.set(bot.id, next);
    this.#options.log?.(
      `bot "${bot.record.name}": ${kind === "paused" ? `out of usage (${profile.main} and every fallback are out)` : kind === "fallback" ? `on fallback ${effective.model} (${profile.main} is out)` : `back on ${profile.main}`}`,
    );
    this.#options.onModelStatus?.(bot.id, next);
  }

  /** After any profile change: deleted profiles fall back to the default, then models re-apply. */
  async #profilesChanged(): Promise<void> {
    const profiles = this.#options.profiles;
    if (!profiles || this.#closed) return;
    for (const [id, profileId] of this.#assigned) {
      if (profileId !== undefined && !profiles.get(profileId)) this.#assigned.set(id, undefined);
    }
    for (const record of [
      ...(await this.registry.list()),
      ...(await this.registry.listDeleted()),
    ]) {
      if (record.profile && !profiles.get(record.profile)) {
        await this.registry.clearProfile(record.profile);
      }
    }
    for (const pending of [...this.#bots.values()]) {
      const bot = await pending.catch(() => undefined);
      if (bot) await this.#applyProfile(bot).catch((error) => this.#options.onReport?.(error));
    }
    this.#options.onBotsChanged?.();
  }

  /** The bot made at first start, while it is live: the one onboarding greets with. */
  async firstBot(): Promise<BotRecord | undefined> {
    const id = await this.registry.firstBot();
    return id ? this.registry.get(id) : undefined;
  }

  /** A live bot's record, or a NotFoundError. */
  async record(id: string): Promise<BotRecord> {
    const record = await this.registry.get(id);
    if (!record) throw new NotFoundError(`no bot ${id}`);
    return record;
  }

  /**
   * Create a bot, last in the list. With `managerId` it joins that bot's team (and group).
   * `createdBy` is the bot that asked for it (an agent tool): a bot created by a manager or a team
   * member joins that team.
   */
  async create(
    name: string,
    options: { readonly managerId?: string; readonly createdBy?: string } = {},
  ): Promise<BotRecord> {
    const record = await this.#teamChange(async () => {
      let managerId = options.managerId;
      if (managerId === undefined && options.createdBy) {
        const creator = await this.record(options.createdBy);
        managerId = creator.manager ? creator.id : creator.managerId;
      }
      if (managerId !== undefined) await this.#requireLead(managerId);
      const record = newRecord(name, managerId);
      await this.registry.insert(record);
      return record;
    });
    await this.#start(record.id);
    this.#options.onBotsChanged?.();
    // As stored: its group comes from its manager.
    return this.record(record.id);
  }

  /** Opens a newly stored bot and its main channel. */
  async #start(id: string): Promise<void> {
    try {
      const bot = await this.get(id);
      await bot.main();
    } catch (error) {
      // A half-created bot is soft-deleted like any other; its tables stay until the user purges it.
      await this.delete(id).catch(() => {});
      throw error;
    }
  }

  /** The open bot, opening (or reopening after a failure) its Harness on demand. */
  get(id: string): Promise<Bot> {
    if (this.#closed) return Promise.reject(new Error("bot manager is closed"));
    let bot = this.#bots.get(id);
    if (!bot) {
      bot = this.#open(id);
      this.#bots.set(id, bot);
      bot.catch(() => this.#bots.delete(id));
    }
    return bot;
  }

  async #open(id: string): Promise<Bot> {
    const record = await this.registry.get(id);
    if (!record) {
      // Soft-deleted bots are never opened, so never recovered or messaged.
      if (await this.registry.deletedAt(id)) throw new NotFoundError(`bot ${id} was deleted`);
      throw new NotFoundError(`no bot ${id}`);
    }
    const storage = await SqliteStorage.open(sharedDatabaseView(this.#options.db), {
      prefix: record.prefix,
    });
    this.#assigned.set(id, record.profile);
    const { attach, ...options } = this.#options.harnessOptions(record, this);
    const harness = await Harness.open(storage, options, ctx);
    attach?.(harness);
    const bot = new Bot(
      record,
      harness,
      this.registry,
      this.titles,
      () => this.#noteFor(id),
      () => this.#hasModel(id),
    );
    const seats = this.#options.forumConversations;
    if (seats) bot.forumConversations = () => seats(id);
    let report: RecoveryReport;
    try {
      report = await this.#recover(bot);
    } catch (error) {
      await harness.close(ctx).catch(() => {});
      throw error;
    }
    void harness.closed.then((end) => {
      const current = this.#bots.get(id);
      void current?.then((bot) => {
        if (bot.harness === harness) this.#bots.delete(id);
      });
      this.#options.onBotClosed?.(record, end.kind);
    });
    this.#options.onRecovered?.(record, report);
    this.#options.onBotOpened?.(bot);
    return bot;
  }

  /**
   * After a restart or crash: reconcile the thread registry with the stored forks, inspect live
   * work, then resume scheduling so interrupted runs and queued input continue. Pi Durable's open
   * already reconciled interrupted invocations; `resume()` lets them run again.
   */
  async #recover(bot: Bot): Promise<RecoveryReport> {
    // `#open` rejects soft-deleted bots before a harness exists, so they never reach recovery.
    const { harness } = bot;
    const threads = await bot.reconcileThreads();
    const live = await harness.inspect(ctx);
    const resumed = new Set<number>();
    for (const submission of live.submissions) resumed.add(submission.conversationId);
    for (const task of live.tasks) resumed.add(task.record.conversationId);
    // Reconciled threads and Forum seats must run the current profile from their first recovered request.
    await this.#applyProfile(bot);
    harness.resume();
    const retitledThreads: number[] = [];
    if (this.titles) {
      for (const thread of await this.registry.listThreads(bot.id)) {
        if (thread.title || threads.missingThreads.includes(thread.conversationId)) continue;
        const first = await bot.firstUserText(thread.conversationId);
        if (!first) continue;
        this.titles.request(bot.id, thread.conversationId, first);
        retitledThreads.push(thread.conversationId);
      }
    }
    return { ...threads, resumedConversations: [...resumed], retitledThreads };
  }

  /**
   * Soft-delete a bot. Only the user deletes bots (the WebSocket `bots.delete` request); no agent
   * or orchestrator tool may call this. The registry row is marked deleted first, so no new open
   * can start, then the in-memory harness is closed and evicted and the bot's runtime environment
   * released. Its tables, threads and data stay in the database, so `restore()` can bring it back
   * (from Settings → Bots → Deleted bots); only the user's explicit `purge()` removes it for good.
   */
  async delete(id: string): Promise<boolean> {
    const record = await this.registry.get(id);
    if (!record) return false;
    // Deleting a manager breaks up its team; a deleted bot comes back on no team. Deleting the
    // orchestrator bot just clears the slot.
    if (!(await this.#teamChange(() => this.registry.deleteBot(id)))) return false;
    this.#options.onBotsChanged?.();
    const open = this.#bots.get(id);
    this.#bots.delete(id);
    if (open) {
      const bot = await open.catch(() => undefined);
      if (bot) await bot.harness.close(ctx);
    }
    await this.#options.onBotDeleted?.(record).catch((error: unknown) => {
      this.#options.log?.(`bot ${id}: deleted; environment stop failed: ${String(error)}`);
    });
    return true;
  }

  /** Soft-deleted bots, for the user's Settings → Bots → Deleted bots. User-only, like `delete`. */
  listDeleted(): Promise<DeletedBotRecord[]> {
    return this.registry.listDeleted();
  }

  /**
   * Permanently remove a soft-deleted bot: the user's explicit "Delete permanently" in Settings →
   * Bots → Deleted bots (`bots.purge`); no agent or orchestrator tool may call this. Live bots are
   * refused. The database part (registry row, threads, every table of its Pi
   * Durable session) is one transaction; then `onBotPurged` removes its container and workspace
   * volume. An environment failure does not undo the data purge; it is reported in the result.
   */
  async purge(id: string): Promise<PurgeResult> {
    if (this.#closed) throw new Error("bot manager is closed");
    if (await this.registry.get(id)) {
      throw new BotRuleError("only deleted bots can be deleted permanently; delete it first");
    }
    const tables = await this.registry.purge(id);
    if (!tables) throw new NotFoundError(`no deleted bot ${id}`);
    this.#bots.delete(id);
    this.#assigned.delete(id);
    this.#status.delete(id);
    let environment: EnvironmentPurge | undefined;
    try {
      environment = await this.#options.onBotPurged?.(id);
    } catch (error) {
      environment = {
        removed: false,
        error: error instanceof Error ? error.message : String(error),
      };
    }
    this.#options.log?.(
      `bot ${id}: purged (${tables.length} tables)${environment && !environment.removed ? `; environment not removed: ${environment.error}` : ""}`,
    );
    this.#options.onBotsChanged?.();
    this.#options.onGroupsChanged?.();
    return { tables: tables.length, ...(environment ? { environment } : {}) };
  }

  /**
   * Restore a soft-deleted bot (user-only: no agent or orchestrator tool may call this). Clears
   * `deleted_at`, then opens the bot as on a normal load: its history and threads are intact, it
   * goes through startup recovery, and its environment is re-acquired lazily through
   * `harnessOptions`. Returns undefined for an unknown or live bot.
   */
  async restore(id: string): Promise<BotRecord | undefined> {
    if (this.#closed) throw new Error("bot manager is closed");
    if (!(await this.registry.restore(id))) return undefined;
    const bot = await this.get(id);
    await this.#options.onBotRestored?.(bot.record);
    this.#options.onBotsChanged?.();
    return this.record(id);
  }

  /**
   * A bot that can lead a team: any live bot that is not on a team itself (teams are one level
   * deep). It becomes the team's manager when the first bot joins.
   */
  async #requireLead(id: string): Promise<BotRecord> {
    const lead = await this.record(id);
    if (lead.managerId) {
      const above = await this.registry.get(lead.managerId);
      throw new BotRuleError(
        `${lead.name} is on ${above?.name ?? "another bot"}'s team; teams are one level deep`,
      );
    }
    return lead;
  }

  /**
   * Put a bot on `managerId`'s team, or off any team with `undefined`. Joining puts it in its
   * manager's group. Teams are one level deep: a bot that manages a team cannot join one, and a
   * team member cannot have one. A bot manages a team exactly while someone is on it.
   */
  setTeam(id: string, managerId: string | undefined): Promise<BotRecord> {
    return this.#teamChange(() => this.#setTeam(id, managerId));
  }

  async #setTeam(id: string, managerId: string | undefined): Promise<BotRecord> {
    const record = await this.record(id);
    if (managerId !== undefined) {
      if (managerId === id) throw new BotRuleError("a bot cannot be on its own team");
      if (record.orchestrator) {
        throw new BotRuleError(
          `${record.name} is the orchestrator, above every team; clear it first`,
        );
      }
      if (record.manager) {
        throw new BotRuleError(
          `${record.name} manages a team; move its members off or hand the team to one of them first`,
        );
      }
      await this.#requireLead(managerId);
    }
    if (managerId === record.managerId) return record;
    await this.registry.setTeam(id, managerId);
    this.#options.onBotsChanged?.();
    return this.record(id);
  }

  /**
   * Give a team a new manager: `newManagerId` leaves any team it is on, takes the team's group and
   * place in the list and every member, and the old manager stays on the team as a member (unless
   * it is the orchestrator, which is never on a team).
   */
  replaceManager(managerId: string, newManagerId: string): Promise<BotRecord> {
    return this.#teamChange(async () => {
      const old = await this.record(managerId);
      if (!old.manager) throw new BotRuleError(`${old.name} does not manage a team`);
      const next = await this.record(newManagerId);
      if (next.id === old.id) return old;
      if (next.manager) throw new BotRuleError(`${next.name} already manages a team`);
      if (old.orchestrator) {
        // The orchestrator never joins a team, so someone else must stay on it.
        const others = (await this.registry.list()).filter(
          (bot) => bot.managerId === old.id && bot.id !== next.id,
        );
        if (!others.length) {
          throw new BotRuleError(
            `${next.name} would lead an empty team: ${old.name} is the orchestrator and cannot join it`,
          );
        }
      }
      await this.registry.replaceManager(old.id, next.id, !old.orchestrator);
      this.#options.onBotsChanged?.();
      return this.record(next.id);
    });
  }

  /**
   * Team changes run one at a time: each reads the teams, checks the one-level rule and writes,
   * so two at once can never both pass the checks and leave a team two levels deep.
   */
  #teamChange<T>(work: () => Promise<T>): Promise<T> {
    const run = this.#teams.then(work, work);
    this.#teams = run.catch(() => {});
    return run;
  }

  /**
   * Make a bot the orchestrator (it leaves any team it was on; a team it manages stays), replacing the
   * current one, which becomes a normal bot and keeps its team. `undefined` clears the slot.
   * Returns the new orchestrator.
   */
  setOrchestrator(id: string | undefined): Promise<BotRecord | undefined> {
    return this.#teamChange(async () => {
      if (id !== undefined) await this.record(id);
      await this.registry.setOrchestrator(id);
      this.#options.onBotsChanged?.();
      return id === undefined ? undefined : this.record(id);
    });
  }

  listGroups() {
    return this.registry.listGroups();
  }

  async createGroup(name: string) {
    const group = await this.registry.createGroup(checkName(name));
    this.#options.onGroupsChanged?.();
    return group;
  }

  async renameGroup(id: string, name: string) {
    const group = await this.registry.renameGroup(id, checkName(name));
    this.#options.onGroupsChanged?.();
    return group;
  }

  async deleteGroup(id: string) {
    await this.registry.deleteGroup(id);
    this.#options.onGroupsChanged?.();
    this.#options.onBotsChanged?.();
  }

  async reorderGroups(ids: readonly string[]) {
    const groups = await this.registry.reorderGroups(ids);
    this.#options.onGroupsChanged?.();
    return groups;
  }

  /** Move a bot to a group (null: none). Its team comes with it; a team member moves with its manager. */
  setGroup(id: string, groupId: string | null): Promise<BotRecord> {
    return this.#teamChange(() => this.#setGroup(id, groupId));
  }

  async #setGroup(id: string, groupId: string | null): Promise<BotRecord> {
    const record = await this.record(id);
    if (record.managerId) {
      const lead = await this.registry.get(record.managerId);
      throw new BotRuleError(
        `${record.name} is on ${lead?.name ?? "another bot"}'s team; move ${lead?.name ?? "its manager"} to move it`,
      );
    }
    if (
      groupId !== null &&
      !(await this.registry.listGroups()).some((group) => group.id === groupId)
    )
      throw new NotFoundError("no such group");
    await this.registry.setGroup(id, groupId);
    this.#options.onGroupsChanged?.();
    this.#options.onBotsChanged?.();
    return this.record(id);
  }

  /** Put every live bot in the order of `ids` (each exactly once): the order the sidebar and Settings show. */
  async reorder(ids: readonly string[]): Promise<BotRecord[]> {
    await this.registry.reorder(ids);
    this.#options.onBotsChanged?.();
    return this.list();
  }

  /** Rename a bot. Roles never change a name. */
  async rename(id: string, name: string): Promise<BotRecord> {
    const record = await this.record(id);
    const trimmed = checkName(name);
    if (trimmed !== record.name) {
      await this.registry.rename(id, trimmed);
      const open = await this.#bots.get(id)?.catch(() => undefined);
      if (open) open.record = { ...open.record, name: trimmed };
      this.#options.onBotsChanged?.();
    }
    return this.record(id);
  }

  /**
   * Live runs across every open bot: queued submissions plus running tasks, from Pi Durable's
   * inspection. A failed inspection is never treated as idle.
   */
  async activeWork(): Promise<number> {
    let count = 0;
    for (const pending of [...this.#bots.values()]) {
      const bot = await pending.catch(() => undefined);
      if (!bot) continue;
      const live = await bot.harness.inspect(ctx);
      count += live.submissions.length + live.tasks.length;
    }
    return count;
  }

  async close(): Promise<void> {
    this.#closed = true;
    await this.titles?.close();
    const bots = [...this.#bots.values()];
    this.#bots.clear();
    for (const pending of bots) {
      const bot = await pending.catch(() => undefined);
      if (bot) await bot.harness.close(ctx);
    }
  }
}
