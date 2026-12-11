import { execFile } from 'node:child_process';
import { readFile, writeFile } from 'node:fs/promises';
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
// The catalog names a tier by its request value; `fast` is an older name of `priority`.
const codexSpeed = id => ({ priority: 'fast', fast: 'fast', ultrafast: 'ultrafast' })[id];
const codexModelsURL = 'https://chatgpt.com/backend-api/codex/models';
const refreshAfter = 60 * 60 * 1000;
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

// The speeds the account's Codex catalog lists for each model, by model id: its `service_tiers`,
// or the older `additional_speed_tiers`.
export function parseCodexSpeeds(value) {
  if (!value || !Array.isArray(value.models)) throw new Error('The Codex model catalog is unreadable.');
  const models = {};
  for (const entry of value.models.slice(0, 4096)) {
    if (typeof entry?.slug !== 'string' || !entry.slug) continue;
    const listed = Array.isArray(entry.service_tiers) && entry.service_tiers.length ? entry.service_tiers.map(tier => tier?.id)
      : Array.isArray(entry.additional_speed_tiers) ? entry.additional_speed_tiers : [];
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

  // The signed-in ChatGPT account and its token, if any.
  async chatgpt() {
    const resolved = await this.runtime.getAuth(codexProvider).catch(() => undefined);
    const token = resolved?.auth?.apiKey;
    const account = token ? chatgptAccount(token) : undefined;
    return account ? { token, account } : undefined;
  }

  // The tiers saved for `account`, unless this process holds them already.
  async loadSaved(account) {
    if (this.codex?.account === account) return;
    const saved = JSON.parse(await readFile(this.file, 'utf8').catch(() => 'null'));
    // Another account's tiers never stand for this one's.
    this.codex = saved?.account === account && saved.models && typeof saved.models === 'object' ? saved : undefined;
  }

  // What a chat needs before it says its options, so the speed Woven gives it as it opens is
  // there to take: the account's saved tiers, however old, or with none saved, its catalog.
  async ready() {
    try {
      const signedIn = await this.chatgpt();
      if (!signedIn) { this.codex = undefined; return; }
      await this.loadSaved(signedIn.account);
    } catch {}
    if (!this.codex) await this.refresh();
  }

  // Reads the account's ChatGPT tiers: from the saved copy while it is the same account's and
  // under an hour old, else from its Codex catalog. Resolves true when what is offered changed.
  async refresh() {
    this.loading ??= (async () => {
      const before = JSON.stringify(this.codex?.models ?? null);
      try {
        const signedIn = await this.chatgpt();
        if (!signedIn) { this.codex = undefined; return before !== 'null'; }
        const { token, account } = signedIn;
        await this.loadSaved(account);
        if (this.codex && Date.now() - this.codex.checkedAt < refreshAfter) return before !== JSON.stringify(this.codex.models);
        const release = await this.codexRelease();
        const response = await this.fetch(`${codexModelsURL}?client_version=${encodeURIComponent(release)}`, {
          headers: { Authorization: `Bearer ${token}`, 'chatgpt-account-id': account, originator: 'pi', accept: 'application/json' },
          redirect: 'error', signal: AbortSignal.timeout(15000),
        });
        const text = response.ok ? await response.text() : '';
        if (!response.ok || text.length > byteLimit) throw new Error('The Codex model catalog is unavailable.');
        this.codex = { account, checkedAt: Date.now(), models: parseCodexSpeeds(JSON.parse(text)) };
        await writeFile(this.file, JSON.stringify(this.codex), { mode: 0o600 }).catch(() => {});
      } catch {
        // What was known stays; with nothing known, ChatGPT models run at their standard speed.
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
