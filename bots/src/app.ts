import { existsSync } from "node:fs";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import type { Models } from "@earendil-works/pi-ai";
import type { SqliteDatabase } from "@earendil-works/pi-durable/storage/sqlite";
import { createNodePiImages } from "@earendil-works/pi-durable/images/pi-images/node";
import { createBotHarnessOptions } from "./agent.ts";
import { BotManager } from "./bots.ts";
import { CLAUDE_SUBSCRIPTION_PROVIDER } from "./claude/provider.ts";
import {
  type ModelRef,
  normalizeProfiles,
  parseModelRef,
  profilesToRaw,
  type RuntimeConfig,
} from "./config.ts";
import { type BotEnvironmentAdapter, LocalBotEnvironment } from "./env.ts";
import { gatewayTools } from "./gateway-tools.ts";
import { HostLink } from "./host/link.ts";
import { ServerCredentials } from "./host/credentials.ts";
import { ModelAvailability } from "./limits.ts";
import { MemoryExtractor, memorySection } from "./memory.ts";
import { LibraryMirror } from "./mirror.ts";
import { exportChannel, importChannel, removeChannel } from "./move.ts";
import { FileModelsStore } from "./model-catalog.ts";
import { isLocalServer } from "./local-servers.ts";
import { botLocalServers, checkModelRoles, createBotModels, refreshBotModels } from "./models.ts";
import { wovenTools } from "./woven-tools.ts";
import { ProfileStore } from "./profiles.ts";
import { BotRuns } from "./runs.ts";
import { type BotServer, type ChannelMoves, startServer } from "./server.ts";
import type { SearchProviderId } from "./protocol.ts";
import { SettingsService } from "./settings/service.ts";
import { SettingsStore, startingSettings } from "./settings/store.ts";
import { openSharedDatabase } from "./storage/database.ts";
import { ACCOUNT_NOTE, BotRegistry, USER_NAME } from "./storage/registry.ts";
import { TitleGenerator } from "./titles.ts";
import { carryEngineFiles, EARLIER_ENGINE_EMPTIED } from "./carry.ts";
import { type BotPlatform, checkUserName, forgetBotMessages } from "./tools.ts";

export type BotsRuntime = {
  readonly db: SqliteDatabase;
  readonly models: Models;
  readonly manager: BotManager;
  readonly host: HostLink;
  readonly availability: ModelAvailability;
  readonly server: BotServer;
  readonly env?: BotEnvironmentAdapter;
  readonly mirror: LibraryMirror;
  readonly settings: SettingsStore;
  idleForUpdate(): Promise<boolean>;
  close(): Promise<void>;
};

export type StartOptions = {
  /** Override the pi-ai models (tests use the faux provider). */
  readonly models?: Models;
  /** Where bots' tools run; defaults to each bot's folder on this machine. `null`: no tools. */
  readonly env?: BotEnvironmentAdapter | null;
  /** Settings store override (tests keep settings in memory). */
  readonly settings?: SettingsStore;
  /** Pi's model catalog service (tests point it at a fake). */
  readonly catalog?: { readonly fetch?: typeof fetch; readonly baseUrl?: string; readonly now?: () => number };
  /** How long a host request waits for the server (tests shorten it). */
  readonly hostTimeoutMs?: number;
  /** Library copy timing (tests shorten it). */
  readonly mirror?: { readonly debounceMs?: number; readonly sweepMs?: number };
  readonly log?: (message: string) => void;
};

