import type { ToolResultMessage } from "@earendil-works/pi-ai";
import { contentText } from "@earendil-works/pi-ai";
import { type EntryRecord, ROOT_CONVERSATION_ID } from "@earendil-works/pi-durable";
import type { Channel, ChannelManager } from "./channels.ts";
import { GOAL_SENDER, goalNotice } from "./goals.ts";
import type { HostLink } from "./host/link.ts";
import type { MirrorChannel, MirrorConversation, MirrorGoalLine, MirrorItem } from "./protocol.ts";
import type { ChannelRecord } from "./storage/registry.ts";
import {
  endsWithoutText, handedFile, hiddenInput, inputAttachments, isSteering, messageSender, messageText, publishedVisualReply,
  replyTime, startedSession,
} from "./transcript.ts";

/** Items in one push. */
export const MIRROR_BATCH = 200;

type Built = { readonly item: MirrorItem | MirrorGoalLine; readonly entry: number; readonly n: number };

/**
 * The library items of one conversation's own entries, oldest first: user text, assistant text,
 * each tool call with its result, an error, a stop. A tool call whose result is not among the
 * entries yet (and the conversation has not moved on) holds back its entry and everything after:
 * `heldAt` is that entry's id.
 */
export function mirrorItems(entries: readonly EntryRecord[]): { items: Built[]; heldAt?: number } {
  const results = new Map<string, ToolResultMessage>();
  for (const entry of entries) {
    for (const message of entry.model ?? []) {
      if (message.role === "toolResult") results.set(message.toolCallId, message as ToolResultMessage);
    }
  }
  const spoken = (entry: EntryRecord) =>
    (entry.model ?? []).some((message) => message.role === "user" || message.role === "assistant");
  const items: Built[] = [];
  for (const [index, entry] of entries.entries()) {
    if (hiddenInput(entry)) continue;
    const built: (MirrorItem | MirrorGoalLine)[] = [];
    const notice = goalNotice(entry);
    if (notice) {
      const { met, text, at } = notice;
      built.push({
        key: "", conversationId: entry.conversationId, createdAt: at, kind: met ? "goalMet" : "goalPaused", text, from: GOAL_SENDER,
      });
    }
    for (const message of entry.model ?? []) {
      if (message.role === "user") {
        const text = messageText(message);
        const from = messageSender(entry);
        const attachments = inputAttachments(entry);
        if (text || attachments.length) {
          built.push({
            key: "",
            conversationId: entry.conversationId,
            createdAt: message.timestamp,
            kind: "user",
            ...(isSteering(entry) ? { steering: true as const } : {}),
            text,
            ...(from ? { from } : {}),
            ...(attachments.length ? { attachments } : {}),
          });
        }
        continue;
      }
      if (message.role !== "assistant") continue;
      const createdAt = typeof message.timestamp === "number" ? replyTime(message) : Date.now();
      let text = "";
      const flush = () => {
        if (text) built.push({ key: "", conversationId: entry.conversationId, createdAt, kind: "assistant", text });
        text = "";
      };
      for (const block of message.content) {
        if (block.type === "text") text += block.text;
        if (block.type === "thinking" && block.thinking.trim()) {
          flush();
          built.push({ key: "", conversationId: entry.conversationId, createdAt, kind: "thinking", text: block.thinking });
        }
        if (block.type !== "toolCall") continue;
        flush();
        const result = results.get(block.id);
        if (!result && !entries.slice(index + 1).some(spoken)) return { items, heldAt: entry.id };
        // A visual reply `render_html` published is saved in place of the call, once.
        const visualReply = publishedVisualReply(result);
        if (visualReply) {
          built.push({ key: "", conversationId: entry.conversationId, createdAt, kind: "visualReply", visualReply });
          continue;
        }
        const output = result ? contentText(result.content) : undefined;
        built.push({
          key: "",
          conversationId: entry.conversationId,
          createdAt,
          kind: "tool",
          tool: {
            name: block.name,
            input: JSON.stringify(block.arguments ?? {}),
            ...(output !== undefined ? { output } : {}),
            failed: result ? result.isError : true,
          },
        });
        // A session it started follows the call, as a session saves the notice of one.
        const session = startedSession(result);
        if (session) built.push({ key: "", conversationId: entry.conversationId, createdAt, kind: "session", session });
        // A file `send_file` handed back is the channel's message with it, after the call, as a session saves it.
        const handed = handedFile(result);
        if (handed) {
          built.push({
            key: "",
            conversationId: entry.conversationId,
            createdAt,
            kind: "assistant",
            text: handed.caption,
            attachments: [handed.attachment],
          });
        }
      }
      flush();
      if (message.stopReason === "error") {
        built.push({
          key: "",
          conversationId: entry.conversationId,
          createdAt,
          kind: "error",
          text: message.errorMessage ?? "model error",
        });
      } else if (message.stopReason === "aborted") {
        built.push({ key: "", conversationId: entry.conversationId, createdAt, kind: "stopped" });
      } else if (endsWithoutText(message)) {
        built.push({ key: "", conversationId: entry.conversationId, createdAt, kind: "ended" });
      }
    }
    for (const [n, item] of built.entries()) {
      item.key = n === 0 ? String(entry.id) : `${entry.id}.${n}`;
      items.push({ item, entry: entry.id, n });
    }
  }
  return { items };
}

