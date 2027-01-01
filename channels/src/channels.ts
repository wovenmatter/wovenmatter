import { randomUUID } from "node:crypto";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  AgentDoc,
  type Conversation,
  type ConversationRecord,
  configure,
  type EntryRecord,
  Harness,
  type InputSubmissionDraft,
} from "@earendil-works/pi-durable";
import { type SqliteDatabase, SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { type ChannelHarnessOptions, defaultAgent } from "./agent.ts";
import { type MessageFiles, untilAborted } from "./attachments.ts";
import { type ModelRef, type Profile, parseModelRef, type Reasoning } from "./config.ts";
import { GOAL_WAIT, messageSent, setGoal, stopGoals } from "./goals.ts";
import { conversationId as toConversationId, entryId as toEntryId } from "./ids.ts";
import { fallbackNote, type Limit, type LimitEntry, type ModelAvailability } from "./limits.ts";
import { contextNote } from "./message-context.ts";
import type { ProfileStore } from "./profiles.ts";
import type { ChannelConversation, MessageRouting } from "./protocol.ts";
import { sharedDatabaseView, transactionView } from "./storage/database.ts";
import {
  type ChannelRecord,
  ChannelRegistry,
  CHANNELS_TABLE,
  channelPrefix,
  type DeletedChannelRecord,
  type ThreadRecord,
} from "./storage/registry.ts";
import type { TitleGenerator } from "./titles.ts";
import { displayEntry, type MessageSender } from "./transcript.ts";

const ctx = BACKGROUND_CONTEXT;

/** What `ChannelManager` found and repaired when it opened a channel after a restart or crash. */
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

/** A thread that is not there, or not any more. */
export class ThreadNotFoundError extends NotFoundError {}

/** A message that reached its conversation after the time it was good until (`expiresAt`): not sent. */
export class MessageExpired extends Error {}

/** A channel stopped for a move, one in the Trash, and one that is not on this machine. */
export type NotRunning = "moving" | "deleted" | "unknown";

/** A request that breaks a channel rule. */
export class ChannelRuleError extends Error {
  override name = "ChannelRuleError";
}

/** A new channel's record, under a new id. */
function newRecord(name: string): ChannelRecord {
  const id = randomUUID();
  return {
    id,
    name: checkName(name),
    prefix: channelPrefix(id),
    createdAt: new Date().toISOString(),
  };
}

/** A channel name: trimmed, 1-80 characters. */
function checkName(name: string): string {
  const trimmed = name.trim();
  if (!trimmed) throw new Error("channel name is required");
  if (trimmed.length > 80) throw new Error("channel name is too long");
  return trimmed;
}

/** One channel: one Pi Durable session (Harness) over its prefixed tables in the shared database. */
export class Channel {
  /** The record as of opening, with the name kept current on rename. */
  record: ChannelRecord;
  readonly harness: Harness;
  /**
   * Grows with each message taken from an app. What the channel says is queued carries it as it was then, and the
   * answer to a send as that message made it, so the app knows whether the one can be from before the other. It
   * starts at the time, to go on growing when the channel is opened again.
   */
  revision = Date.now();
  readonly #registry: ChannelRegistry;
  readonly #titles: ThreadTitles | undefined;
  readonly #note: () => string | undefined;
  readonly #hasModel: () => boolean;
  /** Set before greet's first await: two setMainModel calls can't both greet. */
  #greeting = false;
  /** Per conversation, the machine the person sent its latest message from (`sendingMachine`). */
  readonly #sendingMachines = new Map<number, string>();
  /** What the next stop of each conversation ends: the messages still reading their files. */
  readonly #stops = new Map<number, AbortController>();
  /** Deleted threads whose work is being stopped, so may still write entries. */
  readonly #stopping = new Set<number>();
  /** The deleted threads that write no more, and the newest entry of them all. */
  readonly #ended = new Set<number>();
  #endedAt = 0;
  /** The send, deletion or close under way (`#inTurn`). */
  #turn: Promise<unknown> = Promise.resolve();
  constructor(
    record: ChannelRecord,
    harness: Harness,
    registry: ChannelRegistry,
    titles?: ThreadTitles,
    /** The fallback note for new turns while the channel runs a fallback main model. */
    note: () => string | undefined = () => undefined,
    /** False while the channel's profile has no main model: messages are refused. */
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

  /** The main chat: the session's root conversation, one long-lived conversation. */
  main(): Promise<Conversation> {
    return this.harness.root(ctx);
  }

  /**
   * Point the main chat and every thread at `model` (a profile's main model)
   * at `reasoning`. Conversations already on both are left alone; a change
   * applies from each one's next request. Returns how many conversations changed.
   */
  async applyModel(model: ModelRef, reasoning: Reasoning): Promise<number> {
    const ids = [(await this.main()).id];
    for (const thread of await this.#registry.listThreads(this.id)) {
      ids.push(toConversationId(thread.conversationId));
    }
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

  /** Resolve a chat on this channel. Only a reply can fall back after a thread disappears. */
  async conversation(conversationId?: number, routing?: MessageRouting): Promise<Conversation> {
    const main = await this.main();
    if (conversationId === undefined || (conversationId === main.id && routing !== "thread")) return main;
    const thread = await this.#registry.getThread(this.id, conversationId);
    const conversation = thread && (await this.harness.conversation(toConversationId(conversationId), ctx));
    if (conversation) return conversation;
    if (routing === "reply") return main;
    throw new ThreadNotFoundError(`no thread ${conversationId} on channel "${this.record.name}" (${this.id})`);
  }

  /**
   * The chat a tool call or message comes from, as it is now. A deleted thread is none, and never taken
   * for the main chat: what is left of its work may not act for the channel.
   */
  async chat(id: number): Promise<ChannelConversation> {
    if (id === (await this.main()).id) return { id };
    const thread = await this.#registry.getThread(this.id, id);
    if (thread) return { id, threadTitle: thread.title || "Untitled thread" };
    throw new NotFoundError("this thread was deleted, so its work can no longer use tools");
  }

  /** Where the most recent message from this channel to this chat came from. */
  async replyTo(conversationId: number, channelId: string): Promise<number | undefined> {
    for await (const entry of this.ownEntries(conversationId, 0, "descending")) {
      const data = entry.data;
      if (entry.kind !== "channel.input" || !data || typeof data !== "object" || Array.isArray(data)) continue;
      const sender = data.fromChannel;
      if (!sender || typeof sender !== "object" || Array.isArray(sender) || sender.channelId !== channelId) continue;
      return typeof sender.conversationId === "number" ? sender.conversationId : undefined;
    }
    return undefined;
  }

  /**
   * Round metadata belongs to the placed input, not a later queued follow-up. Any conversation of
   * the channel may ask: an input that is not a channel's message starts at round 0.
   */
  async round(conversationId: number): Promise<number> {
    const conversation = await this.harness.conversation(toConversationId(conversationId), ctx);
    if (!conversation) throw new NotFoundError(`no conversation ${conversationId} on channel ${this.id}`);
    let cursor: import("@earendil-works/pi-durable").Cursor | undefined;
    do {
      const page = await conversation.entries({ order: "descending" }, 100, cursor, ctx);
      for (const entry of page.items) {
        if (!entry.model?.some((message) => message.role === "user")) continue;
        const data = entry.data;
        const round =
          data && typeof data === "object" && !Array.isArray(data) ? data.round : undefined;
        return entry.kind === "channel.input" &&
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
   * Sends and thread deletions, one at a time: a message is either in its thread before the deletion
   * is recorded, and stopped with it, or finds the thread gone. Closing for a move takes its turn too,
   * so no deletion is recorded here once the channel was copied.
   */
  #inTurn<T>(work: () => Promise<T>): Promise<T> {
    const run = this.#turn.then(work);
    this.#turn = run.catch(() => {});
    return run;
  }

  /**
   * Send a message to the main chat or a thread: a user message (round 0), or with `round` a
   * channel-to-channel message. While the channel works, it steers that turn, joining it after the current
   * tool round. The first message of an untitled thread also starts its title generation,
   * as Woven titles a conversation from its first prompt. While the channel runs a fallback main model,
   * the stored input starts with the fallback note (the chat hides it). `repeated`: it was already
   * there. `acceptedAt`: when a message with a `requestId` was added, as saved with it.
   */
  async send(
    text: string,
    conversationId?: number,
    round = 0,
    context?: string,
    options: {
      readonly hidden?: boolean;
      readonly routing?: MessageRouting;
      /** The channel and chat a channel-to-channel message came from, for routing replies. */
      readonly fromChannel?: { readonly channelId: string; readonly conversationId?: number };
      /** An agent sent it: the chat and the library say so. */
      readonly from?: MessageSender;
      /** Throws `ConversationBusy` while the conversation works, instead of steering it. */
      readonly whenBusy?: "reject";
      /**
       * Names this message: sent again to the same conversation with the same id, it is the one
       * already there, and changes nothing. Pi Durable keeps it with the message, in the channel's own tables.
       */
      readonly requestId?: string;
      /** Throws `MessageExpired` instead of sending it after this time, in epoch milliseconds. */
      readonly expiresAt?: number;
      /** Throws instead of sending it: read in the commit that sends it. */
      readonly check?: () => Promise<void>;
      /** The machine whose app the person sent it from (`sendingMachine`). */
      readonly fromMachine?: string;
      /** Reads the files the person attached: what the model gets, and the references the entry keeps. */
      readonly files?: () => Promise<MessageFiles>;
      /**
       * The app's own name for the message, kept in its entry. Sent again with it, as when the reply to the
       * first was lost, it is the one already there or queued. One a stop withdrew is not there: it is sent.
       */
      readonly clientId?: string;
    } = {},
  ) {
    // A message's files are read before its turn: that can take a while, and a deletion does not wait for it.
    let files: MessageFiles | undefined;
    let stopped: AbortSignal | undefined;
    if (options.files) {
      const { id } = await this.conversation(conversationId, options.routing);
      const stop = this.#stops.get(id) ?? new AbortController();
      this.#stops.set(id, stop);
      stopped = stop.signal;
      files = await untilAborted(options.files, stopped);
    }
    return this.#inTurn(async () => {
      const conversation = await this.conversation(conversationId, options.routing);
      if (!this.#hasModel()) throw new Error(NO_MODEL_MESSAGE);
      // A just-chosen model reaches each channel's conversations a moment after the profile saves.
      if (!(await conversation.agent(ctx)).model) throw new Error(NO_MODEL_MESSAGE);
      stopped?.throwIfAborted();
      const note = this.#note();
      // Each note ends in a blank line, also with no text after it: the chat hides it by that.
      const notes = [note, round === 0 && context ? contextNote(context) : undefined].filter(Boolean);
      const words = notes.map((line) => `${line}\n\n`).join("") + text;
      const draft: InputSubmissionDraft = {
        type: "input",
        content: files
          ? [...(words ? [{ type: "text" as const, text: words }] : []), ...files.images, ...files.blocks]
          : words,
        whenBusy: options.whenBusy ?? "steer",
        // Hidden inputs reach the model but never the chat (transcript.ts).
        entry: {
          kind: "channel.input",
          data: {
            round,
            ...(options.hidden ? { hidden: true } : {}),
            ...(options.from ? { from: { ...options.from } } : {}),
            ...(options.fromChannel ? { fromChannel: { ...options.fromChannel } } : {}),
            // The chat and the library copy show these, in place of the blocks the model gets.
            ...(files ? { attachments: files.attachments.map((attachment) => ({ ...attachment })) } : {}),
            ...(options.clientId ? { clientId: options.clientId } : {}),
          },
        },
      };
      // What decides whether it is sent is read in the commit that sends it, however long that waited.
      const { id, repeated, entry, revision } = await conversation.commit(async (tx) => {
        let requestId = options.requestId ?? options.clientId;
        while (requestId) {
          const sent = await tx.submissionByRequest(conversation.id, requestId);
          if (!sent) break;
          const withdrawn = sent.status === "unanswered" && sent.entry === undefined;
          if (options.requestId || !withdrawn) {
            return { id: sent.id, repeated: true, entry: sent.entry, revision: ++this.revision };
          }
          // A request id is taken for good, so sent again after that, it gets the next.
          requestId += "+";
        }
        await options.check?.();
        // Last: what comes before can take a while.
        if (options.expiresAt !== undefined && Date.now() > options.expiresAt) throw new MessageExpired();
        const id = await conversation.admit(tx, { ...draft, ...(requestId ? { requestId } : {}) });
        await messageSent(tx, conversation.id, round === 0 && !options.from && !options.fromChannel && !options.hidden);
        // Before the turn can call a tool. One that is not sent leaves it: the running turn still answers the message before.
        if (options.fromMachine) this.#sendingMachines.set(conversation.id, options.fromMachine);
        else this.#sendingMachines.delete(conversation.id);
        // Before the commit, so nothing that sees the message says less.
        return { id, repeated: false, entry: undefined, revision: ++this.revision };
      }, ctx);
      const acceptedAt = options.requestId
        ? await conversation.commit(async (tx) => {
            const entry = (await tx.submission(id))?.entry;
            return entry === undefined ? undefined : (await tx.entry(entry))?.model?.[0]?.timestamp;
          }, ctx)
        : undefined;
      const submission = await this.harness.submission(id, ctx);
      if (!submission) throw new Error(`no submission ${id} on channel ${this.id}`);
      const main = await this.main();
      if (!repeated && conversation.id !== main.id && text.trim()) this.#titles?.request(this.id, conversation.id, text);
      return { conversation, submission, repeated, entry, revision, acceptedAt };
    });
  }

  /**
   * The person sets the goal of the main chat or a thread, in place of any earlier one, or with undefined
   * clears it (`goals.ts`). A turn it starts is a message's in every other way.
   */
  async setGoal(goal: string | undefined, conversationId?: number, fromMachine?: string): Promise<Conversation> {
    return this.#inTurn(async () => {
      const conversation = await this.conversation(conversationId);
      if (goal && (!this.#hasModel() || !(await conversation.agent(ctx)).model)) throw new Error(NO_MODEL_MESSAGE);
      if (await setGoal(conversation, goal, ctx)) {
        if (fromMachine) this.#sendingMachines.set(conversation.id, fromMachine);
        else this.#sendingMachines.delete(conversation.id);
      }
      if (goal && conversation.id !== (await this.main()).id) this.#titles?.request(this.id, conversation.id, goal);
      return conversation;
    });
  }

  /**
   * The machine whose app the person sent a conversation's latest message from, so the turn that
   * answers it uses that Mac's Woven browser window. Any other message (from a channel, a session or a
   * schedule) clears it. Kept in memory only.
   */
  sendingMachine(conversationId: number): string | undefined {
    return this.#sendingMachines.get(conversationId);
  }

  /**
   * Stop the main chat's or a thread's reply with Pi Durable's `Conversation.abort()`: queued
   * follow-ups are withdrawn (settled unanswered, never placed), the run and its tools and
   * subagents are aborted, and this resolves once the conversation is idle. A committed partial
   * reply stays in the transcript as an aborted assistant entry. Background work (compaction) is
   * left alone. A message still reading its files is not sent. A no-op on an idle conversation. Its goal
   * goes on only once the person writes.
   */
  async abort(conversationId?: number): Promise<Conversation> {
    const conversation = await this.conversation(conversationId);
    this.#stops.get(conversation.id)?.abort(new Error("Stopped before the message was sent."));
    this.#stops.delete(conversation.id);
    await stopGoals(this.harness, [conversation.id], ctx);
    await conversation.abort(ctx);
    return conversation;
  }

  /**
   * Delete one of this channel's threads (never the main chat) and stop all its work. The deletion is
   * recorded first: from then on nothing can send to the thread, and every push to the library names
   * it as deleted. `stopped` resolves once its work has stopped, which a slow tool may hold up; if that
   * fails, deleting it again or the channel's next open (`stopDeletedThreads`), here or where it moved,
   * finishes it. Pi Durable keeps the conversation's entries; nothing lists or mirrors it again.
   */
  async deleteThread(conversationId: number): Promise<{ readonly stopped: Promise<void> }> {
    await this.#inTurn(async () => {
      const main = await this.main();
      if (conversationId === main.id) throw new ChannelRuleError("the main chat cannot be deleted");
      this.#stopping.add(conversationId);
      if (!(await this.#registry.deleteThread(this.id, conversationId))) {
        this.#stopping.delete(conversationId);
        throw new NotFoundError(`no thread ${conversationId} on channel "${this.record.name}" (${this.id})`);
      }
    });
    return { stopped: this.#stop(conversationId) };
  }

  async #stop(conversationId: number): Promise<void> {
    this.#stopping.add(conversationId);
    const conversation = await this.harness.conversation(toConversationId(conversationId), ctx);
    if (conversation) await setGoal(conversation, undefined, ctx);
    await conversation?.abort(ctx, { background: true });
    this.#stopping.delete(conversationId);
  }

  /** Closes the channel after the send or deletion under way; a later one is refused. */
  close(): Promise<void> {
    return this.#inTurn(() => this.harness.close(ctx));
  }

  /**
   * Stops what is left running in threads whose deletion was cut short, once `from` resolves: a stop
   * sets the whole channel's interrupted work going. Returns those of `live`.
   */
  async stopDeletedThreads(
    live: ReadonlySet<number>,
    from: Promise<void>,
    onError: (error: unknown) => void,
  ): Promise<Set<number>> {
    const left = new Set([...(await this.#registry.deletedThreads(this.id)).keys()].filter((id) => live.has(id)));
    // Not waited for: a tool slow to stop must not keep the channel closed.
    for (const id of left) {
      this.#stopping.add(id);
      void from.then(() => this.#stop(id)).catch(onError);
    }
    return left;
  }

  /**
   * Fork a thread off any message of the main chat or another thread. The fork inherits the
   * context up to and including `entryId` as is: no compaction, no rewriting. A thread starts
   * untitled; its title is generated later from the first message unless the person names it first.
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
        // Pi rewinds the agent along with the history. The channel's profile
        // applies now, even when this message predates a profile change.
        init: async (tx, id) => {
          const { model, thinkingLevel } = await tx.doc(AgentDoc, parent.id);
          await configure(tx, id, { model: model ?? null, thinkingLevel: thinkingLevel ?? null });
        },
      },
      ctx,
    );
    const record: ThreadRecord = {
      channelId: this.id,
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
        channelId: this.id,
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

  /** The channel's own history: the main chat, then every thread (newest first) with its title. */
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
   * The first channel's first turn right after the user picks the default model in first-run setup,
   * so its greeting arrives without the user writing first. Only while its main chat is empty:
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

  /** What memory extraction reads: the channel's own history. */
  async memoryConversations(): Promise<{ readonly conversationId: number }[]> {
    return this.conversations();
  }

  /**
   * The newest entry id across the main chat and threads (0 for an empty channel). `withDeleted`
   * counts deleted threads too, so it never goes back.
   */
  async latestEntryId({ withDeleted = false } = {}): Promise<number> {
    let latest = 0;
    for (const { conversationId } of await this.memoryConversations()) {
      latest = Math.max(latest, await this.#newestEntry(conversationId));
    }
    if (!withDeleted) return latest;
    for (const conversationId of (await this.#registry.deletedThreads(this.id)).keys()) {
      // Read once each after it stopped: the list only grows.
      if (this.#ended.has(conversationId)) continue;
      const ended = !this.#stopping.has(conversationId);
      const newest = await this.#newestEntry(conversationId);
      latest = Math.max(latest, newest);
      if (!ended) continue;
      this.#ended.add(conversationId);
      this.#endedAt = Math.max(this.#endedAt, newest);
    }
    return Math.max(latest, this.#endedAt);
  }

  async #newestEntry(conversationId: number): Promise<number> {
    const conversation = await this.harness.conversation(toConversationId(conversationId), ctx);
    const page = await conversation?.entries({ order: "descending" }, 1, undefined, ctx);
    return page?.items[0]?.id ?? 0;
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
  readonly #registry: ChannelRegistry;
  readonly #onReport: (error: unknown) => void;
  readonly #onTitled: (channelId: string, conversationId: number) => void;
  readonly #inFlight = new Map<string, Promise<void>>();
  readonly #abort = new AbortController();

  constructor(
    generator: TitleGenerator,
    registry: ChannelRegistry,
    onReport: (error: unknown) => void = () => {},
    onTitled: (channelId: string, conversationId: number) => void = () => {},
  ) {
    this.#generator = generator;
    this.#registry = registry;
    this.#onReport = onReport;
    this.#onTitled = onTitled;
  }

  /** Title the thread from `firstPrompt` unless it already has a title or a request running. */
  request(channelId: string, conversationId: number, firstPrompt: string): void {
    const key = `${channelId}:${conversationId}`;
    if (this.#abort.signal.aborted || this.#inFlight.has(key) || !firstPrompt.trim()) return;
    const run = (async () => {
      const thread = await this.#registry.getThread(channelId, conversationId);
      if (!thread || thread.title) return;
      const title = await this.#generator.generate(firstPrompt, this.#abort.signal);
      if (title && (await this.#registry.setThreadTitleIfUntitled(channelId, conversationId, title))) {
        this.#onTitled(channelId, conversationId);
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

export type ChannelManagerOptions = {
  /** The shared database. The manager never closes it. */
  readonly db: SqliteDatabase;
  /** Harness options for one channel (models, registry, default agent). */
  readonly harnessOptions: (channel: ChannelRecord, manager: ChannelManager) => ChannelHarnessOptions;
  /** Work a restart interrupted goes on after this; at once without it. */
  readonly resuming?: Promise<void>;
  readonly onChannelClosed?: (channel: ChannelRecord, reason: string) => void;
  /** A channel's harness opened (at startup, on creation, after a restore or a reopen). */
  readonly onChannelOpened?: (channel: Channel) => void;
  /** After a soft delete: release runtime resources. Never delete channel data. */
  readonly onChannelDeleted?: (channel: ChannelRecord) => Promise<void>;
  /** Before a purge: save what only the channel's tables still hold. A throw refuses the purge. */
  readonly onChannelPurging?: (channelId: string) => Promise<void>;
  /**
   * After a purge: forget the channel elsewhere and remove its folder. Returns undefined when it has
   * no folder; a throw is reported as not removed.
   */
  readonly onChannelPurged?: (channelId: string, folder: string | undefined) => Promise<EnvironmentPurge | undefined>;
  /** Thread titles, made as every chat's are; threads stay untitled without it. */
  readonly titles?: TitleGenerator;
  readonly onReport?: (error: unknown) => void;
  /** Called once per opened channel with what startup recovery found. */
  readonly onRecovered?: (channel: ChannelRecord, report: RecoveryReport) => void;
  /** Channels a move holds: not opened until `resume`. */
  readonly suspended?: readonly string[];
  /** A channel was created, deleted, restored or moved (pushes a refresh to clients). */
  readonly onChannelsChanged?: () => void;
  /** A channel moved away: forget it everywhere and remove its files. */
  readonly onChannelRemoved?: (channelId: string, folder: string | undefined) => Promise<void>;
  /** Makes a channel's own folder, named after it; without it channels have none. */
  readonly makeFolder?: (name: string) => Promise<string>;
  /** A thread of this channel was made, titled, pinned or deleted. */
  readonly onThreadsChanged?: (channelId: string) => void;
  /**
   * Model profiles. With them, each open channel's main chat and threads follow its profile's main
   * model (on open, on `setProfile`, and on every profile change).
   */
  readonly profiles?: ProfileStore;
  /** Server-side log lines (model changes). */
  readonly log?: (message: string) => void;
  /**
   * Main-model usage limits shared by every channel. With it (and profiles), a channel whose main model is
   * out runs its profile's first available fallback, and goes back once the main model resets.
   */
  readonly availability?: ModelAvailability;
  /** A channel's main-model status changed (fallback, paused, returned). */
  readonly onModelStatus?: (channelId: string, status: ModelStatus | undefined) => void;
};

/**
 * A channel's main-model status, for the chat banner. `fallback`: the profile's main model (and maybe
 * earlier fallbacks) is out and `active` runs instead; `paused`: every model in the chain is out
 * (the wire's word; the app says "out of usage");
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

/** Whether a purge removed the channel's files. */
export type EnvironmentPurge = { readonly removed: boolean; readonly error?: string };

export type PurgeResult = {
  /** Tables of the channel's Pi Durable session that were dropped. */
  readonly tables: number;
  /** Undefined when the channel had no folder to remove. */
  readonly environment?: EnvironmentPurge;
};

/** How long a `returned` status is reported after the switch back. */
export const RETURNED_STATUS_MS = 10 * 60_000;

/** The hidden input that starts the first channel's first conversation (`Channel.greet`). */
export const greetingPrompt = (name: string) => `[Automatic message from Woven Matter, not written by the user] The user just made their first channel and opened this chat. You are that channel. Start your first conversation now: one short, friendly, non-technical message.
- Introduce yourself as ${name}: you will help them get set up, and afterwards you can become whatever channel they want.
- Ask what they would like to name you, then, if you do not know their name yet, what they would like to be called. When they answer, rename yourself (rename_channel) and save their name (set_user_name).
- Check settings_status and list_profiles, then say which providers are signed in and which model their channels use by default. If you run on a different one, say which. They can change models whenever they like, by asking you or in Settings → Channels → Profiles. If they have other subscriptions or API keys, they can add them in Settings → Subscriptions & API Keys.
- Say that new channels use this default model unless they name a model or profile when they ask for one, and offer to create more channels: ask what they would like help with.
End the message with these two links, each on its own line: [Subscriptions & API Keys](wovenmatter://settings/accounts) and [Channel profiles](wovenmatter://settings/channels/profiles).`;

/** Why a channel can't take a message: its profile has no main model yet. */
export const NO_MODEL_MESSAGE =
  "No model selected yet. Choose one in Settings → Channels → Profiles.";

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
 * Hosts every channel in this process. Each opened Harness has scheduling enabled (`resume()`), so
 * its own timers drive sleeping and retried tasks; this replaces Durable Object alarms.
 */
export class ChannelManager {
  readonly registry: ChannelRegistry;
  readonly titles: ThreadTitles | undefined;
  readonly #channels = new Map<string, Promise<Channel>>();
  /** Each live channel's assigned profile id (undefined: the default), kept in step with the registry. */
  readonly #assigned = new Map<string, string | undefined>();
  readonly #status = new Map<string, ModelStatus>();
  /** Serializes re-applying every channel's model after a limit is marked or ends. */
  #reapplying: Promise<void> = Promise.resolve();
  #closed = false;
  /** Channels stopped while they move to another machine: listed, never opened. */
  readonly #suspended: Set<string>;

  readonly #options: ChannelManagerOptions;

  private constructor(options: ChannelManagerOptions) {
    this.#options = options;
    this.#suspended = new Set(options.suspended ?? []);
    this.registry = new ChannelRegistry(options.db);
    this.titles = options.titles
      ? new ThreadTitles(options.titles, this.registry, options.onReport, (channelId) =>
          options.onThreadsChanged?.(channelId),
        )
      : undefined;
  }

  static async open(options: ChannelManagerOptions): Promise<ChannelManager> {
    const manager = new ChannelManager(options);
    await manager.registry.createTables();
    options.profiles?.onChange(() => manager.#profilesChanged());
    options.availability?.onChange(() => void manager.#reapplyAll());
    // Live channels only: soft-deleted channels are neither loaded nor recovered.
    for (const record of await manager.registry.list()) {
      if (!manager.#suspended.has(record.id)) await manager.get(record.id);
    }
    return manager;
  }

  list(): Promise<ChannelRecord[]> {
    return this.registry.list();
  }

  /** A channel's threads changed: clients and the library copy hear of it. */
  threadsChanged(channelId: string): void {
    this.#options.onThreadsChanged?.(channelId);
  }

  get profiles(): ProfileStore | undefined {
    return this.#options.profiles;
  }

  /** The profile id a channel is assigned (undefined: the default profile). */
  assignedProfile(id: string): string | undefined {
    return this.#assigned.get(id);
  }

  /**
   * Assign a channel a profile (`undefined`: the default). Its main chat and threads switch to the
   * profile's main model from their next request.
   */
  async setProfile(id: string, profileId: string | undefined): Promise<ChannelRecord> {
    const profiles = this.#options.profiles;
    if (!profiles) throw new Error("model profiles are not available");
    await this.record(id);
    if (profileId !== undefined && !profiles.get(profileId)) {
      throw new NotFoundError(`no profile "${profileId}"`);
    }
    await this.registry.setProfile(id, profileId);
    this.#assigned.set(id, profileId);
    await this.#applyProfile(await this.get(id));
    this.#options.onChannelsChanged?.();
    return this.record(id);
  }

  /** The profile a channel runs (undefined without profiles). */
  profileOf(id: string): Profile | undefined {
    return this.#options.profiles?.resolve(this.#assigned.get(id));
  }

  /**
   * Models for a channel's memory extraction, in order: its profile's memory extraction model, then the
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
   * The note in front of a turn while a channel answers on a fallback main model because main is
   * limited (`fallbackNote`). With `conversationId`, only when that conversation runs the fallback
   * (subagent children do not).
   */
  async fallbackNote(id: string, conversationId?: number): Promise<string | undefined> {
    const note = this.#noteFor(id);
    if (!note || conversationId === undefined) return note;
    const channel = await this.#channels.get(id)?.catch(() => undefined);
    const conversation = await channel?.harness.conversation(toConversationId(conversationId), ctx);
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

  /** A channel's main-model status (fallback, paused, or recently returned); undefined: normal. */
  modelStatus(id: string): ModelStatus | undefined {
    const status = this.#status.get(id);
    if (status?.kind === "returned" && Date.now() - status.at > RETURNED_STATUS_MS)
      return undefined;
    return status;
  }

  /**
   * A request on `ref` hit a usage limit: mark it (for every channel) and move channels running it to their
   * next available fallback. Returns the model `conversationId` runs now when that changed, so the
   * failed request can be retried on it.
   */
  async reportLimit(
    channelId: string,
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
    const channel = await this.#channels.get(channelId)?.catch(() => undefined);
    const conversation = await channel?.harness.conversation(toConversationId(conversationId), ctx);
    const now = conversation ? (await conversation.agent(ctx)).model : undefined;
    if (!now || (now.provider === ref.provider && now.modelId === ref.modelId)) return undefined;
    return `${now.provider}/${now.modelId}`;
  }

  #reapplyAll(): Promise<void> {
    const run = async () => {
      if (this.#closed) return;
      for (const pending of [...this.#channels.values()]) {
        const channel = await pending.catch(() => undefined);
        if (channel) await this.#applyProfile(channel).catch((error) => this.#options.onReport?.(error));
      }
    };
    this.#reapplying = this.#reapplying.then(run, run);
    return this.#reapplying;
  }

  /** Re-apply a channel's model now (a conversation was just created for it). */
  async applyProfile(id: string): Promise<void> {
    await this.#applyProfile(await this.get(id));
  }

  async #applyProfile(channel: Channel): Promise<void> {
    const profiles = this.#options.profiles;
    if (!profiles) return;
    const profile = profiles.resolve(this.#assigned.get(channel.id));
    // No main model yet: nothing to apply until the user picks one.
    if (!hasMain(profile)) return;
    const effective = effectiveModel(profile, this.#options.availability);
    const changed = await channel.applyModel(parseModelRef(effective.model), profile.reasoning);
    if (changed) {
      this.#options.log?.(
        `channel "${channel.record.name}": profile "${profile.id}", main model ${effective.model}${effective.model === profile.main ? "" : ` (fallback for ${profile.main})`}, reasoning ${profile.reasoning} (${changed} conversation(s) updated)`,
      );
    }
    this.#updateStatus(channel, profile, effective);
  }

  #updateStatus(
    channel: Channel,
    profile: Profile & { readonly main: string },
    effective: ReturnType<typeof effectiveModel>,
  ): void {
    const previous = this.#status.get(channel.id);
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
    this.#status.set(channel.id, next);
    this.#options.log?.(
      `channel "${channel.record.name}": ${kind === "paused" ? `out of usage (${profile.main} and every fallback are out)` : kind === "fallback" ? `on fallback ${effective.model} (${profile.main} is out)` : `back on ${profile.main}`}`,
    );
    this.#options.onModelStatus?.(channel.id, next);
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
    for (const pending of [...this.#channels.values()]) {
      const channel = await pending.catch(() => undefined);
      if (channel) await this.#applyProfile(channel).catch((error) => this.#options.onReport?.(error));
    }
    this.#options.onChannelsChanged?.();
  }

  /** The person's first channel, while it is live: the one onboarding greets with. */
  async firstChannel(): Promise<ChannelRecord | undefined> {
    const id = await this.registry.firstChannel();
    return id ? this.registry.get(id) : undefined;
  }

  /** A live channel's record, or a NotFoundError. */
  async record(id: string): Promise<ChannelRecord> {
    const record = await this.registry.get(id);
    if (!record) throw new NotFoundError(`no channel ${id}`);
    return record;
  }

  /** Create a channel. `first`: the person's first channel, which onboarding greets them with. */
  async create(name: string, options: { readonly first?: boolean } = {}): Promise<ChannelRecord> {
    const made = newRecord(checkName(name));
    const folder = await this.#options.makeFolder?.(made.name);
    const record = folder ? { ...made, folder } : made;
    if (options.first) await this.registry.insertFirstChannel(record);
    else await this.registry.insert(record);
    await this.#start(record.id);
    this.#options.onChannelsChanged?.();
    // The first channel greets the person at once when a model is set already; otherwise
    // choosing one in onboarding starts the greeting.
    if (options.first && this.#options.profiles && this.#hasModel(record.id)) {
      void this.get(record.id)
        .then((channel) => channel.greet())
        .catch((error: unknown) => this.#options.log?.(`first channel greeting: ${String(error)}`));
    }
    return this.record(record.id);
  }

  /** Opens a newly stored channel and its main chat. */
  async #start(id: string): Promise<void> {
    try {
      const channel = await this.get(id);
      await channel.main();
    } catch (error) {
      // A half-created channel is soft-deleted like any other; its tables stay until the user purges it.
      await this.delete(id).catch(() => {});
      throw error;
    }
  }

  /** The open channel, opening (or reopening after a failure) its Harness on demand. */
  get(id: string): Promise<Channel> {
    if (this.#closed) return Promise.reject(new Error("channel manager is closed"));
    if (this.#suspended.has(id)) return Promise.reject(new ChannelRuleError("this channel is moving to another machine"));
    let channel = this.#channels.get(id);
    if (!channel) {
      channel = this.#open(id);
      this.#channels.set(id, channel);
      channel.catch(() => this.#channels.delete(id));
    }
    return channel;
  }

  async #open(id: string): Promise<Channel> {
    let record = await this.registry.get(id);
    if (record && !record.folder && this.#options.makeFolder) {
      // Without its folder the channel still opens, with no tools, and the next open tries again.
      try {
        const folder = await this.#options.makeFolder(record.name);
        await this.registry.setFolder(id, folder);
        record = { ...record, folder };
      } catch (error) {
        this.#options.log?.(`channel ${id}: its folder could not be made: ${String(error)}`);
      }
    }
    if (!record) {
      // Soft-deleted channels are never opened, so never recovered or messaged.
      if (await this.registry.deletedAt(id)) throw new NotFoundError(`channel ${id} was deleted`);
      throw new NotFoundError(`no channel ${id}`);
    }
    const storage = await SqliteStorage.open(sharedDatabaseView(this.#options.db), {
      prefix: record.prefix,
    });
    this.#assigned.set(id, record.profile);
    const { attach, ...options } = this.#options.harnessOptions(record, this);
    const harness = await Harness.open(storage, options, ctx);
    attach?.(harness);
    const channel = new Channel(
      record,
      harness,
      this.registry,
      this.titles,
      () => this.#noteFor(id),
      () => this.#hasModel(id),
    );
    let report: RecoveryReport;
    try {
      report = await this.#recover(channel);
    } catch (error) {
      await harness.close(ctx).catch(() => {});
      throw error;
    }
    void harness.closed.then((end) => {
      const current = this.#channels.get(id);
      void current?.then((channel) => {
        if (channel.harness === harness) this.#channels.delete(id);
      });
      this.#options.onChannelClosed?.(record, end.kind);
    });
    this.#options.onRecovered?.(record, report);
    this.#options.onChannelOpened?.(channel);
    return channel;
  }

  /**
   * After a restart or crash: reconcile the thread registry with the stored forks, inspect live
   * work, then (after `resuming`) resume scheduling so interrupted runs and queued input continue. Pi Durable's open
   * already reconciled interrupted invocations; `resume()` lets them run again.
   */
  async #recover(channel: Channel): Promise<RecoveryReport> {
    // `#open` rejects soft-deleted channels before a harness exists, so they never reach recovery.
    const { harness } = channel;
    const threads = await channel.reconcileThreads();
    // Before anything sets its work going again. Cut off before the mark is cleared, it is done once more.
    if (await this.registry.goalsToPause(channel.id)) {
      await stopGoals(harness, (await channel.conversations()).map(({ conversationId }) => conversationId), ctx);
      await this.registry.goalsPaused(channel.id);
    }
    const live = await harness.inspect(ctx);
    const resumed = new Set<number>();
    for (const submission of live.submissions) resumed.add(submission.conversationId);
    for (const task of live.tasks) resumed.add(task.record.conversationId);
    const stopping = await channel.stopDeletedThreads(resumed, this.#options.resuming ?? Promise.resolve(), (error) =>
      this.#options.log?.(`channel ${channel.id}: a deleted thread did not stop: ${String(error)}`),
    );
    for (const id of stopping) resumed.delete(id);
    // Reconciled threads must run the current profile from their first recovered request.
    await this.#applyProfile(channel);
    // The channel may close while it waits: a closed harness does not resume.
    if (this.#options.resuming) void this.#options.resuming.then(() => harness.resume()).catch(() => {});
    else harness.resume();
    const retitledThreads: number[] = [];
    if (this.titles) {
      for (const thread of await this.registry.listThreads(channel.id)) {
        if (thread.title || threads.missingThreads.includes(thread.conversationId)) continue;
        const first = await channel.firstUserText(thread.conversationId);
        if (!first) continue;
        this.titles.request(channel.id, thread.conversationId, first);
        retitledThreads.push(thread.conversationId);
      }
    }
    return { ...threads, resumedConversations: [...resumed], retitledThreads };
  }

  /**
   * Soft-delete a channel. Only the user deletes channels (the WebSocket `channels.delete` request); no agent
   * tool may call this. The registry row is marked deleted first, so no new open
   * can start, then the in-memory harness is closed and evicted. Its tables, threads and data stay in the database, so `restore()` can bring it back
   * (from Settings → Channels → Deleted channels); only the user's explicit `purge()` removes it for good.
   */
  async delete(id: string): Promise<boolean> {
    const record = await this.registry.get(id);
    if (!record) return false;
    if (!(await this.registry.deleteChannel(id))) return false;
    this.#options.onChannelsChanged?.();
    const open = this.#channels.get(id);
    this.#channels.delete(id);
    if (open) {
      const channel = await open.catch(() => undefined);
      if (channel) await channel.harness.close(ctx);
    }
    await this.#options.onChannelDeleted?.(record).catch((error: unknown) => {
      this.#options.log?.(`channel ${id}: deleted; ${String(error)}`);
    });
    return true;
  }

  /** Soft-deleted channels, for the user's Settings → Channels → Deleted channels. User-only, like `delete`. */
  listDeleted(): Promise<DeletedChannelRecord[]> {
    return this.registry.listDeleted();
  }

  /**
   * Permanently remove a soft-deleted channel: the user's explicit "Delete permanently" in Settings →
   * Channels → Deleted channels (`channels.purge`); no agent tool may call this. Live channels are
   * refused, as is one the library could not be told of first. The database part (registry row, threads, every table of its Pi
   * Durable session) is one transaction; then `onChannelPurged` removes its folder. A
   * failure there does not undo the data purge; it is reported in the result.
   */
  async purge(id: string): Promise<PurgeResult> {
    if (this.#closed) throw new Error("channel manager is closed");
    if (await this.registry.get(id)) {
      throw new ChannelRuleError("only deleted channels can be deleted permanently; delete it first");
    }
    const folder = await this.registry.folder(id);
    const told = await this.registry.deletions(id);
    await this.#options.onChannelPurging?.(id);
    const tables = await this.registry.purge(id, told);
    if (!tables) throw new NotFoundError(`no deleted channel ${id}`);
    this.#channels.delete(id);
    this.#assigned.delete(id);
    this.#status.delete(id);
    let environment: EnvironmentPurge | undefined;
    try {
      environment = await this.#options.onChannelPurged?.(id, folder);
    } catch (error) {
      environment = {
        removed: false,
        error: error instanceof Error ? error.message : String(error),
      };
    }
    this.#options.log?.(
      `channel ${id}: purged (${tables.length} tables)${environment && !environment.removed ? `; folder not removed: ${environment.error}` : ""}`,
    );
    this.#options.onChannelsChanged?.();
    return { tables: tables.length, ...(environment ? { environment } : {}) };
  }

  /**
   * Restore a soft-deleted channel (user-only: no agent tool may call this). Clears
   * `deleted_at`, then opens the channel as on a normal load: its history and threads are intact, it
   * goes through startup recovery. Returns undefined for an unknown or live channel.
   */
  async restore(id: string): Promise<ChannelRecord | undefined> {
    if (this.#closed) throw new Error("channel manager is closed");
    if (!(await this.registry.restore(id))) return undefined;
    await this.get(id);
    this.#options.onChannelsChanged?.();
    return this.record(id);
  }

  /** Why the channel does not run here now, if it does not. */
  async notRunning(id: string): Promise<NotRunning | undefined> {
    if (this.#suspended.has(id)) return "moving";
    if (await this.registry.get(id)) return undefined;
    return (await this.registry.listDeleted()).some((record) => record.id === id) ? "deleted" : "unknown";
  }

  /**
   * Whether a channel here holds the message sent to `conversation` as `requestId`, and since when: read from its
   * tables, so also while it is stopped or in the Trash. One transaction, so none of them goes meanwhile: opening
   * the storage of a channel that is gone would make them again.
   */
  async accepted(id: string, conversation: number, requestId: string): Promise<{ acceptedAt?: number } | undefined> {
    return this.#options.db.transaction(async (tx) => {
      if (!(await tx.get(`SELECT id FROM ${CHANNELS_TABLE} WHERE id = ?`, id))) return undefined;
      const storage = await SqliteStorage.open(transactionView(tx), { prefix: channelPrefix(id) });
      const sent = await storage.submissionByRequest(toConversationId(conversation), requestId, ctx);
      if (!sent) return undefined;
      const entry = sent.entry === undefined ? undefined : await storage.entry(sent.entry, ctx);
      return { acceptedAt: entry?.entry.model?.[0]?.timestamp };
    });
  }

  /** Whether the channel is stopped while it moves to another machine. */
  isSuspended(id: string): boolean {
    return this.#suspended.has(id);
  }

  /**
   * Stops a channel while it moves to another machine: its turns are interrupted (Pi Durable
   * picks them up wherever it starts next) and it opens again only on `resume`.
   */
  async suspend(id: string): Promise<void> {
    await this.record(id);
    this.#suspended.add(id);
    await this.#closeOpen(id);
    this.#options.onChannelsChanged?.();
  }

  /** The move ended without it: the channel runs here again. */
  async resume(id: string): Promise<void> {
    if (!this.#suspended.delete(id)) return;
    if (await this.registry.get(id)) await this.get(id);
    this.#options.onChannelsChanged?.();
  }

  /** A channel read in from another machine (`importChannel`): it opens here. */
  async adopt(id: string): Promise<ChannelRecord> {
    this.#suspended.delete(id);
    await this.#closeOpen(id);
    const record = await this.registry.get(id);
    if (record) await this.get(id);
    this.#options.onChannelsChanged?.();
    return record ?? this.#deletedRecord(id);
  }

  async #deletedRecord(id: string): Promise<ChannelRecord> {
    const record = (await this.registry.listDeleted()).find((entry) => entry.id === id);
    if (!record) throw new NotFoundError(`no channel ${id}`);
    return record;
  }

  /**
   * The channel runs on another machine now: it is closed, then `drop` removes its data, then
   * `onChannelRemoved` its files.
   */
  async remove(id: string, drop: () => Promise<void> | void): Promise<void> {
    this.#suspended.add(id);
    await this.#closeOpen(id);
    const folder = await this.registry.folder(id);
    await drop();
    this.#suspended.delete(id);
    this.#assigned.delete(id);
    this.#status.delete(id);
    await this.#options.onChannelRemoved?.(id, folder);
    this.#options.onChannelsChanged?.();
  }

  async #closeOpen(id: string): Promise<void> {
    const open = this.#channels.get(id);
    this.#channels.delete(id);
    const channel = await open?.catch(() => undefined);
    if (channel) await channel.close();
  }

  /** Rename a channel. */
  async rename(id: string, name: string): Promise<ChannelRecord> {
    const record = await this.record(id);
    const trimmed = checkName(name);
    if (trimmed !== record.name) {
      await this.registry.rename(id, trimmed);
      const open = await this.#channels.get(id)?.catch(() => undefined);
      if (open) open.record = { ...open.record, name: trimmed };
      this.#options.onChannelsChanged?.();
    }
    return this.record(id);
  }

  /**
   * Live runs across every open channel: queued submissions plus running tasks, from Pi Durable's
   * inspection. A goal that only waits for a report is none. A failed inspection is never treated as idle.
   */
  async activeWork(): Promise<number> {
    let count = 0;
    for (const pending of [...this.#channels.values()]) {
      const channel = await pending.catch(() => undefined);
      if (!channel) continue;
      const live = await channel.harness.inspect(ctx);
      count += live.submissions.length + live.tasks.filter((task) => task.record.kind !== GOAL_WAIT).length;
    }
    return count;
  }

  async close(): Promise<void> {
    this.#closed = true;
    await this.titles?.close();
    const channels = [...this.#channels.values()];
    this.#channels.clear();
    for (const pending of channels) {
      const channel = await pending.catch(() => undefined);
      if (channel) await channel.harness.close(ctx);
    }
  }
}