/** Open the database, settings, models and every bot, then listen. */
export async function startRuntime(
  config: RuntimeConfig,
  options: StartOptions = {},
): Promise<BotsRuntime> {
  const log = options.log ?? ((message: string) => console.error(message));
  let settingsService: SettingsService | undefined;
  let server: BotServer | undefined;
  let manager: BotManager | undefined;
  let memory: MemoryExtractor | undefined;
  let mirror: LibraryMirror | undefined;
  let refreshModels: (how?: Parameters<typeof refreshBotModels>[1]) => Promise<void> = async () => {};
  let loadLocalServers: () => Promise<void> = async () => {};
  const stopLocalServers: (() => void)[] = [];
  const host = new HostLink(options.hostTimeoutMs ? { timeoutMs: options.hostTimeoutMs } : {});
  const db = await openSharedDatabase(config.paths.database);
  const registry = new BotRegistry(db);
  await registry.createTables();
  // The library's settings, or this machine's from an earlier release, carried over once the
  // server is reached.
  let carrySettings = false;
  const settings =
    options.settings ??
    (await (async () => {
      const start = await startingSettings(config.settings, config.paths.settings, async () => ({
        userName: (await registry.note(USER_NAME))?.text.trim(),
        accountNotes: (await registry.note(ACCOUNT_NOTE))?.text,
      }));
      carrySettings = start.carry;
      return new SettingsStore(start.settings, async (value) => {
        await host.call("settings.write", { settings: value });
      });
    })());
  const runs = new BotRuns({
    notify: (run) => server?.broadcast({ type: "runs.changed", ...run }),
    log,
  });
  // A new key or sign-in ends what the old one's usage limits said.
  let limits: ModelAvailability | undefined;
  const credentials = new ServerCredentials(host.call, (provider) => limits?.clear(provider));
  const searchProvider = async (): Promise<SearchProviderId | undefined> =>
    (await host.call("credentials", { provider: "web-search" }).catch(() => undefined))?.searchProvider;
  const platform: BotPlatform = {
    manager: () => {
      if (!manager) throw new Error("channels are still starting");
      return manager;
    },
    settings: () => settingsService,
    get maxMessagesPerHourPerPair() {
      return settings.current.bot_to_bot.max_messages_per_hour_per_pair;
    },
    get maxRoundsPerRequest() {
      return settings.current.bot_to_bot.max_rounds_per_request;
    },
    userName: async () => settings.current.userName.trim() || undefined,
    setUserName: async (name) => {
      const saved = checkUserName(name);
      await settings.update((current) => ({ ...current, userName: saved }));
      server?.broadcast({ type: "user.changed" });
      return saved;
    },
    accountNotes: () => settings.current.accountNotes,
    setAccountNotes: async (notes) => {
      await settings.update((current) => ({ ...current, accountNotes: notes }));
    },
    channels: async () => (await host.call("channels.list", {})).channels,
    elsewhere: (request) => host.call("channels.call", { request }),
  };
  const env: BotEnvironmentAdapter | undefined =
    options.env === null ? undefined : (options.env ?? new LocalBotEnvironment(config.paths.folders));
  try {
    const live = options.models
      ? undefined
      : createBotModels(credentials, {
          claude: {
            directory: config.paths.claude,
            contextWindow: (id) => settings.current.contextWindows[`${CLAUDE_SUBSCRIPTION_PROVIDER}/${id}`],
          },
          catalog: {
            store: new FileModelsStore(join(config.paths.dataDir, "provider-models")),
            ...(options.catalog ?? {}),
          },
          onLocalServersChanged: (ids) => log(`local model servers: ${ids.join(", ")} changed`),
        });
    const models = options.models ?? (live as NonNullable<typeof live>);
    // This machine's local model servers, from the server: on every connection, when it says they
    // changed, and when someone opens a model list. Their keys are asked for again each time.
    const localServers = live ? botLocalServers(live) : undefined;
    loadLocalServers = async () => {
      if (!live || !localServers || !host.connected) return;
      await localServers
        .load(() => host.call("localServers", {}))
        .catch((error: unknown) => log(`local model servers: could not read them: ${String(error)}`));
      for (const provider of live.getProviders()) if (isLocalServer(provider.id)) credentials.invalidate(provider.id);
    };
    stopLocalServers.push(
      host.onConnected(() => void loadLocalServers()),
      host.onLocalServersChanged(() => void loadLocalServers()),
    );
    /** Load Pi's live catalog; a provider that can't be refreshed keeps the list it had. */
    const reported = new WeakSet<string[]>();
    refreshModels = async (how = {}) => {
      if (!live) return;
      const problems = await refreshBotModels(live, how);
      // Readers that shared one read share its result: say it once.
      if (reported.has(problems)) return;
      reported.add(problems);
      for (const problem of problems) log(`model catalog: ${problem}`);
    };
    // The stored catalog, straight from disk: a profile may name a model only it lists. Nothing
    // is fetched at start or on a timer, as elsewhere in Woven Matter: a newer catalog is read
    // when someone opens a model list.
    await refreshModels({ network: false });
    const profileSet = normalizeProfiles(settings.current);
    if (!options.models) {
      const refs: Record<string, ModelRef> = {};
      for (const profile of profileSet.profiles) {
        if (profile.main) refs[`profiles.${profile.id}.main`] = parseModelRef(profile.main);
      }
      if (live) {
        const warn = () => {
          for (const problem of checkModelRoles(live, refs)) log(`warning: ${problem}`);
        };
        // A profile names a model of a provider bots have, which neither pi-ai nor the stored
        // catalog lists (a cleared cache, a model added since): the one case a start reads a
        // catalog, that provider's only, and without holding the start up.
        const unknown = new Set(
          Object.values(refs)
            .filter((ref) => live.getProvider(ref.provider) && !live.getModel(ref.provider, ref.modelId))
            .map((ref) => ref.provider),
        );
        if (unknown.size) void refreshModels({ providers: [...unknown] }).then(warn);
        else warn();
      }
    }
    const profiles = new ProfileStore(profileSet, {
      persist: (set) => settings.update((current) => ({ ...current, ...profilesToRaw(set) })).then(() => {}),
      checkModel: (ref) => settingsService?.checkModel(ref),
    });
    const availability = new ModelAvailability({
      store: registry,
      onError: (error) => log(`usage limits: could not save: ${String(error)}`),
    });
    limits = availability;
    for (const entry of await availability.load()) {
      log(
        `usage limit (from before the restart): ${entry.model} (${entry.account}): ${entry.kind}, retry ${new Date(entry.retryAt).toISOString()}`,
      );
    }
    // The server's title runtime may take up to 90 seconds.
    const titles = new TitleGenerator(
      async (text) => (await host.call("titles.generate", { text }, { timeoutMs: 120_000 })).title,
    );
    const images = await createNodePiImages();
    if (env && config.earlierEngine) {
      const channels = [...(await registry.list()), ...(await registry.listDeleted())];
      const emptied = await carryEngineFiles({
        socket: config.earlierEngine,
        channels: channels.map((bot) => bot.id),
        folder: async (botId) => {
          const bot = channels.find((entry) => entry.id === botId);
          if (bot?.folder) return bot.folder;
          const folder = await env.make(bot?.name ?? botId);
          await registry.setFolder(botId, folder);
          return folder;
        },
        log,
      }).catch((error: unknown) => {
        log(`earlier engine: ${String(error)}`);
        return false;
      });
      // The server removes a Mac's earlier VM once this is here.
      if (emptied) await writeFile(join(config.dataDir, EARLIER_ENGINE_EMPTIED), "");
    }
    const opened = await BotManager.open({
      db,
      suspended: config.suspended,
      onBotsChanged: () => {
        server?.botsChanged();
        void mirror?.sweep();
      },
      onThreadsChanged: (botId) => {
        server?.threadsChanged(botId);
        mirror?.schedule(botId);
        runs.threadsChanged(botId);
      },
      availability,
      onModelStatus: () => server?.botsChanged(),
      profiles,
      log,
      harnessOptions: (bot, self) => {
        manager ??= self;
        return createBotHarnessOptions({
          bot,
          wovenTools: (install) =>
            wovenTools(bot.id, host, install, {
              chat: async (conversationId) => (await self.get(bot.id)).chat(conversationId),
              sendingMachine: async (conversationId) =>
                (await self.get(bot.id)).sendingMachine(conversationId),
            }),
          gatewayTools: (install) => gatewayTools(host, install),
          models,
          profile: () => profiles.resolve(self.assignedProfile(bot.id)),
          onSubagent: (event) =>
            log(
              `channel ${bot.id}: subagent ${event.phase} on ${event.model}${event.self ? " (self)" : ""}${event.reasoning ? ` (${event.reasoning})` : ""}${event.detail ? `: ${event.detail}` : ""}`,
            ),
          modelLimit: (ref) => availability.limit(ref),
          platform,
          web: { credentials, provider: searchProvider },
          compaction: settings.current.compaction,
          contextWindows: settings.current.contextWindows,
          ...(env ? { env } : {}),
          images,
          onReport: (error) => log(`channel ${bot.id}: ${String(error)}`),
          onLimit: (conversationId, model, limit) =>
            self.reportLimit(bot.id, conversationId, model, limit),
          fallbackNote: (conversationId) => self.fallbackNote(bot.id, conversationId),
          memory: async () => memorySection((await self.registry.memory(bot.id)).facts),
          recordUsage: (conversationId, purpose, usage) =>
            void self.registry
              .recordUsage(bot.id, conversationId, purpose, usage)
              .catch((error: unknown) => log(`channel ${bot.id}: usage not saved: ${String(error)}`)),
        });
      },
      onBotOpened: (bot) => {
        mirror?.attach(bot);
        void runs.attach(bot);
      },
      onBotClosed: (bot, reason) => {
        runs.forget(bot.id);
        if (reason !== "closed") log(`channel ${bot.id} harness ${reason}`);
      },
      onBotDeleted: async (bot) => {
        runs.forget(bot.id);
        mirror?.schedule(bot.id);
      },
      onBotPurged: async (botId, folder) => {
        runs.forget(botId);
        forgetBotMessages(platform, botId);
        await mirror?.purged(botId);
        if (!env || !folder) return undefined;
        return { removed: await env.remove(folder) };
      },
      onBotRemoved: async (botId, folder) => {
        runs.forget(botId);
        forgetBotMessages(platform, botId);
        mirror?.forget(botId);
        if (env && folder) await env.remove(folder);
      },
      ...(env ? { makeFolder: (name: string) => env.make(name) } : {}),
      titles,
      onReport: (error) => log(`thread title: ${String(error)}`),
      onRecovered: (bot, report) => {
        const parts = [
          report.resumedConversations.length &&
            `resumed live work in conversations ${report.resumedConversations.join(", ")}`,
          report.adoptedThreads.length &&
            `registered unrecorded forks ${report.adoptedThreads.join(", ")} as threads`,
          report.missingThreads.length &&
            `threads ${report.missingThreads.join(", ")} have no stored conversation`,
        ].filter(Boolean);
        if (parts.length) log(`channel ${bot.id} recovery: ${parts.join("; ")}`);
      },
    });
    manager = opened;
    mirror = new LibraryMirror({ manager: opened, host, log, ...options.mirror });
    for (const record of await opened.list()) {
      if (!opened.isSuspended(record.id)) mirror.attach(await opened.get(record.id));
    }
    // Another machine changed the shared settings.
    settings.onReplace(async (next, previous) => {
      const profilesBefore = JSON.stringify(profilesToRaw(normalizeProfiles(previous)));
      if (JSON.stringify(profilesToRaw(normalizeProfiles(next))) !== profilesBefore) {
        profiles.replace(normalizeProfiles(next));
      }
      if (next.userName !== previous.userName) server?.broadcast({ type: "user.changed" });
      server?.botsChanged();
    });
    const moves: ChannelMoves = {
      export: async (botId, dir) => {
        await exportChannel(config.paths.database, botId, join(dir, "channel.sqlite"));
        const folder = await registry.folder(botId);
        if (env && folder) await env.exportFiles(folder, join(dir, "files.tar"));
      },
      import: async (dir) => {
        const botId = await importChannel(config.paths.database, join(dir, "channel.sqlite"));
        // The channel gets a folder of its own here, with the files it had there.
        if (env) {
          const record = (await opened.listDeleted()).find((entry) => entry.id === botId) ?? (await registry.get(botId));
          if (record) {
            const folder = await env.make(record.name);
            await registry.setFolder(botId, folder);
            const files = join(dir, "files.tar");
            if (existsSync(files)) await env.importFiles(folder, files);
          }
        }
        await opened.adopt(botId);
        return botId;
      },
      remove: (botId) => opened.remove(botId, () => removeChannel(config.paths.database, botId)),
    };
    const extraction = settings.current.extraction;
    memory = extraction.enabled
      ? new MemoryExtractor({
          manager: opened,
          models,
          schedule: extraction.schedule,
          timeZone: extraction.timezone,
          idleMs: extraction.idle_minutes * 60_000,
          onChanged: (botId) => server?.memoryChanged(botId),
          log,
        })
      : undefined;
    settingsService = new SettingsService({
      credentials,
      models,
      store: settings,
      searchProvider,
      modelLimit: (ref) => availability.limit(ref),
      // Whoever opens a model list sees Pi's current one (fetched when the stored one is over
      // four hours old) and this machine's local model servers; a slow catalog never holds the
      // list up long.
      refreshModels: async () => {
        await Promise.all([refreshModels(), loadLocalServers()]);
      },
    });
    server = await startServer({
      manager: opened,
      settings: settingsService,
      socket: config.socket,
      host,
      runs,
      user: {
        name: async () => (await platform.userName?.()) ?? "",
        setName: (name) => platform.setUserName?.(name) ?? Promise.resolve(""),
      },
      shared: settings,
      moves,
      log,
    });
    memory?.start();
    // What an earlier release kept on this machine alone moves to the library once: its settings,
    // and its sidebar groups and order.
    let carrying: Promise<void> | undefined;
    const carry = () => {
      carrying ??= (async () => {
        if (carrySettings) {
          await host.call("settings.write", { settings: settings.current });
          carrySettings = false;
        }
        const layout = await registry.carriedLayout();
        if (layout) {
          await host.call("layout.carry", layout);
          await registry.clearCarriedLayout();
        }
      })()
        .catch((error: unknown) => log(`carry-over: ${String(error)}`))
        .finally(() => {
          carrying = undefined;
        });
    };
    const stopCarry = host.onConnected(carry);
    carry();
    return {
      db,
      models,
      manager: opened,
      host,
      availability,
      server,
      ...(env ? { env } : {}),
      mirror,
      settings,
      async idleForUpdate() {
        const stillIdle = server!.idleCheckpoint();
        const active = await opened.activeWork();
        return !active && stillIdle() && !host.pending && !memory?.busy && !opened.titles?.busy;
      },
      async close() {
        stopCarry();
        for (const stop of stopLocalServers) stop();
        await server?.close();
        runs.close();
        await mirror?.close();
        await memory?.close();
        await opened.close();
        // Every model call's usage is saved before the store closes.
        await opened.registry.usageSaved();
        await registry.usageSaved();
        availability.close();
        await availability.flushed();
        await db.close();
      },
    };
  } catch (error) {
    for (const stop of stopLocalServers) stop();
    await server?.close().catch(() => {});
    await mirror?.close().catch(() => {});
    runs.close();
    await memory?.close().catch(() => {});
    await manager?.close().catch(() => {});
    await db.close().catch(() => {});
    throw error;
  }
}
