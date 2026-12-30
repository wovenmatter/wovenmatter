import {
  type Api,
  type AssistantMessageEventStream,
  createProvider,
  envApiKeyAuth,
  lazyStream,
  type Model,
  type MutableModels,
  type ProviderStreams,
} from "@earendil-works/pi-ai";
import { openAIResponsesApi } from "@earendil-works/pi-ai/api/openai-responses.lazy";
import { estimateContextTokens } from "@earendil-works/pi-ai/utils/estimate";
// Shared with Pi Durable, which runs the same servers the same way. It ships beside the
// runtime (`<Resources>/default-agent`), as it sits beside it here.
import {
  isLocalServer,
  type LocalServer,
  localServer,
  localStreams,
} from "../../default-agent/src/local-servers.mjs";

export { isLocalServer };

/** The longest a request on a local model waits for the server to say which servers this machine has. */
const FIRST_READ_MS = 30_000;

const streams = localStreams({
  responses: openAIResponsesApi(),
  estimateContextTokens,
}) as unknown as ProviderStreams;

/** A model the profile names on a local model server this machine doesn't have, or no longer lists. */
const MISSING = Symbol("missing local model");
type Missing = Model<Api> & { readonly [MISSING]: true };

export const isMissingLocalModel = (model: Model<Api> | undefined): boolean =>
  model !== undefined && MISSING in model;

/** Why a request on `provider/modelId` cannot run here. */
export function missingLocalModelMessage(models: MutableModels, provider: string, modelId: string): string {
  const server = models.getProvider(provider);
  if (server) {
    return `The local model server ${server.name} no longer lists ${modelId}. Check the server in Settings → Subscriptions & API Keys → Local model servers, or choose another model in Settings → Channels → Profiles.`;
  }
  return `${provider}/${modelId} is on a local model server that is not connected on this machine. Check its Tailscale address in Settings → Subscriptions & API Keys → Local model servers, or choose another model in Settings → Channels → Profiles.`;
}

/** One local server as a pi-ai provider: the OpenAI Responses API, with its key from the credentials. */
function serverProvider(server: LocalServer) {
  return createProvider({
    id: server.id,
    name: server.name,
    baseUrl: server.baseUrl,
    auth: { apiKey: envApiKeyAuth(`${server.name} API key`, []) },
    // A model without its limits stays listed: a request on it says which to set (`localLimitError`).
    models: server.models.map(
      (model) =>
        ({
          ...model,
          provider: server.id,
          api: "openai-responses",
          baseUrl: server.baseUrl,
        }) as unknown as Model<Api>,
    ),
    api: streams,
  });
}

/**
 * This machine's local model servers (Settings → Subscriptions & API Keys → Local model servers),
 * as the server describes them (host `localServers`), registered in `models` as `local-server-<uuid>`
 * providers the way Pi Durable registers them. Read on every connection to the server and when it
 * says they changed; a read that fails keeps the servers there were.
 */
export class LocalServers {
  readonly #models: MutableModels;
  readonly #changed: ((ids: readonly string[]) => void) | undefined;
  #applied = "[]";
  #reads = 0;
  #newest = 0;
  #first: Promise<void>;
  #settleFirst!: () => void;

  /** `changed` hears of the servers that were added, changed or removed. */
  constructor(models: MutableModels, changed?: (ids: readonly string[]) => void) {
    this.#models = models;
    this.#changed = changed;
    this.#first = new Promise((resolve) => {
      this.#settleFirst = resolve;
    });
  }

  /** Read once (whether or not it worked), or `ms` later. */
  ready(ms = FIRST_READ_MS): Promise<void> {
    let timer: NodeJS.Timeout | undefined;
    return Promise.race([
      this.#first,
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, ms);
        timer.unref?.();
      }),
    ]).finally(() => clearTimeout(timer));
  }

  /** Read the servers with `read`; a failure keeps those there were and is thrown. An answer older than theirs is dropped. */
  async load(read: () => Promise<{ servers: readonly unknown[] }>): Promise<void> {
    const asked = ++this.#reads;
    try {
      const { servers } = await read();
      if (asked < this.#newest) return;
      this.#newest = asked;
      this.apply(servers);
    } finally {
      if (asked === this.#reads) this.#settleFirst();
    }
  }

  /** Register `servers`, and unregister every local server not among them. */
  apply(servers: readonly unknown[]): void {
    const wanted = (Array.isArray(servers) ? servers : [])
      .map((server) => localServer(server))
      .filter((server): server is LocalServer => server !== undefined);
    const text = JSON.stringify(wanted);
    if (text === this.#applied) return;
    const before = new Map(
      (JSON.parse(this.#applied) as LocalServer[]).map((server) => [server.id, JSON.stringify(server)]),
    );
    this.#applied = text;
    const changed: string[] = [];
    for (const { id } of this.#models.getProviders()) {
      if (isLocalServer(id) && !wanted.some((server) => server.id === id)) {
        this.#models.deleteProvider(id);
        changed.push(id);
      }
    }
    for (const server of wanted) {
      if (before.get(server.id) === JSON.stringify(server) && this.#models.getProvider(server.id)) continue;
      this.#models.setProvider(serverProvider(server));
      changed.push(server.id);
    }
    if (changed.length) this.#changed?.(changed);
  }

  /**
   * `models` where a model of a local server it lacks (another machine's, or one this machine has
   * not read yet) is a placeholder: a request on it waits for the first read, then runs on the
   * model if it is here by then, and otherwise fails saying why. Never another model.
   */
  wrap(models: MutableModels): MutableModels {
    const missing = (provider: string, id: string): Missing => ({
      [MISSING]: true,
      id,
      name: id,
      provider,
      api: "openai-responses",
      baseUrl: "",
      reasoning: false,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 0,
      maxTokens: 0,
    });
    const placeholder = (model: Model<Api>) =>
      isLocalServer(model.provider) && !models.getModel(model.provider, model.id);
    return new Proxy(models, {
      get: (target, key) => {
        const value = Reflect.get(target, key);
        if (key === "getModel") {
          return (provider: string, id: string) =>
            target.getModel(provider, id) ?? (isLocalServer(provider) ? missing(provider, id) : undefined);
        }
        if (key !== "streamSimple" && key !== "stream") {
          return typeof value === "function" ? value.bind(target) : value;
        }
        const run = value as (model: Model<Api>, context: unknown, options?: { signal?: AbortSignal }) => AssistantMessageEventStream;
        return (model: Model<Api>, context: unknown, options?: { signal?: AbortSignal }) => {
          if (!placeholder(model)) return run.call(target, model, context, options);
          return lazyStream(
            model,
            async () => {
              await this.ready();
              const found = target.getModel(model.provider, model.id);
              if (found) return run.call(target, found, context, options);
              throw new Error(missingLocalModelMessage(target, model.provider, model.id));
            },
            undefined,
            options?.signal,
          );
        };
      },
    });
  }
}
