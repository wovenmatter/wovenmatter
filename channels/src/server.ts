import { chmod, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  type Conversation, ConversationBusy, type ConversationView, type ConversationWatch, type EntryRecord,
  type InboxState, type LiveState,
} from "@earendil-works/pi-durable";
import { type RawData, WebSocket, WebSocketServer } from "ws";
import { messageFiles } from "./attachments.ts";
import type { ChannelManager, ModelStatus } from "./channels.ts";
import { MessageExpired, NotFoundError, ThreadNotFoundError } from "./channels.ts";
import { entryPlan } from "./checklist.ts";
import { goalText } from "./goals.ts";
import type { HostLink } from "./host/link.ts";
import { entryId as toEntryId } from "./ids.ts";
import { editFacts, type MemoryEdit } from "./memory.ts";
import { describeProfile, type ProfileStore } from "./profiles.ts";
import {
  type ChannelRun,
  type ChannelSummary,
  type ConversationHistory,
  type ConversationSnapshot,
  type HostReply,
  type OnboardingStatus,
  type PlanItem,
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
import type { ChannelRecord, ThreadRecord } from "./storage/registry.ts";
import { assistantText, type DisplayEntry, displayEntry, inputClientId, type MessageSender } from "./transcript.ts";

const ctx = BACKGROUND_CONTEXT;
const HISTORY_LIMIT = 200;

/** Advance by raw entries even when a whole page is invisible. A thread's
 * inherited entries precede its own, so the first inherited entry ends it. */
function historyPage(
  conversation: Conversation,
  page: Awaited<ReturnType<Conversation["entries"]>>,
): ConversationHistory {
  const oldest = page.items.at(-1);
  const entries = page.items
    .filter((entry) => entry.conversationId === conversation.id)
    .map(displayEntry)
    .filter((entry): entry is DisplayEntry => entry !== undefined)
    .reverse();
  return {
    entries,
    ...(page.next && oldest?.conversationId === conversation.id && oldest.id > 0
      ? { beforeEntryId: oldest.id }
      : {}),
  };
}

export type ChannelServerOptions = {
  /** The Unix socket to listen on; its directory keeps others out. */
  readonly socket: string;
  /** The host interface, carried on the server's connection. */
  readonly host: HostLink;
  readonly manager: ChannelManager;
  readonly log?: (message: string) => void;
  /** Settings backend; without it the settings requests fail. */
  readonly settings?: SettingsService;
  /** What channels call the user ("" for none); without it the `user.*` requests fail. */
  readonly user?: { name(): Promise<string>; setName(name: string): Promise<string> };
  /** Channels' chats with a turn running; without it `runs.list` fails. */
  readonly runs?: { list(): ChannelRun[] };
  /** The shared settings; without them the account notes requests fail. */
  readonly shared?: SettingsStore;
  /** Moving a channel to or from another machine; without it the move requests fail. */
  readonly moves?: ChannelMoves;
};

/** What a move asks of this runtime (`move.ts`). */
export type ChannelMoves = {
  /** Writes the stopped channel and its files into `dir`. */
  export(channelId: string, dir: string): Promise<void>;
  /** Reads a channel written by `export` from `dir` and opens it. Returns its id. */
  import(dir: string): Promise<string>;
  /** Drops the channel: it runs on the other machine now. */
  remove(channelId: string): Promise<void>;
};

export type ChannelServer = {
  readonly socket: string;
  idleCheckpoint(): () => boolean;
  /** Tell every client the channel list changed. */
  channelsChanged(): void;
  /** Tell every client a channel's thread list changed. */
  threadsChanged(channelId: string): void;
  /** Tell every client a channel's memory changed (an extraction added facts). */
  memoryChanged(channelId: string): void;
  broadcast(message: ServerMessage): void;
  close(): Promise<void>;
};

/** How clients see a channel: its profile's name, and model names only in a usage-limit status. */
const channelSummary = (
  record: ChannelRecord,
  profiles: ProfileStore | undefined,
  status?: ModelStatus,
  moving?: boolean,
): ChannelSummary => {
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

/** Whether the running reply made the entry. */
const inRun = (live: LiveState | undefined, entry: EntryRecord) =>
  live?.run?.first !== undefined && entry.id >= live.run.first;

/**
 * The running reply's plan, read back from the transcript, which keeps every entry through a
 * compaction, a restart and a move: whoever opens the conversation part-way sees it too.
 */
async function runningPlan(
  conversation: Conversation,
  live: LiveState | undefined,
): Promise<PlanItem[] | undefined> {
  const first = live?.run?.first;
  if (first === undefined) return undefined;
  let cursor: Parameters<Conversation["entries"]>[2];
  do {
    const page = await conversation.entries({ minEntryId: first, order: "descending" }, HISTORY_LIMIT, cursor, ctx);
    for (const entry of page.items) {
      const plan = entryPlan(entry);
      if (plan) return plan;
    }
    cursor = page.next;
  } while (cursor !== undefined);
  return undefined;
}

/** The app's names of the messages queued behind the running reply, among a conversation's documents. */
function waitingMessages(docs: ConversationView["docs"]): string[] {
  const items = (docs["pi.inbox"] as InboxState | undefined)?.items ?? [];
  return items.flatMap((item) => inputClientId(item.entry) ?? []);
}

/** Translate conversation revisions into the existing client protocol. */
export function streamEvents(
  previous: Pick<ConversationView, "entries" | "docs">,
  current: Pick<ConversationView, "entries" | "docs">,
): StreamEvent[] {
  const before = previous.docs["pi.live"] as LiveState | undefined;
  const live = current.docs["pi.live"] as LiveState | undefined;
  const out: StreamEvent[] = [];
  const oldEntries = new Map(previous.entries.map((entry) => [entry.id, entry]));
  // A run can follow another without a pause between them; the plan of the one before does not carry over.
  let plan: PlanItem[] | undefined = before?.run && before.run.first !== live?.run?.first ? [] : undefined;
  for (const entry of current.entries) {
    if (JSON.stringify(oldEntries.get(entry.id)) === JSON.stringify(entry)) continue;
    const display = displayEntry(entry);
    if (display) out.push({ kind: "entry", entry: display });
    if (inRun(live, entry)) plan = entryPlan(entry) ?? plan;
  }
  // Deliver the input before starting the clock. Otherwise a new run can briefly
  // reopen an earlier turn that stopped without a final assistant entry.
  if (live?.run && !before?.run) out.push({ kind: "run", state: "start" });
  if (live?.run && plan) out.push({ kind: "plan", plan });
  const goal = goalText(current.docs);
  if (goal !== goalText(previous.docs)) out.push({ kind: "goal", ...(goal ? { goal } : {}) });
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
  /** `<channelId>:<conversationId>` → its watch and the subscriptions that have it open. */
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

  async unsubscribeChannel(channelId: string): Promise<void> {
    for (const [key, { stream }] of this.#subscriptions) {
      if (!key.startsWith(`${channelId}:`)) continue;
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
      const result = await this.#server.once(parsed.data, () => this.#handle(parsed.data, afterReply));
      if (parsed.data.type === "conversation.open") {
        // Another open of it that failed meanwhile ended its watch: refused, so it is opened again.
        const { channelId, conversationId } = result as ConversationSnapshot;
        if (!this.#subscriptions.get(`${channelId}:${conversationId}`)?.ids.has(parsed.data.id))
          throw new Error("Conversation updates temporarily unavailable");
      }
      this.send({ type: "result", id: parsed.data.id, data: result });
      for (const start of afterReply) start();
    } catch (error) {
      const message =
        error instanceof NotFoundError || error instanceof Error ? error.message : String(error);
      const code = error instanceof ThreadNotFoundError ? { code: "notFound" as const } : {};
      this.send({ type: "error", ...(id === undefined ? {} : { id }), message, ...code });
    }
  }

  #settings(): SettingsService {
    const settings = this.#server.settings;
    if (!settings) throw new Error("settings are not available on this server");
    return settings;
  }

  #runs(): NonNullable<ChannelServerOptions["runs"]> {
    const runs = this.#server.runs;
    if (!runs) throw new Error("running chats are not available on this server");
    return runs;
  }

  #user(): NonNullable<ChannelServerOptions["user"]> {
    const user = this.#server.user;
    if (!user) throw new Error("the user's name is not available on this server");
    return user;
  }

  async #handle(request: Request, afterReply: (() => void)[]): Promise<Replies[RequestType]> {
    const manager = this.#server.manager;
    const channel = (record: ChannelRecord) =>
      channelSummary(record, manager.profiles, manager.modelStatus(record.id), manager.isSuspended(record.id));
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
      case "channels.list":
        return { channels: (await manager.list()).map(channel) };
      case "channels.create":
        return { channel: channel(await manager.create(request.name, { first: request.first === true })) };
      case "channels.suspend":
        for (const connection of this.#server.connections) await connection.unsubscribeChannel(request.channelId);
        await manager.suspend(request.channelId);
        return { suspended: true };
      case "channels.resume":
        await manager.resume(request.channelId);
        return { resumed: true };
      case "channels.export":
        if (!manager.isSuspended(request.channelId)) throw new Error("only a stopped channel can be written out");
        await moves().export(request.channelId, request.dir);
        return { exported: true };
      case "channels.import":
        return { channelId: await moves().import(request.dir) };
      case "channels.remove":
        for (const connection of this.#server.connections) await connection.unsubscribeChannel(request.channelId);
        await moves().remove(request.channelId);
        return { removed: true };
      case "settings.changed":
        return { applied: await shared().replace(request.settings) };
      case "channels.delete": {
        for (const connection of this.#server.connections) {
          await connection.unsubscribeChannel(request.channelId);
        }
        return { deleted: await manager.delete(request.channelId) };
      }
      case "channels.listDeleted":
        return {
          channels: (await manager.listDeleted()).map((record) => ({
            ...channel(record),
            deletedAt: record.deletedAt,
          })),
        };
      case "channels.restore": {
        const restored = await manager.restore(request.channelId);
        return restored ? { restored: true, channel: channel(restored) } : { restored: false };
      }
      case "channels.purge":
        return { purged: true, ...(await manager.purge(request.channelId)) };
      case "channels.rename":
        return { channel: channel(await manager.rename(request.channelId, request.name)) };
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
        // The default profile, for every new channel.
        const saved = await store.setDefaultMain(request.model);
        // Saving waits for the model to reach every channel on the default profile, so the first channel's
        // greeting runs on it (or on the profile the user moved it to). Best-effort: the model is
        // saved either way, and the user can still write first.
        await manager
          .firstChannel()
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
            ...(profile.speed ? { speed: profile.speed } : {}),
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
      case "channels.setProfile":
        return {
          channel: channel(await manager.setProfile(request.channelId, request.profileId ?? undefined)),
        };
      case "memory.list":
        await manager.record(request.channelId);
        return { facts: [...(await manager.registry.memory(request.channelId)).facts] };
      case "memory.add":
      case "memory.update":
      case "memory.delete": {
        await manager.record(request.channelId);
        const edit: MemoryEdit =
          request.type === "memory.add"
            ? { kind: "add", text: request.text }
            : request.type === "memory.update"
              ? { kind: "update", fact: request.fact, text: request.text }
              : { kind: "delete", fact: request.fact };
        const saved = await manager.registry.updateMemory(request.channelId, (memory) => ({
          facts: editFacts(memory.facts, edit),
          checkpoint: memory.checkpoint,
        }));
        this.#server.memoryChanged(request.channelId);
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
      case "models.setContextWindow":
        await this.#settings().setContextWindow(request.model, request.contextWindow);
        return { saved: true };
      case "tools.refresh":
        this.#server.host.toolsChanged();
        return { refreshing: true };
      case "localServers.changed":
        this.#server.host.localServersChanged();
        return { refreshing: true };
      case "threads.list": {
        const target = await manager.get(request.channelId);
        return { threads: (await target.threads(request.query)).map(thread) };
      }
      case "thread.fork": {
        const target = await manager.get(request.channelId);
        const record = await target.fork({
          ...(request.conversationId === undefined
            ? {}
            : { fromConversationId: request.conversationId }),
          entryId: request.entryId,
        });
        manager.threadsChanged(request.channelId);
        return { thread: thread(record) };
      }
      case "thread.setTitle": {
        await manager.get(request.channelId);
        const record = await manager.registry.setThreadTitle(request.channelId, request.conversationId, request.title);
        manager.threadsChanged(request.channelId);
        return { thread: thread(record) };
      }
      case "thread.setPinned": {
        await manager.get(request.channelId);
        const record = await manager.registry.setThreadPinned(
          request.channelId,
          request.conversationId,
          request.pinned,
        );
        manager.threadsChanged(request.channelId);
        return { thread: thread(record) };
      }
      case "thread.delete": {
        const target = await manager.get(request.channelId);
        const { stopped } = await target.deleteThread(request.conversationId);
        // Deleted from here on: neither the reply nor the library waits for a tool slow to stop.
        stopped.catch((error: unknown) => {
          this.#server.log(`channel ${request.channelId}: a deleted thread did not stop yet: ${String(error)}`);
        });
        manager.threadsChanged(request.channelId);
        return { deleted: true };
      }
      case "message.send": {
        // A timer is refused, with the reason, by a runtime that does not run its channel: the server does not know.
        const notRunning = async () => (request.expiresAt === undefined ? undefined : manager.notRunning(request.channelId));
        // What stops a channel can come just after it took the message: then that is the answer.
        const accepted = async () => {
          if (request.expiresAt === undefined || !request.deliveryId || request.conversationId === undefined) return undefined;
          const sent = await manager.accepted(request.channelId, request.conversationId, request.deliveryId);
          return sent && { duplicate: true as const, ...sent };
        };
        const refused = await notRunning();
        if (refused) return (await accepted()) ?? { notRunning: refused };
        try {
          const target = await manager.get(request.channelId);
          if (request.routing && request.conversationId === undefined) {
            throw new Error("invalid request: routing needs a conversationId");
          }
          const attachments = request.attachments ?? [];
          if (!request.text.trim() && !attachments.length) {
            throw new Error("invalid request: a message needs text or a file");
          }
          const from: MessageSender | undefined = request.from
            ? { ...request.from, ...(request.report ? { source: "subagent", outcome: request.report } : {}) }
            : request.outsideAgent ? { name: request.outsideAgent } : undefined;
          const submit = async () => {
            const { conversation, submission, repeated, entry, revision: taken, acceptedAt } = await target.send(
              request.text,
              request.conversationId,
              0,
              request.context,
              {
                routing: request.routing,
                ...(from ? { from } : {}),
                ...(request.whenBusy ? { whenBusy: request.whenBusy } : {}),
                ...(request.deliveryId ? { requestId: request.deliveryId } : {}),
                ...(request.expiresAt !== undefined ? { expiresAt: request.expiresAt } : {}),
                check: async () => {
                  if (await notRunning()) throw new Error("the channel does not run here now");
                },
                ...(request.fromMachine ? { fromMachine: request.fromMachine } : {}),
                ...(attachments.length ? { files: () => messageFiles(this.#server.host.call, attachments) } : {}),
                ...(request.clientId ? { clientId: request.clientId } : {}),
              },
            );
            const revision = request.clientId ? { revision: taken } : {};
            if (repeated) return { duplicate: true as const, ...(request.clientId && entry ? { entry } : {}), ...revision, acceptedAt };
            return { conversationId: conversation.id, submissionId: submission.id, ...revision, acceptedAt };
          };
          // A timer always goes to the same conversation, which knows its id.
          return await (request.deliveryId && request.expiresAt === undefined
            ? this.#server.delivery(request.deliveryId, request.channelId, submit)
            : submit());
        } catch (error) {
          if (error instanceof MessageExpired) return { expired: true };
          if (request.whenBusy && error instanceof ConversationBusy) return { busy: true };
          // Stopped meanwhile, whichever step that failed.
          const sent = await accepted();
          if (sent) return sent;
          const stopped = await notRunning();
          if (stopped) return { notRunning: stopped };
          throw error;
        }
      }
      case "message.fromChannel": {
        const target = await manager.get(request.channelId);
        const { conversation } = await target.send(request.text, request.conversationId, request.round, undefined, {
          routing: request.routing,
          fromChannel: request.fromChannel,
        });
        return { conversationId: conversation.id, name: target.record.name };
      }
      case "conversation.history": {
        const target = await manager.get(request.channelId);
        const conversation = await target.conversation(request.conversationId);
        let before = request.beforeEntryId;
        // Skip runs of bookkeeping here, but bound the work of any one request.
        for (let pages = 1; ; pages++) {
          const page = await conversation.entries({ maxEntryId: toEntryId(before - 1) }, HISTORY_LIMIT, undefined, ctx);
          const history = historyPage(conversation, page);
          if (history.entries.length || !history.beforeEntryId || pages === 4) return history;
          before = history.beforeEntryId;
        }
      }
      case "conversation.abort": {
        const target = await manager.get(request.channelId);
        const conversation = await target.abort(request.conversationId);
        return { conversationId: conversation.id, stopped: true };
      }
      case "conversation.goal": {
        const target = await manager.get(request.channelId);
        const conversation = await target.setGoal(request.goal, request.conversationId, request.fromMachine);
        return { conversationId: conversation.id, ...(request.goal ? { goal: request.goal } : {}) };
      }
      case "conversation.close": {
        const key = `${request.channelId}:${request.conversationId}`;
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
        return this.#open(request.channelId, request.conversationId, afterReply, request.id);

      case "runs.list":
        return { runs: this.#runs().list() };
      case "user.get":
        return { name: await this.#user().name() };
      case "user.setName":
        return { name: await this.#user().setName(request.name) };
    }
  }

  async #open(
    channelId: string,
    requested: number | undefined,
    afterReply: (() => void)[],
    subscriptionId: string | number,
  ): Promise<ConversationSnapshot> {
    const target = await this.#server.manager.get(channelId);
    const main = await target.main();
    const conversation = await target.conversation(requested);
    const key = `${channelId}:${conversation.id}`;

    // Watch first, then read history: events after the snapshot are never missed, and the
    // client de-duplicates entries by id.
    let revision = target.revision;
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
    const live = stream.value.docs["pi.live"] as LiveState | undefined;
    const { page, origin, plan } = await Promise.all([
      conversation.entries({}, HISTORY_LIMIT, undefined, ctx),
      conversation.id === main.id
        ? undefined
        : this.#server.manager.registry.getThread(channelId, conversation.id),
      runningPlan(conversation, live),
    ])
      .then(async ([page, record, plan]) => {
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
        return { page, origin: origin ? displayEntry(origin) : undefined, plan };
      })
      .catch(async (error) => {
        await stream.stop();
        ids.delete(subscriptionId);
        if (this.#subscriptions.get(key) === open) {
          this.#subscriptions.delete(key);
          // It had taken over the watch of those who have it open already.
          if (ids.size) this.send({ type: "conversation.closed", channelId, conversationId: conversation.id });
        }
        throw error;
      });
    const conversationId = conversation.id;
    let previous = stream.value;
    afterReply.push(() => {
      if (this.#subscriptions.get(key) !== open) return;
      stream.start(async (call) => {
        if (this.#subscriptions.get(key) !== open) return;
        if (call.kind === "failed") {
          this.send({
            type: "event",
            channelId,
            conversationId,
            event: { kind: "error", message: "Conversation updates temporarily unavailable" },
          });
          return;
        }
        let current = call.value;
        const now = target.revision;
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
          this.send({ type: "event", channelId, conversationId, event });
        }
        // After the entries: one that left the queue for the chat has come by now. Also unchanged after a message
        // was taken, which can have come and gone since the last time.
        const waiting = waitingMessages(current.docs);
        if (now !== revision || JSON.stringify(waiting) !== JSON.stringify(waitingMessages(previous.docs))) {
          this.send({ type: "event", channelId, conversationId, event: { kind: "waiting", waiting, revision: now } });
        }
        revision = now;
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

    const streaming = assistantText(live?.generation?.message);
    const goal = goalText(stream.value.docs);
    return {
      channelId,
      conversationId,
      subscriptionId,
      mainConversationId: main.id,
      ...(origin ? { threadOrigin: origin } : {}),
      ...historyPage(conversation, page),
      running: live?.run !== undefined,
      ...(streaming ? { streaming } : {}),
      ...(plan?.length ? { plan } : {}),
      ...(goal ? { goal } : {}),
      waiting: waitingMessages(previous.docs),
      revision,
    };
  }
}

function isHostReply(value: unknown): value is HostReply {
  if (!value || typeof value !== "object") return false;
  const { type, id } = value as { type?: unknown; id?: unknown };
  return (type === "host.result" || type === "host.error") && typeof id === "string";
}

/** How many of one timer's messages, of all its times, may hang here before no more are taken. */
const MAX_WAITING = 10;

class Server {
  /**
   * One submission per delivery id. A retry that overlaps the original joins it, a later one
   * finds it accepted. One this record does not know (a crash came in between, the record expired,
   * or the channel has moved) is submitted again, and is still the same message by its `requestId`.
   */
  delivery<T>(id: string, channelId: string, submit: () => Promise<T>): Promise<T | { duplicate: true }> {
    const running = this.#deliveries.get(id) as Promise<T | { duplicate: true }> | undefined;
    if (running) return running;
    const registry = this.manager.registry;
    const work = (async (): Promise<T | { duplicate: true }> => {
      if (!(await registry.claimDelivery(id, channelId))) return { duplicate: true };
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

  /**
   * A timer's message sent again while the one before may still be taken adds nothing. Once that one's
   * time is over it no longer counts, however long it hangs: it is refused if it goes on, and what it
   * saved already is found by its `requestId`. At most `MAX_WAITING` of one timer wait at once: its
   * delivery ids are `timer:<entry>@<time>`.
   */
  async once<T>(request: Request, handle: () => Promise<T>): Promise<T | { pending: true }> {
    if (request.type !== "message.send" || request.expiresAt === undefined || !request.deliveryId) return handle();
    const { deliveryId, expiresAt } = request;
    const timer = deliveryId.slice(0, deliveryId.lastIndexOf("@") + 1);
    const before = [...this.#sending].filter((sent) => sent.timer === timer);
    if (before.length >= MAX_WAITING || before.some((sent) => sent.deliveryId === deliveryId && Date.now() <= sent.expiresAt)) {
      return { pending: true };
    }
    const sent = { timer, deliveryId, expiresAt };
    this.#sending.add(sent);
    try {
      return await handle();
    } finally {
      this.#sending.delete(sent);
    }
  }

  readonly manager: ChannelManager;
  readonly host: HostLink;
  readonly settings: SettingsService | undefined;
  requests = 0;
  received = 0;
  readonly connections = new Set<Connection>();
  readonly #deliveries = new Map<string, Promise<unknown>>();
  readonly #sending = new Set<{ readonly timer: string; readonly deliveryId: string; readonly expiresAt: number }>();
  readonly user: ChannelServerOptions["user"];
  readonly runs: ChannelServerOptions["runs"];
  readonly shared: ChannelServerOptions["shared"];
  readonly moves: ChannelServerOptions["moves"];
  readonly log: (message: string) => void;

  constructor(options: ChannelServerOptions) {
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

  threadsChanged(channelId: string): void {
    this.broadcast({ type: "threads.changed", channelId });
  }

  memoryChanged(channelId: string): void {
    this.broadcast({ type: "memory.changed", channelId });
  }
}

/** The largest message either way, as the server's own limit (`ChannelsConnection`). */
const MAX_MESSAGE = 64 * 1024 * 1024;

/**
 * Listen for the server's WebSocket on the Unix socket `options.socket` (any request path). The
 * socket's private directory is the only gate: there is no bearer and no handshake.
 */
export async function startServer(options: ChannelServerOptions): Promise<ChannelServer> {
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
    channelsChanged: () => state.broadcast({ type: "channels.changed" }),
    threadsChanged: (channelId) => state.threadsChanged(channelId),
    memoryChanged: (channelId) => state.memoryChanged(channelId),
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