/** Consecutive slices of at most `size`, each with the entry (or post) id it covers through. */
function batches<T>(list: readonly T[], idOf: (value: T) => number, upTo: number, size = MIRROR_BATCH) {
  const out: { slice: T[]; upTo: number }[] = [];
  for (let index = 0; index < list.length; index += size) {
    const next = list[index + size];
    out.push({ slice: list.slice(index, index + size), upTo: next === undefined ? upTo : idOf(next) - 1 });
  }
  return out;
}

/**
 * The library copy of the channels: each channel's main chat and threads, pushed to the server above the checkpoints the server keeps (nothing about the copy is stored here). On every
 * connection, and after any failure, the checkpoints are asked for again; then work follows
 * commits (debounced) plus a slow sweep. The server skips items it already has, so a resend is
 * harmless.
 */
export class LibraryMirror {
  readonly #manager: ChannelManager;
  readonly #host: HostLink;
  readonly #log: (message: string) => void;
  readonly #debounceMs: number;
  readonly #timers = new Map<string, NodeJS.Timeout>();
  readonly #running = new Map<string, Promise<void>>();
  readonly #again = new Set<string>();
  /** What was last pushed of each channel's names and conversations. */
  readonly #meta = new Map<string, string>();
  /** The deleted threads the server was last told of, by channel. */
  readonly #deleted = new Map<string, string>();
  readonly #sweep: NodeJS.Timeout;
  readonly #stopListening: () => void;
  #checkpoints: Promise<{ channels: Map<string, number> }> | undefined;
  #closed = false;

