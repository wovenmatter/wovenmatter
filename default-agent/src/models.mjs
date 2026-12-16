import { join } from 'node:path';
import { ModelRuntime } from '@earendil-works/pi-coding-agent';
import { getSupportedThinkingLevels } from '@earendil-works/pi-ai/models';
import { openAIResponsesApi } from '@earendil-works/pi-ai/api/openai-responses.lazy';
import { estimateContextTokens } from '@earendil-works/pi-ai/utils/estimate';
import { registerClaude } from './claude.mjs';
import { isLocalServer, localServer, localStreams, tokenLimit } from './local-servers.mjs';
import { Speeds } from './speed.mjs';

export { localLimitError, localThinking } from './local-servers.mjs';

export const subscriptions = [
  { id: 'openai-codex', name: 'ChatGPT', kind: 'subscription' },
  { id: 'xai', name: 'Grok', kind: 'subscription' },
  { id: 'claude-subscription', name: 'Claude', kind: 'subscription' },
];
// Stock providers that need more than one key (accounts, regions, gateways) are left out.
const needsMoreThanAKey = new Set(['amazon-bedrock', 'azure', 'google-vertex', 'cloudflare-ai-gateway', 'cloudflare-workers-ai', 'github-copilot', 'openai-codex', 'xai']);
const searchProviders = [
  { id: 'exa', name: 'Exa web search', kind: 'apiKey' },
  { id: 'brave', name: 'Brave web search', kind: 'apiKey' },
  { id: 'firecrawl', name: 'Firecrawl web search', kind: 'apiKey' },
];
const preferred = ['openai-codex', 'claude-subscription', 'xai', 'anthropic', 'openai'];

// pi-ai's model runtime with its stock catalogs (cached in the data folder),
// credentials from the server, the Claude subscription, and an API-key route to xAI
// beside the Grok subscription.
export async function createModels({ dataDirectory, credentials, extraProviders = [] }) {
  const runtime = await ModelRuntime.create({ credentials, modelsPath: null, modelsStorePath: join(dataDirectory, 'models.json'), refreshOnCreate: false });
  const xai = runtime.getProvider('xai');
  runtime.registerNativeProvider({ ...xai, id: 'xai-api', name: 'xAI', auth: { apiKey: xai.auth.apiKey }, refreshModels: undefined,
    getModels: () => runtime.getModels('xai').map(model => ({ ...model, provider: 'xai-api' })),
    getAllModels: () => runtime.getModels('xai').map(model => ({ ...model, provider: 'xai-api' })) });
  const claude = registerClaude(runtime, { dataDirectory, credentials });
  for (const provider of extraProviders) runtime.registerNativeProvider(provider);
  return { runtime, claude, credentials, speeds: new Speeds({ dataDirectory, runtime }) };
}

export function providerList(runtime) {
  const apiKey = runtime.getProviders().filter(provider => provider.auth?.apiKey && !needsMoreThanAKey.has(provider.id) && provider.id !== 'claude-subscription')
    .map(provider => ({ id: provider.id, name: provider.name, kind: 'apiKey' }));
  return [...subscriptions, ...apiKey, ...searchProviders];
}

// The models the supplied credentials can use, preferred providers first, each
// provider's newest first.
export async function availableModels({ runtime, claude, credentials }) {
  const ids = await credentials.providers();
  if (ids.includes('claude-subscription')) await claude.loadModels();
  const order = id => { const index = preferred.indexOf(id); return index < 0 ? preferred.length : index; };
  return ids.filter(id => runtime.getProvider(id)).sort((a, b) => order(a) - order(b))
    .flatMap(id => newestFirst(runtime.getModels(id).filter(model => model.type === undefined || model.type === 'chat')));
}

