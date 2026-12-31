import type {
  AuthOperationOptions,
  Credential,
  CredentialInfo,
  CredentialStore,
} from "@earendil-works/pi-ai";
import type { HostCredential } from "../protocol.ts";
import type { HostCall } from "./link.ts";

/** Woven's provider connection ids, the same ids Pi Durable uses. */
export const MODEL_PROVIDERS = [
  "openai-codex",
  "openai",
  "openrouter",
  "opencode-go",
  "xai",
  "xai-api",
  "claude-subscription",
  "anthropic",
] as const;

/**
 * Claude Code's own sign-in, as pi-ai sees it: an api-key credential with this marker, which the
 * Claude provider runs with Claude's default configuration (claude/provider.ts).
 */
export const NATIVE_KEY = "woven-native";

/** A missing or failed answer is asked again after this long. */
const REFETCH_AFTER_MS = 2_000;
/** A credential the server gave is asked for again after this long (it may have been removed). */
const KEEP_MS = 60_000;
/**
 * An OAuth credential this close to its end is asked for again: the server has its harness renew
 * it. Longer than pi-ai's own five minutes, so pi-ai never needs to renew it here.
 */
export const EXPIRY_MARGIN_MS = 10 * 60_000;

/** The server's form to pi-ai's. */
export function fromWire(value: HostCredential | null | undefined): Credential | undefined {
  if (value?.type === "apiKey" && typeof value.key === "string" && value.key) {
    return { type: "api_key", key: value.key };
  }
  if (value?.type === "oauth" && typeof value.access === "string") {
    const { type: _type, ...rest } = value;
    return { ...rest, type: "oauth" } as Credential;
  }
  if (value?.type === "native") return { type: "api_key", key: NATIVE_KEY };
  return undefined;
}

const expiresSoon = (credential: Credential | undefined) =>
  credential?.type === "oauth" && Number(credential.expires) <= Date.now() + EXPIRY_MARGIN_MS;

/**
 * What tells one sign-in from another: an API key itself, a subscription's account. A renewed
 * token is the same sign-in. Unknown for a subscription that names no account.
 */
function identity(credential: Credential | undefined): string | undefined {
  if (credential?.type === "api_key") return `key:${credential.key ?? ""}`;
  const account = credential?.type === "oauth" ? (credential.accountId ?? credential.email) : undefined;
  return typeof account === "string" && account ? `account:${account}` : undefined;
}

type Known = { readonly credential: Credential | undefined; readonly at: number };

/**
 * pi-ai's credential store, backed by the server (as Pi Durable's is): credentials are held in
 * memory only, asked for at first need, again a minute later, and again soon when one is missing
 * or near its end. Nothing here renews one: the ChatGPT and Grok subscriptions are access tokens
 * borrowed from Codex and Grok Build, which renew them, and the server gives the current one.
 */
export class ServerCredentials implements CredentialStore {
  readonly #call: HostCall;
  readonly #values = new Map<string, Known>();
  readonly #fetching = new Map<string, Promise<Credential | undefined>>();

  readonly #changed: ((providerId: string) => void) | undefined;
  /** Whose credential the server last gave each provider, kept through `invalidate`. */
  readonly #last = new Map<string, string>();

  /** `changed` hears of a provider whose credential the server now gives differently. */
  constructor(call: HostCall, changed?: (providerId: string) => void) {
    this.#call = call;
    this.#changed = changed;
  }

  /** Forget what the server said (a connection changed in Woven settings). */
  invalidate(provider?: string): void {
    if (provider) this.#values.delete(provider);
    else this.#values.clear();
  }

  async read(providerId: string, _options?: AuthOperationOptions): Promise<Credential | undefined> {
    const known = this.#standing(providerId);
    return structuredClone(known ? known.credential : await this.#fetch(providerId));
  }

  /** The credential `read` gives without asking the server; undefined: there is none, or it would ask. */
  held(providerId: string): Credential | undefined {
    return structuredClone(this.#standing(providerId)?.credential);
  }

  /** What the server said, unless it is to be asked again. */
  #standing(providerId: string): Known | undefined {
    const known = this.#values.get(providerId);
    const keep = known?.credential && !expiresSoon(known.credential) ? KEEP_MS : REFETCH_AFTER_MS;
    return known && Date.now() - known.at <= keep ? known : undefined;
  }

  #fetch(providerId: string): Promise<Credential | undefined> {
    const running = this.#fetching.get(providerId);
    if (running) return running;
    const work = this.#call("credentials", { provider: providerId })
      .then(
        (reply) => fromWire(reply.credential),
        // No server, or it failed: not connected, for a moment.
        () => undefined,
      )
      .then((credential) => {
        this.#values.set(providerId, { credential, at: Date.now() });
        const now = identity(credential);
        if (now !== undefined) {
          const before = this.#last.get(providerId);
          this.#last.set(providerId, now);
          if (before !== undefined && before !== now) this.#changed?.(providerId);
        }
        return credential;
      })
      .finally(() => this.#fetching.delete(providerId));
    this.#fetching.set(providerId, work);
    return work;
  }

  async list(_options?: AuthOperationOptions): Promise<readonly CredentialInfo[]> {
    const found = await Promise.all(
      MODEL_PROVIDERS.map(async (providerId): Promise<CredentialInfo | undefined> => {
        const credential = await this.read(providerId);
        return credential ? { providerId, type: credential.type } : undefined;
      }),
    );
    return found.filter((entry): entry is CredentialInfo => entry !== undefined);
  }

  /**
   * pi-ai's renewal path. Its renewal (`fn`) never runs here: the server is asked for its current
   * credential instead, which its harness keeps renewed.
   */
  async modify(
    providerId: string,
    _fn: (current: Credential | undefined) => Promise<Credential | undefined>,
    _options?: AuthOperationOptions,
  ): Promise<Credential | undefined> {
    const running = this.#fetching.get(providerId);
    if (running) await running;
    const credential = await this.#fetch(providerId);
    if (credential?.type === "oauth" && Number(credential.expires) <= Date.now()) {
      const name = providerId === "xai" ? "Grok" : providerId === "openai-codex" ? "ChatGPT" : providerId;
      throw new Error(`The ${name} sign-in has ended. Sign in again in Settings → Subscriptions & API Keys.`);
    }
    return structuredClone(credential);
  }

  async delete(providerId: string): Promise<void> {
    this.#values.delete(providerId);
  }
}