  constructor(options: {
    manager: ChannelManager;
    host: HostLink;
    log?: (message: string) => void;
    debounceMs?: number;
    sweepMs?: number;
  }) {
    this.#manager = options.manager;
    this.#host = options.host;
    this.#log = options.log ?? (() => {});
    this.#debounceMs = options.debounceMs ?? 1000;
    this.#sweep = setInterval(() => void this.sweep(), options.sweepMs ?? 60_000);
    this.#sweep.unref();
    this.#stopListening = options.host.onConnected(() => {
      this.#forget();
      void this.sweep();
    });
  }

  /** Follow a channel's commits. */
  attach(channel: Channel): void {
    const observation = channel.harness.observeCommits({
      advance: () => this.schedule(channel.id),
      end: () => {},
    });
    void channel.harness.closed.then(() => observation.detach());
    this.schedule(channel.id);
  }

  schedule(key: string): void {
    if (this.#closed || this.#timers.has(key)) return;
    const timer = setTimeout(() => {
      this.#timers.delete(key);
      void this.flush(key);
    }, this.#debounceMs);
    timer.unref();
    this.#timers.set(key, timer);
  }

  /** Every channel (deleted ones too). */
  async sweep(): Promise<void> {
    const registry = this.#manager.registry;
    // Read even with no channels here: it tells of the channels purged while the server was away.
    if (!this.#closed && this.#host.connected) await this.#loadCheckpoints().catch(() => {});
    const ids = [
      ...(await registry.list().catch(() => [])),
      ...(await registry.listDeleted().catch(() => [])),
    ].map((record) => record.id);
    for (const id of ids) await this.flush(id);
  }

  /**
   * Saves what the library lacks of a deleted channel about to be purged. The purge takes the record of
   * its deleted threads, without which a copy on a machine that was away would bring one back.
   */
  async saveBeforePurge(channelId: string): Promise<void> {
    while (this.#running.has(channelId)) await this.#running.get(channelId);
    try {
      if (!this.#host.connected || this.#manager.isSuspended(channelId)) throw new Error("the server is away, or the channel is moving");
      await this.#run(channelId);
    } catch (error) {
      this.#log(`channel ${channelId}: not saved before its purge: ${(error as Error).message}`);
      throw new Error("The channel could not be saved in the library before it is purged. Try again.");
    }
  }

  /**
   * The user purged a channel: the server drops its copy, and every library keeps its chats out for good. Only
   * what the purge itself noted is told, never that a channel is missing here. A failure is retried on the next connection.
   */
  async purged(channelId: string): Promise<void> {
    try {
      await this.#host.call("mirror.purge", { channelId });
      await this.#manager.registry.purgeTold(channelId);
      (await this.#checkpoints)?.channels.delete(channelId);
      this.#meta.delete(channelId);
      this.#deleted.delete(channelId);
    } catch (error) {
      this.#log(`channel ${channelId}: library copy not removed yet: ${(error as Error).message}`);
    }
  }

  /** The channel moved to another machine: nothing more of it is pushed from here. */
  forget(channelId: string): void {
    const timer = this.#timers.get(channelId);
    if (timer) clearTimeout(timer);
    this.#timers.delete(channelId);
    this.#meta.delete(channelId);
    this.#deleted.delete(channelId);
    void this.#checkpoints?.then((checkpoints) => checkpoints.channels.delete(channelId)).catch(() => {});
  }

  /** Send everything new for one channel; one flush at a time per channel. */
  flush(key: string): Promise<void> {
    const running = this.#running.get(key);
    if (running) {
      this.#again.add(key);
      return running;
    }
    return this.#run(key).catch((error: unknown) => {
      this.#log(`channel ${key}: library copy: ${(error as Error).message}`);
    });
  }

  /** One flush, with none of the channel running. */
  #run(key: string): Promise<void> {
    const work = this.#flushChannel(key)
      .catch((error: unknown) => {
        this.#forget();
        throw error;
      })
      .finally(() => {
        this.#running.delete(key);
        if (this.#again.delete(key)) this.schedule(key);
      });
    this.#running.set(key, work.catch(() => {}));
    return work;
  }

  /** Ask the server for its checkpoints again before the next push. */
  #forget(): void {
    this.#checkpoints = undefined;
    this.#meta.clear();
    this.#deleted.clear();
  }

  #loadCheckpoints() {
    this.#checkpoints ??= (async () => {
      const reply = await this.#host.call("mirror.checkpoints", {});
      const channels = new Map(Object.entries(reply.channels ?? {}).map(([id, at]) => [id, Number(at) || 0]));
      // Purged while the server was away.
      for (const id of await this.#manager.registry.purged()) void this.purged(id);
      return { channels };
    })();
    const pending = this.#checkpoints;
    pending.catch(() => {
      if (this.#checkpoints === pending) this.#checkpoints = undefined;
    });
    return pending;
  }

  async #flushChannel(channelId: string): Promise<void> {
    // A channel that is moving is pushed again only if it stays.
    if (this.#closed || !this.#host.connected || this.#manager.isSuspended(channelId)) return;
    const registry = this.#manager.registry;
    const live = await registry.get(channelId);
    const record: (ChannelRecord & { deletedAt?: string }) | undefined =
      live ?? (await registry.listDeleted()).find((channel) => channel.id === channelId);
    if (!record) return;
    const checkpoints = await this.#loadCheckpoints();
    const from = checkpoints.channels.get(channelId) ?? 0;
    const conversations: MirrorConversation[] = [
      { conversationId: ROOT_CONVERSATION_ID, kind: "main", createdAt: record.createdAt },
      ...(await registry.listThreads(channelId)).map((thread) => ({
        conversationId: thread.conversationId,
        kind: "thread" as const,
        parentConversationId: thread.parentConversationId,
        ...(thread.title ? { title: thread.title } : {}),
        pinned: thread.pinned === true,
        createdAt: thread.createdAt,
      })),
    ];
    const deletedThreads = [...(await registry.deletedThreads(channelId))].map(([conversationId, deletedAt]) => ({ conversationId, deletedAt }));
    const deleted = JSON.stringify(deletedThreads);
    const channel: MirrorChannel["channel"] = {
      id: record.id,
      name: record.name,
      deleted: !live,
      createdAt: record.createdAt,
    };
    let items: Built[] = [];
    let upTo = from;
    if (live) {
      const open = await this.#manager.get(channelId);
      // Everything up to this watermark is committed; later commits get higher ids.
      const watermark = await open.latestEntryId({ withDeleted: true });
      if (watermark > from) {
        upTo = watermark;
        for (const { conversationId } of conversations) {
          const entries: EntryRecord[] = [];
          for await (const entry of open.ownEntries(conversationId, from)) {
            if (entry.id > watermark) break;
            entries.push(entry);
          }
          const built = mirrorItems(entries);
          items.push(...built.items);
          if (built.heldAt !== undefined) upTo = Math.min(upTo, built.heldAt - 1);
        }
        items = items.filter((built) => built.entry <= upTo).sort((a, b) => a.entry - b.entry || a.n - b.n);
      }
    }
    const meta = JSON.stringify([channel, conversations, deleted]);
    if (upTo <= from && this.#meta.get(channelId) === meta) return;
    const pushes = items.length ? batches(items, (built) => built.entry, upTo) : [{ slice: [], upTo }];
    for (const push of pushes) {
      if (this.#closed) return;
      await this.#host.call("mirror.channel", {
        channel,
        conversations,
        ...(this.#deleted.get(channelId) === deleted ? {} : { deletedThreads }),
        items: push.slice.map((built) => built.item),
        upTo: push.upTo,
      });
      this.#deleted.set(channelId, deleted);
      checkpoints.channels.set(channelId, push.upTo);
    }
    this.#meta.set(channelId, meta);
  }

  async close(): Promise<void> {
    this.#closed = true;
    this.#stopListening();
    clearInterval(this.#sweep);
    for (const timer of this.#timers.values()) clearTimeout(timer);
    this.#timers.clear();
    await Promise.allSettled([...this.#running.values()]);
  }
}