// `models` newest release first, by the rule of the channels runtime's `newestFirst`
// (channels/src/model-catalog.ts): the version numbers in the id, else in the name
// (Claude's `opus` is "Opus 5.5"), highest first, then the name. Dates and sizes
// are not versions, a model with none goes last, a provider's own `default`
// choice (Claude's "Default (recommended)") stays first, and a reseller's models
// (`anthropic/claude-opus-5.5`) stay together by lab.
export function newestFirst(models) {
  const versionOf = text => [...text.replace(/\d{4}-\d{2}-\d{2}|(?<!\d)\d{2}-\d{4}(?!\d)/gu, '')
    .matchAll(/(?<!\d)\d{1,3}(?![\dbBkKmM]|x\d)/gu)].map(match => Number(match[0]));
  const keyed = models.map(model => {
    const slash = model.id.indexOf('/');
    const version = versionOf(model.id.slice(slash + 1));
    return { model, first: model.id.slice(slash + 1) === 'default', lab: slash < 0 ? '' : model.id.slice(0, slash), version: version.length ? version : versionOf(model.name ?? '') };
  });
  return keyed.sort((a, b) => {
    if (a.first !== b.first) return a.first ? -1 : 1;
    if (a.lab !== b.lab) return a.lab < b.lab ? -1 : 1;
    for (let index = 0; index < Math.max(a.version.length, b.version.length); index++) {
      const [x, y] = [a.version[index], b.version[index]];
      if (x === undefined) return 1;
      if (y === undefined) return -1;
      if (x !== y) return y - x;
    }
    return (a.model.name ?? '').localeCompare(b.model.name ?? '', 'en', { numeric: true, sensitivity: 'base' })
      || (a.model.id < b.model.id ? -1 : a.model.id > b.model.id ? 1 : 0);
  }).map(entry => entry.model);
}

// Refresh catalogs of the providers in use in the background; resolves true when anything changed.
export async function refreshCatalogs({ runtime, credentials }) {
  const ids = (await credentials.providers()).filter(id => runtime.getProvider(id)?.refreshModels);
  if (!ids.length) return false;
  const before = JSON.stringify(ids.map(id => runtime.getModels(id).map(model => model.id)));
  await runtime.refresh({ allowNetwork: true, providers: ids, signal: AbortSignal.timeout(15000) }).catch(() => {});
  return before !== JSON.stringify(ids.map(id => runtime.getModels(id).map(model => model.id)));
}

// OpenAI Responses-compatible model servers on this machine or the tailnet
// (`local-servers.mjs`, which the channels runtime shares). A server no longer
// saved is removed.
const localServerStreams = localStreams({ responses: openAIResponsesApi(), estimateContextTokens });
export function registerLocalServers(runtime, servers = []) {
  if (!Array.isArray(servers)) return;
  for (const { id } of runtime.getProviders()) {
    if (isLocalServer(id) && !servers.some(server => server?.id === id)) runtime.unregisterProvider(id);
  }
  for (const server of servers) {
    const provider = localServer(server);
    if (!provider) continue;
    runtime.registerProvider(provider.id, { name: provider.name, baseUrl: provider.baseUrl, api: 'openai-responses', authHeader: true,
      streamSimple: localServerStreams.streamSimple, models: provider.models });
  }
}

// The context window a model server's catalog entry reports: the smallest of the windows it
// says it serves, so none is overstated. vLLM and SGLang give `max_model_len`; Magnitude and
// OpenRouter-style catalogs `context_length`, and OpenRouter the serving provider's own in
// `top_provider`; others `context_window`; llama.cpp a slot's window in `meta.n_ctx`.
// llama.cpp's `meta.n_ctx_train` is the length a model was trained on, not what the server
// serves, so it is not read.
export function reportedContextWindow(entry) {
  return smallestLimit(entry?.loaded_context_length, entry?.max_model_len, entry?.context_length,
    entry?.context_window, entry?.top_provider?.context_length, entry?.meta?.n_ctx);
}

