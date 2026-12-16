// The server owns every credential. This process holds them in memory only and asks the
// server for them with `woven/credentials`. It never renews one: the ChatGPT and Grok
// subscriptions are access tokens borrowed from Codex and Grok Build, which renew them, and
// the server hands out the current one.

// Wire form ({type: "apiKey" | "oauth" | "native"}) to pi-ai's form.
export function fromWire(credential) {
  if (credential?.type === 'apiKey' && typeof credential.key === 'string') return { type: 'api_key', key: credential.key };
  if (credential?.type === 'oauth' && typeof credential.access === 'string') return { ...credential };
  if (credential?.type === 'native') return { type: 'native' };
  return undefined;
}

const refetchAfterMs = 2000;
// The subscriptions the server borrows from a harness. A reply for one provider leaves out the
// others' tokens when it has none in hand yet, so their absence there says nothing.
const borrowed = new Set(['openai-codex', 'xai']);
// How long a borrowed token is used before the server is asked again, so a sign-out or another
// account in Settings reaches a running agent. The server answers from what it holds, at once.
export const borrowedMaxAgeMs = 60 * 1000;
// Longer than pi-ai's own five minutes, so a token near its end is asked of the server, which
// has its harness renew it, before pi-ai would try to renew it here.
export const expiryMarginMs = 10 * 60 * 1000;
const expiresSoon = credential => credential?.type === 'oauth' && Number(credential.expires) <= Date.now() + expiryMarginMs;
const usable = credential => credential?.type !== 'oauth' || Number(credential.expires) > Date.now();

// pi-ai's CredentialStore, backed by the server.
export class ServerCredentials {
  constructor({ fetch }) {
    this.fetchFromServer = fetch;
    this.values = new Map(); this.fetchedAt = 0; this.fetching = new Map();
    // When the server last gave each borrowed subscription.
    this.borrowedAt = new Map();
  }
  // Every credential. Naming the provider it is for lets the server wait only for that
  // provider's harness; one asked for everything waits, briefly, for both.
  async refresh(providerId) {
    const key = providerId ?? '';
    let fetching = this.fetching.get(key);
    if (!fetching) {
      fetching = (async () => {
        try {
          const reply = await this.fetchFromServer(providerId);
          const values = new Map(Object.entries(reply?.credentials ?? {}).flatMap(([id, value]) => {
            const credential = fromWire(value);
            return credential ? [[id, credential]] : [];
          }));
          // A reply for every provider replaces what was held; one for a single provider keeps
          // the other borrowed subscriptions it was not asked to wait for.
          const now = Date.now();
          const borrowedAt = new Map([...values.keys()].filter(id => borrowed.has(id)).map(id => [id, now]));
          if (providerId !== undefined) {
            for (const [id, credential] of this.values) {
              if (borrowed.has(id) && id !== providerId && !values.has(id)) {
                values.set(id, credential);
                borrowedAt.set(id, this.borrowedAt.get(id) ?? 0);
              }
            }
          }
          this.values = values;
          this.borrowedAt = borrowedAt;
          this.fetchedAt = Date.now();
        } finally { this.fetching.delete(key); }
      })();
      this.fetching.set(key, fetching);
    }
    return fetching;
  }
  // Ask the server at first need, again when a credential is missing or near its end, and again
  // when a borrowed subscription was given more than a minute ago.
  async current(providerId) {
    const value = this.values.get(providerId);
    const stale = value !== undefined && borrowed.has(providerId) && Date.now() - (this.borrowedAt.get(providerId) ?? 0) > borrowedMaxAgeMs;
    if (!this.fetchedAt || stale || ((!value || expiresSoon(value)) && Date.now() - this.fetchedAt > refetchAfterMs)) await this.refresh(providerId);
    return this.values.get(providerId);
  }
  async providers() {
    if (!this.fetchedAt) await this.refresh();
    return [...this.values.keys()];
  }
  has(providerId) { return this.values.has(providerId); }
  async read(providerId) {
    const value = await this.current(providerId);
    return value?.type === 'native' ? undefined : structuredClone(value);
  }
  async list() {
    if (!this.fetchedAt) await this.refresh();
    return [...this.values].filter(([, value]) => value.type !== 'native').map(([providerId, value]) => ({ providerId, type: value.type }));
  }
  // pi-ai's renewal path. Its renewal (`fn`) never runs here: the server is asked for its
  // current credential instead, which its harness keeps renewed.
  async modify(providerId) {
    await this.refresh(providerId);
    const value = this.values.get(providerId);
    if (value === undefined || value.type === 'native') return undefined;
    if (!usable(value)) throw new Error(`The ${providerId === 'xai' ? 'Grok' : providerId === 'openai-codex' ? 'ChatGPT' : providerId} sign-in has ended. Sign in again in Settings → Subscriptions & API Keys.`);
    return structuredClone(value);
  }
  async delete(providerId) { this.values.delete(providerId); }
}
