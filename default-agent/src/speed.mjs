import { execFile } from 'node:child_process';
import { readFile, rename, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { claudeProvider } from './claude.mjs';

// The speeds a chat's model can run at, for the subscription that serves it: Claude's Fast mode
// and ChatGPT's Fast and Ultrafast tiers. A speed is offered only where the account can use it,
// and the standard speed is always first.
export const standard = 'standard';
export const speedNames = { [standard]: 'Standard', fast: 'Fast', ultrafast: 'Ultrafast' };
const order = Object.keys(speedNames);

const codexProvider = 'openai-codex';
// The service tier a ChatGPT request names for each speed.
const codexTiers = { fast: 'priority', ultrafast: 'ultrafast' };
// The catalog names a tier by its request value.
const codexSpeed = id => ({ priority: 'fast', ultrafast: 'ultrafast' })[id];
const codexModelsURL = 'https://chatgpt.com/backend-api/codex/models';
const refreshAfter = 60 * 60 * 1000;
// A catalog that could not be read is asked for again sooner.
const retryAfter = 5 * 60 * 1000;
const byteLimit = 4 * 1024 * 1024;
const execute = promisify(execFile);

// The ChatGPT account a token belongs to, from its claims.
export function chatgptAccount(token) {
  try {
    const claims = JSON.parse(Buffer.from(String(token).split('.')[1], 'base64url').toString('utf8'));
    const account = claims?.['https://api.openai.com/auth']?.chatgpt_account_id;
    return typeof account === 'string' && account ? account : undefined;
  } catch { return undefined; }
}

// The speeds the account's Codex catalog lists for each model, by model id: its `service_tiers`.
export function parseCodexSpeeds(value) {
  if (!value || !Array.isArray(value.models)) throw new Error('The Codex model catalog is unreadable.');
  const models = {};
  for (const entry of value.models.slice(0, 4096)) {
    if (typeof entry?.slug !== 'string' || !entry.slug) continue;
    const listed = Array.isArray(entry.service_tiers) ? entry.service_tiers.map(tier => tier?.id) : [];
    const speeds = [...new Set(listed.map(codexSpeed).filter(Boolean))].sort((a, b) => order.indexOf(a) - order.indexOf(b));
    if (speeds.length) models[entry.slug] = speeds;
  }
  return models;
}

// The installed Codex CLI's release, which the catalog asks for to know which models a client can run.
async function installedCodexRelease() {
  const { stdout } = await execute('codex', ['--version'], { timeout: 10000, maxBuffer: 65536 });
  const release = stdout.match(/\d+\.\d+\.\d+/)?.[0];
  if (!release) throw new Error('Codex did not say its release.');
  return release;
}

export class Speeds {
  // `fetch` and `codexRelease` are replaced in tests, which reach no provider.
  constructor({ dataDirectory, runtime, claude, fetch = globalThis.fetch, codexRelease = installedCodexRelease }) {
    this.file = join(dataDirectory, 'codex-speeds.json');
    this.runtime = runtime; this.claude = claude; this.fetch = fetch; this.codexRelease = codexRelease;
    this.codex = undefined; this.loading = undefined;
  }

  // The speeds `model` offers this account, standard first; only the standard speed when it has no other.
  offered(model) {
    let faster = [];
    if (model?.provider === claudeProvider && this.claude?.supportsFastMode(model.id)) faster = ['fast'];
    if (model?.provider === codexProvider && this.codex) faster = this.codex.models[model.id] ?? [];
    return [standard, ...faster];
  }

  // The signed-in ChatGPT account and its token; undefined with no ChatGPT sign-in. Throws when there
  // is one that cannot be read now, such as a token that could not be renewed offline.
  async chatgpt() {
    const resolved = await this.runtime.getAuth(codexProvider);
    const token = resolved?.auth?.apiKey;
    const account = token ? chatgptAccount(token) : undefined;
    return account ? { token, account } : undefined;
  }

  // The tiers saved for `account`, or with no account given, for the last one signed in, unless
  // this process holds them already. A copy that cannot be read is none.
  async loadSaved(account) {
    if (this.codex && (account === undefined || this.codex.account === account)) return;
    let saved;
    try { saved = JSON.parse(await readFile(this.file, 'utf8')); } catch {}
    const readable = typeof saved?.account === 'string' && typeof saved.checkedAt === 'number' && saved.models && typeof saved.models === 'object';
    // Another account's tiers never stand for this one's.
    this.codex = readable && (account === undefined || saved.account === account) ? saved : undefined;
  }

  // Saves what is known through a whole new file, so a process that ends mid-write leaves the last copy.
  async save() {
    const draft = `${this.file}.${process.pid}`;
    await writeFile(draft, JSON.stringify(this.codex), { mode: 0o600 });
    await rename(draft, this.file);
  }

  // What a chat on `model` needs before it says its options, so the speed Woven gives it as it
  // opens is there to take: the account's saved tiers, however old, or for a ChatGPT model with
  // none saved, its catalog.
  async ready(model) {
    let signedIn;
    try { signedIn = await this.chatgpt(); } catch {
      // A sign-in that cannot be read now keeps the tiers last saved, so a chat keeps its speed.
      await this.loadSaved();
      return;
    }
    if (!signedIn) { this.codex = undefined; return; }
    await this.loadSaved(signedIn.account);
    if (!this.codex && model?.provider === codexProvider) await this.refresh();
  }

  // Reads the account's ChatGPT tiers: from the saved copy while it is the same account's and
  // under an hour old, else from its Codex catalog. Resolves true when what is offered changed.
  async refresh() {
    this.loading ??= (async () => {
      const before = JSON.stringify(this.codex?.models ?? null);
      let account;
      try {
        const signedIn = await this.chatgpt();
        if (!signedIn) { this.codex = undefined; return before !== 'null'; }
        ({ account } = signedIn);
        const { token } = signedIn;
        await this.loadSaved(account);
        if (this.codex && Date.now() - this.codex.checkedAt < (this.codex.unavailable ? retryAfter : refreshAfter)) {
          return before !== JSON.stringify(this.codex.models);
        }
        const release = await this.codexRelease();
        const response = await this.fetch(`${codexModelsURL}?client_version=${encodeURIComponent(release)}`, {
          headers: { Authorization: `Bearer ${token}`, 'chatgpt-account-id': account, originator: 'pi', accept: 'application/json' },
          redirect: 'error', signal: AbortSignal.timeout(15000),
        });
        const text = response.ok ? await response.text() : '';
        if (!response.ok || text.length > byteLimit) throw new Error('The Codex model catalog is unavailable.');
        this.codex = { account, checkedAt: Date.now(), models: parseCodexSpeeds(JSON.parse(text)) };
        await this.save().catch(() => {});
      } catch {
        // What was known stays. With nothing known, ChatGPT models run at their standard speed, and
        // the failed check is saved so that no chat waits on it again until it is retried.
        if (account && !this.codex) {
          this.codex = { account, checkedAt: Date.now(), models: {}, unavailable: true };
          await this.save().catch(() => {});
        }
      }
      return before !== JSON.stringify(this.codex?.models ?? null);
    })().finally(() => { this.loading = undefined; });
    return this.loading;
  }

  // Request options that run `model` at `speed`, when it offers it; else the options as they were.
  apply(model, speed, options) {
    if (speed === standard || !this.offered(model).includes(speed)) return options;
    if (model.provider === claudeProvider) return { ...options, fastMode: true };
    // Pi's request options leave the service tier out, so it is set on the request itself.
    const tier = codexTiers[speed];
    const payload = options?.onPayload;
    return { ...options, async onPayload(body, requested) {
      const changed = await payload?.(body, requested);
      return { ...(changed === undefined ? body : changed), service_tier: tier };
    } };
  }
}