// Only explicit generation ceilings. A training length, context size, or default
// sampling parameter says nothing about the maximum length of a reply.
export function reportedMaxOutputTokens(entry) {
  return smallestLimit(...[entry, entry?.top_provider, entry?.meta].flatMap(source =>
    [source?.max_output_tokens, source?.max_completion_tokens, source?.max_new_tokens]));
}

function smallestLimit(...values) {
  const limits = values.map(tokenLimit).filter(Boolean);
  return limits.length ? Math.min(...limits) : undefined;
}

// The display name a model server's catalog entry gives, such as Magnitude's `name`: one line,
// and none that only repeats the id. Only for showing; requests use the id.
export function reportedName(entry) {
  const name = typeof entry?.name === 'string' ? entry.name.trim() : '';
  return name && name !== entry.id && name.length <= 256 && !/\p{Cc}/u.test(name) ? name : undefined;
}

// The reasoning a model server's catalog entry reports, in the top-level `reasoning` that
// Magnitude gives: the efforts the model takes (`supported_efforts`), by the server's own
// names, the one it uses when a request names none (`default_effort`), whether it reasons
// unasked (`default_enabled`), and whether it always reasons (`mandatory`). Undefined for an
// entry that names no efforts, as OpenAI's catalog and most servers give none.
export function reportedReasoning(entry) {
  const reasoning = entry?.reasoning;
  if (!reasoning || typeof reasoning !== 'object' || !Array.isArray(reasoning.supported_efforts)) return undefined;
  const efforts = [...new Set(reasoning.supported_efforts.filter(effort => typeof effort === 'string' && /^[A-Za-z0-9_-]{1,32}$/.test(effort)))].slice(0, 16);
  if (!efforts.length) return undefined;
  return { efforts,
    ...(efforts.includes(reasoning.default_effort) ? { defaultEffort: reasoning.default_effort } : {}),
    ...(typeof reasoning.default_enabled === 'boolean' ? { defaultEnabled: reasoning.default_enabled } : {}),
    ...(typeof reasoning.mandatory === 'boolean' ? { mandatory: reasoning.mandatory } : {}) };
}

