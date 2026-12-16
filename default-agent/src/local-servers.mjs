// The model servers saved in Settings → Subscriptions & API Keys → Local model servers, as both
// Pi Durable (models.mjs) and the channels runtime (channels/src/local-servers.ts) run them: each a
// provider `local-server-<uuid>` on the OpenAI Responses API, its key with the other credentials.
// This module imports no package, so each runtime passes in its own pi-ai (`localStreams`).

// Only a whole, positive count of tokens that fits a 32-bit integer is a limit.
export function tokenLimit(value) {
  return Number.isSafeInteger(value) && value > 0 && value <= 2 ** 31 - 1 ? value : undefined;
}

// Whether a provider id names a local model server.
export const isLocalServer = provider => typeof provider === 'string' && provider.startsWith('local-server-');

// Keep incomplete models selectable so a saved choice never silently routes to another provider.
export function localLimitError(model) {
  if (!isLocalServer(model?.provider)) return;
  const missing = [];
  if (!tokenLimit(model.contextWindow)) missing.push('context window');
  if (!tokenLimit(model.maxTokens)) missing.push('maximum output tokens');
  if (missing.length) return `Before using ${model.name}, enter the ${missing.join(' and ')} in Settings → Subscriptions & API Keys or have the server report ${missing.length === 1 ? 'it' : 'both'} and check again.`;
}

// A request's options with the server's limits enforced: it fails before it is sent when a limit
// is missing or the input leaves no room for a reply, and otherwise asks for no more than fits.
function limited(model, context, options, estimateTokens) {
  const error = localLimitError(model);
  if (error) throw new Error(error);
  // Count the last measured prefix plus new messages and tools, just as Pi does.
  // A compaction request can ask for less than the model's output ceiling.
  const remaining = model.contextWindow - estimateTokens(context);
  if (remaining <= 0) throw new Error(`No room for a reply in ${model.name}'s context window. Shorten the input or start a new chat.`);
  const maxTokens = Math.min(model.maxTokens, remaining, options?.maxTokens ?? model.maxTokens);
  // The Responses adapter can omit the field or raise a small budget to its own
  // minimum. Set the final payload explicitly, including on summary calls.
  return { ...options, maxTokens,
    async onPayload(payload, target) {
      const body = await options?.onPayload?.(payload, target) ?? payload;
      return { ...body, max_output_tokens: maxTokens };
    },
  };
}

// The stream functions of a local model server's provider, over pi-ai's OpenAI Responses API
// (`openAIResponsesApi()`) and its context estimate (`estimateContextTokens`).
export function localStreams({ responses, estimateContextTokens }) {
  const estimate = context => estimateContextTokens(context).tokens;
  return {
    streamSimple: (model, context, options) => responses.streamSimple(model, context, limited(model, context, options, estimate)),
    stream: (model, context, options) => responses.stream(model, context, limited(model, context, options, estimate)),
  };
}

// Pi's thinking levels, lowest first, each with the reasoning effort an OpenAI
// Responses-compatible server takes for it. Off is `none`.
const levelEfforts = { off: 'none', minimal: 'minimal', low: 'low', medium: 'medium', high: 'high', xhigh: 'xhigh', max: 'max' };

// How a model reasons whose server reported `reported` (`reportedReasoning`): each level the
// server takes, sent with the effort's name as the server spells it, and every other level left
// out. The levels need not be contiguous. Off is offered only when the server takes `none` and
// reasoning is not mandatory. A chat starts on the server's own default (Off when the model does
// not reason unasked). Efforts with no matching level are left out. Undefined when no level remains.
export function localThinking(reported) {
  const efforts = Array.isArray(reported?.efforts) ? reported.efforts.filter(effort => typeof effort === 'string') : [];
  const thinkingLevelMap = Object.fromEntries(Object.entries(levelEfforts)
    .map(([level, effort]) => [level, efforts.find(name => name.toLowerCase() === effort) ?? null]));
  if (reported?.mandatory === true) thinkingLevelMap.off = null;
  const levels = Object.keys(thinkingLevelMap).filter(level => thinkingLevelMap[level] !== null);
  if (!levels.length) return undefined;
  const named = levels.find(level => thinkingLevelMap[level] === reported.defaultEffort);
  const defaultThinkingLevel = reported.defaultEnabled === false && levels.includes('off') ? 'off'
    : named ?? (levels.includes('medium') ? 'medium' : levels.find(level => level !== 'off') ?? levels[0]);
  return { thinkingLevelMap, defaultThinkingLevel };
}

// One saved server as the server describes it (`Secrets.piLocalServers`): `contextWindows` and
// `maxOutputTokens` give the limits the person set, else those the server's catalog reported.
// `names` gives the name to show per model id, as Settings shows it. `reasoning` gives what each
// model's catalog entry reported about reasoning (`reportedReasoning`); a model without it does
// not reason as far as Pi knows, so its requests name no effort and the server uses its own.
// Returns the provider's id, name, URL and models, or undefined for an entry that is not a
// server (no id of the right form, no URL, no list of models), which is left out.
export function localServer(server) {
  if (!/^local-server-[a-f0-9-]{36}$/.test(server?.id ?? '') || typeof server.url !== 'string' || !Array.isArray(server.models)) return;
  let host;
  try { host = new URL(server.url).host; } catch { return; }
  const limit = (values, id) => values && typeof values === 'object' && Object.hasOwn(values, id) ? tokenLimit(values[id]) : undefined;
  const names = server.names && typeof server.names === 'object' ? server.names : {};
  const nameOf = id => Object.hasOwn(names, id) && typeof names[id] === 'string' && names[id].trim() ? names[id].trim() : id;
  const reasoning = server.reasoning && typeof server.reasoning === 'object' ? server.reasoning : {};
  return {
    id: server.id, name: host, baseUrl: server.url,
    models: server.models.filter(id => typeof id === 'string' && id).map(id => {
      const thinking = localThinking(Object.hasOwn(reasoning, id) ? reasoning[id] : undefined);
      return { id, name: nameOf(id), reasoning: Boolean(thinking), ...thinking, input: ['text'],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: limit(server.contextWindows, id), maxTokens: limit(server.maxOutputTokens, id) };
    }),
  };
}
