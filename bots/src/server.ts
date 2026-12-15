import { chmod, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { ConversationView, ConversationWatch, LiveState } from "@earendil-works/pi-durable";
import { type RawData, WebSocket, WebSocketServer } from "ws";
import { hostImages } from "./attachments.ts";
import type { BotManager, ModelStatus } from "./bots.ts";
import { NotFoundError } from "./bots.ts";
import type { HostLink } from "./host/link.ts";
import { entryId as toEntryId } from "./ids.ts";
import { editFacts, type MemoryEdit } from "./memory.ts";
import { describeProfile, type ProfileStore } from "./profiles.ts";
import {
  type BotRun,
  type BotSummary,
  type ConversationSnapshot,
  type HostReply,
  type OnboardingStatus,
  type ProfilesList,
  type Replies,
  type Request,
  type RequestType,
  requestSchema,
  type ServerMessage,
  type StreamEvent,
  type ThreadSummary,
} from "./protocol.ts";
import type { SettingsService } from "./settings/service.ts";
import type { SettingsStore } from "./settings/store.ts";
import type { BotRecord, ThreadRecord } from "./storage/registry.ts";
import { assistantText, type DisplayEntry, displayEntry } from "./transcript.ts";

const ctx = BACKGROUND_CONTEXT;
const HISTORY_LIMIT = 200;

export type BotServerOptions = {
  /** The Unix socket to listen on; its directory keeps others out. */
  readonly socket: string;
  /** The host interface, carried on the server's connection. */
  readonly host: HostLink;
  readonly manager: BotManager;
  readonly log?: (message: string) => void;
  /** Settings backend; without it the settings requests fail. */
  readonly settings?: SettingsService;
  /** What bots call the user ("" for none); without it the `user.*` requests fail. */
  readonly user?: { name(): Promise<string>; setName(name: string): Promise<string> };
  /** Bots' chats with a turn running; without it `runs.list` fails. */
  readonly runs?: { list(): BotRun[] };
  /** The shared settings; without them the account notes requests fail. */
  readonly shared?: SettingsStore;
  /** Moving a channel to or from another machine; without it the move requests fail. */
  readonly moves?: ChannelMoves;
};

/** What a move asks of this runtime (`move.ts`). */
export type ChannelMoves = {
  /** Writes the stopped channel and its files into `dir`. */
  export(botId: string, dir: string): Promise<void>;
  /** Reads a channel written by `export` from `dir` and opens it. Returns its id. */
  import(dir: string): Promise<string>;
  /** Drops the channel: it runs on the other machine now. */
  remove(botId: string): Promise<void>;
};

export type BotServer = {
  readonly socket: string;
  idleCheckpoint(): () => boolean;
  /** Tell every client the bot list changed. */
  botsChanged(): void;
  /** Tell every client a bot's thread list changed (a thread was titled). */
  threadsChanged(botId: string): void;
  /** Tell every client a bot's memory changed (an extraction added facts). */
  memoryChanged(botId: string): void;
  broadcast(message: ServerMessage): void;
  close(): Promise<void>;
};

/** How clients see a bot: its profile's name, and model names only in a usage-limit status. */
const botSummary = (
  record: BotRecord,
  profiles: ProfileStore | undefined,
  status?: ModelStatus,
  moving?: boolean,
): BotSummary => {
  const profile = profiles?.resolve(record.profile);
  return {
    id: record.id,
    name: record.name,
    createdAt: record.createdAt,
    ...(moving ? { moving: true as const } : {}),
    profileId: profile?.id ?? record.profile ?? "",
    profileName: profile?.name ?? "",
    defaultProfile: !record.profile || !profiles?.get(record.profile),
    ...(status
      ? {
          modelStatus: {
            kind: status.kind,
            at: status.at,
            primary: status.primary,
            active: status.active,
            limits: status.limits.map((limit) => ({
              model: limit.model,
              account: limit.account,
              kind: limit.kind,
              ...(limit.resetsAt !== undefined ? { resetsAt: limit.resetsAt } : {}),
              retryAt: limit.retryAt,
            })),
          },
        }
      : {}),
  };
};

const thread = (record: ThreadRecord): ThreadSummary => ({
  conversationId: record.conversationId,
  parentConversationId: record.parentConversationId,
  forkedAt: record.forkedAt,
  ...(record.title ? { title: record.title } : {}),
  createdAt: record.createdAt,
  ...(record.pinned ? { pinned: true as const } : {}),
});

/** Translate conversation revisions into the existing client protocol. */
export function streamEvents(
  previous: Pick<ConversationView, "entries" | "docs">,
  current: Pick<ConversationView, "entries" | "docs">,
): StreamEvent[] {
  const before = previous.docs["pi.live"] as LiveState | undefined;
  const live = current.docs["pi.live"] as LiveState | undefined;
  const out: StreamEvent[] = [];
  if (live?.run && !before?.run) out.push({ kind: "run", state: "start" });
  const oldEntries = new Map(previous.entries.map((entry) => [entry.id, entry]));
  for (const entry of current.entries) {
    if (JSON.stringify(oldEntries.get(entry.id)) === JSON.stringify(entry)) continue;
    const display = displayEntry(entry);
    if (display) out.push({ kind: "entry", entry: display });
  }
  const finishedAssistant = out.some(
    (event) => event.kind === "entry" && event.entry.role === "assistant",
  );
  const sameGeneration =
    !finishedAssistant &&
    live?.run?.taskId === before?.run?.taskId &&
    live?.generation?.attempt === before?.generation?.attempt;
  const text = assistantText(live?.generation?.message);
  const oldText = assistantText(before?.generation?.message);
  if (live?.generation && (text !== oldText || !before?.generation || !sameGeneration)) {
    if (before?.generation && sameGeneration && text.startsWith(oldText)) {
      out.push({ kind: "delta", text: text.slice(oldText.length) });
    } else out.push({ kind: "assistant_start", text });
  }
  if (
    live?.generation?.retry &&
    JSON.stringify(live.generation.retry) !== JSON.stringify(before?.generation?.retry)
  ) {
    out.push({ kind: "error", message: `retrying: ${live.generation.retry.error}` });
  }
  if (live?.runFailure && JSON.stringify(live.runFailure) !== JSON.stringify(before?.runFailure)) {
    out.push({ kind: "error", message: live.runFailure.detail ?? live.runFailure.reason });
  }
  if (!live?.run) out.push({ kind: "run", state: "end" });
  return out;
}

type SubscriptionId = string | number;

/**
 * One server connection. The server multiplexes its clients onto it, so a conversation may be
 * open for several subscriptions at once: it stays open until the last one closes.
 */
class Connection {
  readonly #socket: WebSocket;
  readonly #server: Server;
  /** `<botId>:<conversationId>` → its watch and the subscriptions that have it open. */
  readonly #subscriptions = new Map<string, { stream: ConversationWatch; ids: Set<SubscriptionId> }>();
  readonly #detachHost: () => void;

  constructor(socket: WebSocket, server: Server) {
    this.#socket = socket;
    this.#server = server;
    socket.on("message", (data, isBinary) => {
      server.received++;
      server.requests++;
      void this.#onMessage(data, isBinary).finally(() => { server.requests--; });
    });
    socket.on("close", () => void this.dispose());
    // A message that breaks the protocol closes this connection; unhandled, it would end the runtime.
    socket.on("error", (error) => server.log(`server connection: ${error.message}`));
    this.#detachHost = server.host.attach((request) => this.send(request));
  }

  send(message: ServerMessage): void {
    if (this.#socket.readyState === WebSocket.OPEN) this.#socket.send(JSON.stringify(message));
  }

  async dispose(): Promise<void> {
    this.#detachHost();
    const streams = [...this.#subscriptions.values()];
    this.#subscriptions.clear();
    this.#server.connections.delete(this);
    await Promise.all(streams.map(({ stream }) => stream.stop().catch(() => {})));
  }

  async unsubscribeBot(botId: string): Promise<void> {
    for (const [key, { stream }] of this.#subscriptions) {
      if (!key.startsWith(`${botId}:`)) continue;
      this.#subscriptions.delete(key);
      await stream.stop().catch(() => {});
    }
  }

  async #onMessage(data: RawData, isBinary: boolean): Promise<void> {
    let id: string | number | undefined;
    try {
      if (isBinary) throw new Error("binary frames are not supported");
      const json: unknown = JSON.parse(data.toString());
      if (isHostReply(json)) {
        this.#server.host.deliver(json);
        return;
      }
      if (json && typeof json === "object" && "id" in json) {
        const candidate = (json as { id: unknown }).id;
        if (typeof candidate === "string" || typeof candidate === "number") id = candidate;
      }
      const parsed = requestSchema.safeParse(json);
      if (!parsed.success) {
        throw new Error(`invalid request: ${parsed.error.issues[0]?.message ?? "malformed"}`);
      }
      const afterReply: (() => void)[] = [];
      const result = await this.#handle(parsed.data, afterReply);
      this.send({ type: "result", id: parsed.data.id, data: result });
      for (const start of afterReply) start();
    } catch (error) {
      const message =
        error instanceof NotFoundError || error instanceof Error ? error.message : String(error);
      this.send({ type: "error", ...(id === undefined ? {} : { id }), message });
    }
  }

  #settings(): SettingsService {
    const settings = this.#server.settings;
    if (!settings) throw new Error("settings are not available on this server");
    return settings;
  }

  #runs(): NonNullable<BotServerOptions["runs"]> {
    const runs = this.#server.runs;
    if (!runs) throw new Error("running chats are not available on this server");
    return runs;
  }

  #user(): NonNullable<BotServerOptions["user"]> {
    const user = this.#server.user;
    if (!user) throw new Error("the user's name is not available on this server");
    return user;
  }

  async #handle(request: Request, afterReply: (() => void)[]): Promise<Replies[RequestType]> {
    const manager = this.#server.manager;
    const bot = (record: BotRecord) =>
      botSummary(record, manager.profiles, manager.modelStatus(record.id), manager.isSuspended(record.id));
    const moves = () => {
      const found = this.#server.moves;
      if (!found) throw new Error("channels cannot move on this server");
      return found;
    };
    const shared = () => {
      const found = this.#server.shared;
      if (!found) throw new Error("the shared settings are not available on this server");
      return found;
    };
    const profiles = () => {
      const store = manager.profiles;
      if (!store) throw new Error("model profiles are not available on this server");
      return store;
    };
    const listProfiles = (): ProfilesList => {
      const store = profiles();
      return {
        defaultId: store.defaultId,
        profiles: store.list().map((profile) => describeProfile(profile, store.defaultId)),
      };
    };
    switch (request.type) {
      case "bots.list":
        return { bots: (await manager.list()).map(bot) };
      case "bots.create":
        return { bot: bot(await manager.create(request.name, { first: request.first === true })) };
      case "bots.suspend":
        for (const connection of this.#server.connections) await connection.unsubscribeBot(request.botId);
        await manager.suspend(request.botId);
        return { suspended: true };
      case "bots.resume":
        await manager.resume(request.botId);
        return { resumed: true };
      case "bots.export":
        if (!manager.isSuspended(request.botId)) throw new Error("only a stopped channel can be written out");
        await moves().export(request.botId, request.dir);
        return { exported: true };
      case "bots.import":
        return { botId: await moves().import(request.dir) };
      case "bots.remove":
        for (const connection of this.#server.connections) await connection.unsubscribeBot(request.botId);
        await moves().remove(request.botId);
        return { removed: true };
      case "settings.changed":
        return { applied: await shared().replace(request.settings) };
      case "bots.delete": {
        for (const connection of this.#server.connections) {
          await connection.unsubscribeBot(request.botId);
        }
        return { deleted: await manager.delete(request.botId) };
      }
      case "bots.listDeleted":
        return {
          bots: (await manager.listDeleted()).map((record) => ({
            ...bot(record),
            deletedAt: record.deletedAt,
          })),
        };
      case "bots.restore": {
        const restored = await manager.restore(request.botId);
        return restored ? { restored: true, bot: bot(restored) } : { restored: false };
      }
      case "bots.purge":
        return { purged: true, ...(await manager.purge(request.botId)) };
      case "bots.rename":
        return { bot: bot(await manager.rename(request.botId, request.name)) };
      case "onboarding.status": {
        const settings = this.#settings();
        const signedIn = await settings.signedIn();
        const profile = profiles().resolve(undefined);
        const mainModelAvailable = profile.main ? await settings.modelAvailable(profile.main) : false;
        const status: OnboardingStatus = {
          profileId: profile.id,
          mainModel: profile.main ?? "",
          mainModelAvailable,
          signedIn,
          needed: !signedIn || !mainModelAvailable,
        };
        return status;
      }
      case "onboarding.setMainModel": {
        this.#settings().checkModel(request.model);
        const store = profiles();
        // The default profile, for every new bot.
        const saved = await store.setDefaultMain(request.model);
        // Saving waits for the model to reach every bot on the default profile, so the first bot's
        // greeting runs on it (or on the profile the user moved it to). Best-effort: the model is
        // saved either way, and the user can still write first.
        await manager
          .firstBot()
          .then(async (first) => {
            if (first) await (await manager.get(first.id)).greet();
          })
          .catch((error: unknown) => this.#server.log(`first channel greeting: ${String(error)}`));
        return { profile: describeProfile(saved, store.defaultId) };
      }
      case "profiles.list":
        return listProfiles();
      case "profiles.save": {
        const store = profiles();
        const { profile, create } = request;
        await store.save(
          {
            id: profile.id,
            name: profile.name,
            main: profile.main,
            ...(profile.reasoning ? { reasoning: profile.reasoning } : {}),
            ...(profile.fallbacks ? { fallbacks: profile.fallbacks } : {}),
            ...(profile.memoryModel ? { memoryModel: profile.memoryModel } : {}),
            ...(profile.memoryReasoning ? { memoryReasoning: profile.memoryReasoning } : {}),
            pool: profile.pool,
            ...(profile.guidance !== undefined ? { guidance: profile.guidance } : {}),
          },
          { create: create === true },
        );
        return listProfiles();
      }
      case "profiles.delete":
        await profiles().remove(request.profileId);
        return listProfiles();
      case "profiles.setDefault":
        await profiles().setDefault(request.profileId);
        return listProfiles();
      case "bots.setProfile":
        return {
          bot: bot(await manager.setProfile(request.botId, request.profileId ?? undefined)),
        };
      case "memory.list":
        await manager.record(request.botId);
        return { facts: [...(await manager.registry.memory(request.botId)).facts] };
      case "memory.add":
      case "memory.update":
      case "memory.delete": {
        await manager.record(request.botId);
        const edit: MemoryEdit =
          request.type === "memory.add"
            ? { kind: "add", text: request.text }
            : request.type === "memory.update"
              ? { kind: "update", fact: request.fact, text: request.text }
              : { kind: "delete", fact: request.fact };
        const saved = await manager.registry.updateMemory(request.botId, (memory) => ({
          facts: editFacts(memory.facts, edit),
          checkpoint: memory.checkpoint,
        }));
        this.#server.memoryChanged(request.botId);
        return { facts: [...saved.facts] };
      }
      case "account.notes":
        return { notes: shared().current.accountNotes };
      case "account.setNotes":
        await shared().update((current) => ({ ...current, accountNotes: request.notes }));
        return { saved: true };
      case "settings.accounts":
        return this.#settings().accounts();
      case "models.catalog":
        return this.#settings().modelCatalog();
      case "models.setRoles": {
        const { id: _id, type: _type, ...roles } = request;
        return { roles: await this.#settings().setRoles(roles), restartRequired: false };
      }
      case "models.setContextWindow":
        await this.#settings().setContextWindow(request.model, request.contextWindow);
        return { saved: true };
      case "tools.refresh":
        this.#server.host.toolsChanged();
        return { refreshing: true };
      case "runtime.status":
        return { bots: (await manager.list()).length };
      case "threads.list": {
        const target = await manager.get(request.botId);
        return { threads: (await target.threads(request.query)).map(thread) };
      }
      case "thread.fork": {
        const target = await manager.get(request.botId);
        const record = await target.fork({
          ...(request.conversationId === undefined
            ? {}
            : { fromConversationId: request.conversationId }),
          entryId: request.entryId,
        });
        this.#server.threadsChanged(request.botId);
        return { thread: thread(record) };
      }
      case "thread.setTitle": {
        await manager.get(request.botId);
        const record = await manager.registry.setThreadTitle(request.botId, request.conversationId, request.title);
        this.#server.threadsChanged(request.botId);
        return { thread: thread(record) };
      }
      case "thread.setPinned": {
        await manager.get(request.botId);
        const record = await manager.registry.setThreadPinned(
          request.botId,
          request.conversationId,
          request.pinned,
        );
        this.#server.threadsChanged(request.botId);
        return { thread: thread(record) };
      }
      case "thread.delete": {
        const target = await manager.get(request.botId);
        await target.deleteThread(request.conversationId);
        this.#server.threadsChanged(request.botId);
        return { deleted: true };
      }
      case "message.send": {
        const target = await manager.get(request.botId);
        if (request.routing && request.conversationId === undefined) {
          throw new Error("invalid request: routing needs a conversationId");
        }
        const attachments = request.attachments ?? [];
        if (!request.text.trim() && !attachments.length) {
          throw new Error("invalid request: a message needs text or an image");
        }
        const submit = async () => {
          const images = attachments.length
            ? { attachments, content: await hostImages(this.#server.host.call)(attachments) }
            : undefined;
          const { conversation, submission } = await target.send(
            request.text,
            request.conversationId,
            0,
            request.context,
            {
              routing: request.routing,
              from: request.from,
              ...(request.fromMachine ? { fromMachine: request.fromMachine } : {}),
              ...(images ? { images } : {}),
            },
          );
          return { conversationId: conversation.id, submissionId: submission.id };
        };
        return request.deliveryId ? this.#server.delivery(request.deliveryId, submit) : submit();
      }
      case "message.fromChannel": {
        const target = await manager.get(request.botId);
        const { conversation } = await target.send(request.text, request.conversationId, request.round, undefined, {
          routing: request.routing,
          fromBot: request.fromBot,
        });
        return { conversationId: conversation.id, name: target.record.name };
      }
      case "conversation.abort": {
        const target = await manager.get(request.botId);
        const conversation = await target.abort(request.conversationId);
        return { conversationId: conversation.id, stopped: true };
      }
      case "conversation.close": {
        const key = `${request.botId}:${request.conversationId}`;
        const open = this.#subscriptions.get(key);
        if (!open) return { closed: false };
        if (request.subscriptionId !== undefined) {
          if (!open.ids.delete(request.subscriptionId)) return { closed: false };
          if (open.ids.size) return { closed: true };
        }
        this.#subscriptions.delete(key);
        await open.stream.stop();
        return { closed: true };
      }
      case "conversation.open":
        return this.#open(request.botId, request.conversationId, afterReply, request.id);

      case "runs.list":
        return { runs: this.#runs().list() };
      case "user.get":
        return { name: await this.#user().name() };
      case "user.setName":
        return { name: await this.#user().setName(request.name) };
    }
  }

  async #open(
    botId: string,
    requested: number | undefined,
    afterReply: (() => void)[],
    subscriptionId: string | number,
  ): Promise<ConversationSnapshot> {
    const target = await this.#server.manager.get(botId);
    const main = await target.main();
    const conversation = await target.conversation(requested);
    const key = `${botId}:${conversation.id}`;

    // Watch first, then read history: events after the snapshot are never missed, and the
    // client de-duplicates entries by id.
    const stream = await conversation.watch(ctx, { min: HISTORY_LIMIT, max: HISTORY_LIMIT * 2 });
    if (this.#socket.readyState !== WebSocket.OPEN) {
      await stream.stop();
      throw new Error("connection closed");
    }
    const prior = this.#subscriptions.get(key);
    const ids = prior?.ids ?? new Set<SubscriptionId>();
    ids.add(subscriptionId);
    const open = { stream, ids };
    this.#subscriptions.set(key, open);
    await prior?.stream.stop();
    const { page, origin } = await Promise.all([
      conversation.entries({}, HISTORY_LIMIT, undefined, ctx),
      conversation.id === main.id
        ? undefined
        : this.#server.manager.registry.getThread(botId, conversation.id),
    ])
      .then(async ([page, record]) => {
        let origin = record ? page.items.find((entry) => entry.id === record.forkedAt) : undefined;
        if (record && !origin) {
          origin = (
            await conversation.entries(
              { minEntryId: toEntryId(record.forkedAt), maxEntryId: toEntryId(record.forkedAt) },
              1,
              undefined,
              ctx,
            )
          ).items[0];
        }
        return { page, origin: origin ? displayEntry(origin) : undefined };
      })
      .catch(async (error) => {
        await stream.stop();
        if (this.#subscriptions.get(key) === open) {
          ids.delete(subscriptionId);
          this.#subscriptions.delete(key);
        }
        throw error;
      });
    const entries = page.items
      .map(displayEntry)
      .filter((entry): entry is DisplayEntry => entry !== undefined)
      .reverse();

    const conversationId = conversation.id;
    let previous = stream.value;
    afterReply.push(() => {
      if (this.#subscriptions.get(key) !== open) return;
      stream.start(async (call) => {
        if (this.#subscriptions.get(key) !== open) return;
        if (call.kind === "failed") {
          this.send({
            type: "event",
            botId,
            conversationId,
            event: { kind: "error", message: "Conversation updates temporarily unavailable" },
          });
          return;
        }
        let current = call.value;
        const last = previous.entries.at(-1)?.id;
        // Recover entries skipped when a slow listener falls behind the window.
        if (current.before !== undefined && (last === undefined || current.before > last)) {
          const recovered = [];
          let cursor: import("@earendil-works/pi-durable").Cursor | undefined;
          do {
            const page = await conversation.entries(
              {
                ...(last === undefined ? {} : { minEntryId: last }),
                maxEntryId: current.before,
                order: "ascending",
              },
              HISTORY_LIMIT,
              cursor,
              ctx,
            );
            recovered.push(...page.items);
            cursor = page.next;
          } while (cursor !== undefined);
          current = { ...current, entries: [...recovered, ...current.entries] };
        }
        for (const event of streamEvents(previous, current)) {
          this.send({ type: "event", botId, conversationId, event });
        }
        previous = call.value;
      });
    });
    void stream.closed.then((end) => {
      if (this.#subscriptions.get(key) !== open) return;
      this.#subscriptions.delete(key);
      // Reconnect reloads both the snapshot and its subscription after a failed watch.
      if (end.kind !== "stopped" && this.#socket.readyState === WebSocket.OPEN)
        this.#socket.close(1012, "Conversation subscription ended");
    });

    const streaming = assistantText(
      (stream.value.docs["pi.live"] as LiveState | undefined)?.generation?.message,
    );
    return {
      botId,
      conversationId,
      subscriptionId,
      mainConversationId: main.id,
      ...(origin ? { threadOrigin: origin } : {}),
      entries,
      running: (stream.value.docs["pi.live"] as LiveState | undefined)?.run !== undefined,
      ...(streaming ? { streaming } : {}),
    };
  }
}

function isHostReply(value: unknown): value is HostReply {
  if (!value || typeof value !== "object") return false;
  const { type, id } = value as { type?: unknown; id?: unknown };
  return (type === "host.result" || type === "host.error") && typeof id === "string";
}

class Server {
  /**
   * One submission per delivery id. A retry that overlaps the original joins it, a later one
   * finds it accepted, and only a retry after a crash in between can repeat it.
   */
  delivery<T>(id: string, submit: () => Promise<T>): Promise<T | { duplicate: true }> {
    const running = this.#deliveries.get(id) as Promise<T | { duplicate: true }> | undefined;
    if (running) return running;
    const registry = this.manager.registry;
    const work = (async (): Promise<T | { duplicate: true }> => {
      if (!(await registry.claimDelivery(id))) return { duplicate: true };
      try {
        const result = await submit();
        await registry.acceptDelivery(id);
        return result;
      } catch (error) {
        await registry.releaseDelivery(id);
        throw error;
      }
    })().finally(() => this.#deliveries.delete(id));
    this.#deliveries.set(id, work);
    return work;
  }

  readonly manager: BotManager;
  readonly host: HostLink;
  readonly settings: SettingsService | undefined;
  requests = 0;
  received = 0;
  readonly connections = new Set<Connection>();
  readonly #deliveries = new Map<string, Promise<unknown>>();
  readonly user: BotServerOptions["user"];
  readonly runs: BotServerOptions["runs"];
  readonly shared: BotServerOptions["shared"];
  readonly moves: BotServerOptions["moves"];
  readonly log: (message: string) => void;

  constructor(options: BotServerOptions) {
    this.manager = options.manager;
    this.host = options.host;
    this.settings = options.settings;
    this.user = options.user;
    this.runs = options.runs;
    this.shared = options.shared;
    this.moves = options.moves;
    this.log = options.log ?? (() => {});
  }

  broadcast(message: ServerMessage): void {
    for (const connection of this.connections) connection.send(message);
  }

  threadsChanged(botId: string): void {
    this.broadcast({ type: "threads.changed", botId });
  }

  memoryChanged(botId: string): void {
    this.broadcast({ type: "memory.changed", botId });
  }
}

/** The largest message either way, as the server's own limit (`BotsConnection`). */
const MAX_MESSAGE = 64 * 1024 * 1024;

/**
 * Listen for the server's WebSocket on the Unix socket `options.socket` (any request path). The
 * socket's private directory is the only gate: there is no bearer and no handshake.
 */
export async function startServer(options: BotServerOptions): Promise<BotServer> {
  const state = new Server(options);
  const log = state.log;
  const http = createServer((_request, response) => {
    response.writeHead(404, { "content-type": "text/plain" }).end("not found");
  });
  const wss = new WebSocketServer({ noServer: true, maxPayload: MAX_MESSAGE });
  http.on("upgrade", (request, socket, head) => {
    wss.handleUpgrade(request, socket, head, (ws) => {
      state.connections.add(new Connection(ws, state));
    });
  });

  // A socket left by a runtime that did not exit cleanly would refuse the listen.
  await rm(options.socket, { force: true });
  await new Promise<void>((resolvePromise, reject) => {
    http.once("error", reject);
    http.listen(options.socket, () => {
      http.off("error", reject);
      resolvePromise();
    });
  });
  await chmod(options.socket, 0o600);
  log(`channels runtime listening on ${options.socket}`);

  return {
    socket: options.socket,
    idleCheckpoint() {
      const before = state.received;
      const idle = state.requests === 0;
      return () => idle && state.received === before;
    },
    botsChanged: () => state.broadcast({ type: "bots.changed" }),
    threadsChanged: (botId) => state.threadsChanged(botId),
    memoryChanged: (botId) => state.memoryChanged(botId),
    broadcast: (message) => state.broadcast(message),
    async close() {
      await Promise.all([...state.connections].map((connection) => connection.dispose()));
      for (const client of wss.clients) client.terminate();
      wss.close();
      await new Promise<void>((done) => http.close(() => done()));
      await rm(options.socket, { force: true });
    },
  };
}