// Checks a model server: its catalog, then a tiny unsaved Responses turn
// only when a model reports both limits. Discovery must work without them.
export async function probeLocalServer(address, key, { catalogOnly = false } = {}) {
  let url;
  try { url = new URL(String(address ?? '').trim()); } catch { throw new Error('Enter a full server URL, such as http://localhost:32100/v1.'); }
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password || url.search || url.hash) {
    throw new Error('Use an HTTP or HTTPS URL without embedded credentials, query parameters, or fragments.');
  }
  url.pathname = url.pathname.replace(/\/+$/, '') || '/v1';
  const base = url.href.replace(/\/$/, '');
  if (typeof key !== 'string' || !key.trim() || /[\r\n]/.test(key)) throw new Error('Enter the server API key.');
  // The Responses turn may wait while the server loads its model, as Magnitude does for one not loaded.
  async function request(path, body) {
    let response;
    try {
      response = await fetch(base + path, { method: body ? 'POST' : 'GET', redirect: 'error', signal: AbortSignal.timeout(body ? 180000 : 20000),
        headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' }, ...(body ? { body: JSON.stringify(body) } : {}) });
    } catch (error) {
      if (body && error?.name === 'TimeoutError') throw new Error('The server listed its models but did not answer within 3 minutes. Check that its model can load.');
      throw new Error('The server could not be reached. Check the URL, server, and Tailscale connection. Redirects are not followed.');
    }
    if ([401, 403].includes(response.status)) throw new Error('The server rejected this API key. Check the key and its permissions.');
    if (response.status === 404) throw new Error(`The server does not expose ${path}. Use an OpenAI Responses-compatible server URL ending in /v1.`);
    if (!response.ok) throw new Error(`The server returned HTTP ${response.status} for ${path}. Check that its model is loaded and the Responses API is enabled.`);
    try { return await response.json(); } catch { throw new Error('The server did not return an OpenAI-compatible JSON response.'); }
  }
  const listed = await request('/models');
  const entries = Array.isArray(listed?.data) ? listed.data.filter(model => typeof model?.id === 'string' && model.id && model.id.length <= 256) : [];
  const models = [...new Set(entries.map(model => model.id))];
  if (!models.length || models.length > 1000) throw new Error('The server did not return a usable model catalog. Load a model and reconnect.');
  const contextWindows = {};
  const maxOutputTokens = {};
  const names = {};
  const reasoning = {};
  for (const entry of entries) {
    const window = reportedContextWindow(entry);
    if (window && !Object.hasOwn(contextWindows, entry.id)) contextWindows[entry.id] = window;
    const output = reportedMaxOutputTokens(entry);
    if (output && !Object.hasOwn(maxOutputTokens, entry.id)) maxOutputTokens[entry.id] = output;
    const name = reportedName(entry);
    if (name && !Object.hasOwn(names, entry.id)) names[entry.id] = name;
    const reported = reportedReasoning(entry);
    if (reported && !Object.hasOwn(reasoning, entry.id)) reasoning[entry.id] = reported;
  }
  const result = { url: base, models, contextWindows, maxOutputTokens, names, reasoning };
  const model = models.find(id => Object.hasOwn(contextWindows, id) && Object.hasOwn(maxOutputTokens, id));
  if (catalogOnly || !model) return result;
  const reply = await request('/responses', { model, input: 'Reply OK.', max_output_tokens: 1, store: false, stream: false });
  if (reply?.object !== 'response' || !Array.isArray(reply.output) || !['completed', 'incomplete'].includes(reply.status)) {
    throw new Error('The server listed models but did not complete a compatible Responses API check.');
  }
  return result;
}

export const modelReference = model => `${model.provider}/${model.id}`;

// The models Pi Durable's settings offer, from those available: the enabled
// providers' models (a model server's always) that are listed, the default first
// (every one when none is listed).
export function offeredModels(available, settings = {}) {
  const providers = Array.isArray(settings.providers) ? new Set(settings.providers) : undefined;
  const enabled = providers ? available.filter(model => providers.has(model.provider) || isLocalServer(model.provider)) : available;
  const listed = [settings.defaultModel, ...(Array.isArray(settings.models) ? settings.models : [])].filter(Boolean);
  if (!listed.length) return enabled;
  const byReference = new Map(enabled.map(model => [modelReference(model), model]));
  const offered = [...new Set(listed)].map(reference => byReference.get(reference)).filter(Boolean);
  return offered.length ? offered : enabled;
}

// Every model of the providers the credentials reach, for the settings' catalog.
export async function catalog(models, { refresh = false } = {}) {
  // Claude's list comes from Claude Code, so a refresh asks it again.
  const claude = refresh && (await models.credentials.providers()).includes('claude-subscription');
  if (refresh) await Promise.all([refreshCatalogs(models), claude ? models.claude.loadModels({ refresh: true }) : undefined]);
  return (await availableModels(models)).map(model => ({
    id: modelReference(model), name: model.name ?? model.id, provider: model.provider,
    providerName: models.runtime.getProvider(model.provider)?.name ?? model.provider,
    ...(model.contextWindow > 0 ? { contextWindow: model.contextWindow } : {}),
    ...(model.contextWindows?.length > 1 ? { contextWindows: model.contextWindows } : {}),
  }));
}
export const thinkingLevels = model => model ? getSupportedThinkingLevels(model) : [];

// The thinking level a chat on `model` starts on, and goes to when its own is not one the
// model offers: a model server's default, else medium where the model has it.
export function defaultThinkingLevel(model) {
  const levels = thinkingLevels(model);
  if (levels.includes(model?.defaultThinkingLevel)) return model.defaultThinkingLevel;
  return levels.includes('medium') ? 'medium' : undefined;
}
