import type { CredentialStore, Models } from "@earendil-works/pi-ai";
import { parseModelRef, REASONING, type Speed, STANDARD_SPEED } from "../config.ts";
import { LIMIT_LABELS, type LimitEntry } from "../limits.ts";
import { isLocalServer, isMissingLocalModel } from "../local-servers.ts";
import { newestFirst } from "../model-catalog.ts";
import { modelAccess, modelFacts } from "../model-info.ts";
import type { AccountStatus, AccountsSummary, ModelCatalog, ProviderModels } from "../protocol.ts";
import { ACCOUNTS, SEARCH_PROVIDERS, type SearchProviderId } from "./catalog.ts";
import type { ChannelSpeeds } from "../speeds.ts";
import type { SettingsStore } from "./store.ts";

export type { AccountStatus, ModelOption, ProviderModels } from "../protocol.ts";

export class SettingsError extends Error {}

export type SettingsOptions = {
  /** Provider connections, asked of the server. */
  readonly credentials: CredentialStore;
  readonly models: Models;
  readonly store: SettingsStore;
  /** The search provider selected in Woven settings. */
  readonly searchProvider?: () => Promise<SearchProviderId | undefined>;
  readonly modelLimit?: (ref: string) => LimitEntry | undefined;
  /** The speeds this machine's sign-in offers; omitted: every model runs at Standard alone. */
  readonly speeds?: Pick<ChannelSpeeds, "offered" | "offeredFor">;
  /** Load Pi's live model catalog and the sign-in's speeds before a model list is read (never throws). */
  readonly refreshModels?: () => Promise<void>;
};

/** The context windows a model can run with, when there is a choice (`claude/window.ts`). */
const windowsOf = (model: object): readonly number[] =>
  (model as { contextWindows?: readonly number[] }).contextWindows ?? [];

/**
 * Backs the Channels settings the runtime still owns (model catalog, context windows) and read-only
 * connection status. Sign-ins and keys belong to Woven settings; nothing here writes a secret.
 */
export class SettingsService {
  readonly #options: SettingsOptions;

  constructor(options: SettingsOptions) {
    this.#options = options;
  }

  async accounts(): Promise<AccountsSummary> {
    const status = async (spec: (typeof ACCOUNTS)[number]): Promise<AccountStatus> => ({
      id: spec.id,
      label: spec.label,
      group: spec.group,
      method: spec.method,
      configured: (await this.#options.credentials.read(spec.provider).catch(() => undefined)) !== undefined,
    });
    return {
      accounts: await Promise.all(ACCOUNTS.map(status)),
      search: {
        provider: (await this.#options.searchProvider?.().catch(() => undefined)) ?? "exa",
        providers: await Promise.all(SEARCH_PROVIDERS.map(status)),
      },
    };
  }

  /** True once any model provider connection is available. A local model server's models need no sign-in. */
  async signedIn(): Promise<boolean> {
    if ((await this.accounts()).accounts.some((account) => account.configured)) return true;
    return (await this.#options.models.getAvailable()).some((model) => isLocalServer(model.provider));
  }

  /** Whether `ref` is a model of a provider with a working connection. */
  async modelAvailable(ref: string): Promise<boolean> {
    let parsed: ReturnType<typeof parseModelRef>;
    try {
      parsed = parseModelRef(ref);
    } catch {
      return false;
    }
    return (await this.#options.models.getAvailable()).some(
      (model) => model.provider === parsed.provider && model.id === parsed.modelId,
    );
  }

  /**
   * Throws unless `ref` (`provider/modelId`) is a known model. Local model servers are saved per
   * machine and profiles are shared by every machine's channels, so a model of a local server this
   * machine doesn't have is taken as another machine's: a channel that runs it where the server is
   * missing fails saying so (`LocalServers`). One of a server here must be one it lists.
   */
  checkModel(ref: string): void {
    let parsed: ReturnType<typeof parseModelRef>;
    try {
      parsed = parseModelRef(ref);
    } catch {
      throw new SettingsError(`invalid model "${ref}": expected provider/modelId`);
    }
    const models = this.#options.models;
    if (isLocalServer(parsed.provider) && !models.getProvider(parsed.provider)) return;
    const model = models.getModel(parsed.provider, parsed.modelId);
    if (!model || isMissingLocalModel(model)) {
      throw new SettingsError(`unknown model "${ref}"`);
    }
  }

  /** Throws unless this machine's sign-in offers `speed` for the model `ref`. */
  async checkSpeed(ref: string, speed: Speed): Promise<void> {
    if (speed === STANDARD_SPEED || (await this.#options.speeds?.offeredFor(ref))?.includes(speed)) return;
    throw new SettingsError(`${ref} does not offer the speed "${speed}" on this machine's sign-in`);
  }

  /** Models of providers with a working connection. */
  async modelCatalog(): Promise<ModelCatalog> {
    const models = this.#options.models;
    await this.#options.refreshModels?.();
    const available = await models.getAvailable();
    const byProvider = new Map<string, ProviderModels>();
    for (const model of available) {
      let entry = byProvider.get(model.provider);
      if (!entry) {
        const auth = await models.checkAuth(model.provider).catch(() => undefined);
        entry = {
          id: model.provider,
          name: models.getProvider(model.provider)?.name ?? model.provider,
          access: modelAccess(model.provider, auth?.type),
          models: [],
        };
        byProvider.set(model.provider, entry);
      }
      const ref = `${model.provider}/${model.id}`;
      const facts = modelFacts(ref, model);
      const contextWindows = windowsOf(model);
      const speeds = this.#options.speeds?.offered(model) ?? [STANDARD_SPEED];
      const limit = this.#options.modelLimit?.(ref);
      entry.models.push({
        id: model.id,
        name: model.name,
        reasoning: model.reasoning,
        // A local model whose window is neither set nor reported has none (0: not shown).
        contextWindow: model.contextWindow ?? 0,
        ...(contextWindows.length ? { contextWindows: [...contextWindows] } : {}),
        ...(facts.maxTokens ? { maxTokens: facts.maxTokens } : {}),
        ...(facts.input ? { input: [...facts.input] } : {}),
        ...(facts.unsupportedReasoning ? { unsupportedReasoning: [...facts.unsupportedReasoning] } : {}),
        ...(speeds.length > 1 ? { speeds: [...speeds] } : {}),
        pricing: facts.pricing,
        ...(limit
          ? {
              limit: {
                kind: limit.kind,
                label: LIMIT_LABELS[limit.kind],
                account: limit.account,
                ...(limit.resetsAt ? { resetsAt: limit.resetsAt } : {}),
              },
            }
          : {}),
      });
    }
    // Every list of models a person or a channel reads comes from here, newest first.
    const providers = [...byProvider.values()].map((provider) => ({
      ...provider,
      models: newestFirst(provider.models),
    }));
    return { providers, reasoningLevels: [...REASONING] };
  }

  async setContextWindow(ref: string, contextWindow: number): Promise<void> {
    const { provider, modelId } = parseModelRef(ref);
    const model = this.#options.models.getModel(provider, modelId);
    if (!model || !windowsOf(model).includes(contextWindow)) {
      throw new SettingsError(`${ref} has no context window of ${contextWindow} tokens`);
    }
    await this.#options.store.update((current) => ({
      ...current,
      contextWindows: { ...current.contextWindows, [ref]: contextWindow },
    }));
  }

}
