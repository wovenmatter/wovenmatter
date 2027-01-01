import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { accessSync, constants, readFileSync, statSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { delimiter, join } from 'node:path';
import { promisify } from 'node:util';
import { createAssistantMessageEventStream } from '@earendil-works/pi-ai';
import { ANTHROPIC_MODELS } from '@earendil-works/pi-ai/providers/anthropic.models';
import { getSystemMessageText, renderSystemMessageUpdate } from '@earendil-works/pi-ai/utils/text';
import { getCurrentTools } from '@earendil-works/pi-ai/utils/transcript';
import { humanMessage } from './rpc.mjs';

// The Claude subscription is the Claude Code sign-in on this machine, used
// through the Claude Agent SDK with its default configuration and the Claude
// Code installed here. Claude keeps its own tokens. Pi keeps the agent loop
// and runs the tools: each model request replays the transcript into a fresh
// SDK query that may make exactly one model request. The request declares
// Pi's tools under Pi's own names, so the model sees exactly the names Pi's
// prompt uses; Claude Code has no tools of its own and runs none.

export const claudeProvider = 'claude-subscription';
// The most of a request body sent in CLAUDE_CODE_EXTRA_BODY, under Linux's
// 128 KiB limit for one environment string. A chat's tools are about 31 KB.
export const maxExtraBody = 120 * 1024;
const api = 'claude-agent-sdk';
// The cache lifetime of a chat: Claude Code's own for a subscription. One request's breakpoints must not
// put a shorter lifetime before a longer one, so Claude Code is told to use this one too.
const cacheTTL = '1h';
// The content blocks that can carry a cache breakpoint (thinking blocks cannot).
const cacheable = new Set(['text', 'tool_use']);
// Follows every turn's tool results, to carry the cache breakpoint (see `markCache`).
const resultsEnd = '<system-reminder>End of tool results.</system-reminder>';
const execute = promisify(execFile);
const zeroCost = () => ({ input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 });
// Claude Code's own failure when it has no sign-in ("Not logged in · Please run /login").
const notSignedIn = /not logged in|please run \/login|authentication_failed/i;
const notSignedInMessage = 'Claude Code is not signed in on this machine. Sign in with Claude in Settings → Subscriptions & API Keys.';

// The installed Claude Code: the first executable `claude` on PATH, looked up at each use.
export function claudeExecutable(path = process.env.PATH ?? '') {
  for (const folder of path.split(delimiter)) {
    if (!folder) continue;
    const candidate = join(folder, 'claude');
    try { if (statSync(candidate).isFile()) { accessSync(candidate, constants.X_OK); return candidate; } } catch {}
  }
  throw new Error('Claude Code is not installed on this machine.');
}

// Whether a Woven Matter server here is replacing Claude Code now: it leaves its process id in this
// file while it does (`CLIUpdates` in the server). One left by a server that died counts for nothing.
export function claudeUpdating(folder = process.env.WOVEN_CLI_UPDATES) {
  if (!folder) return false;
  const mark = join(folder, 'claude.updating');
  try {
    const pid = Number(readFileSync(mark, 'utf8'));
    if (!(pid > 0) || Date.now() - statSync(mark).mtimeMs > 900000) return false;
    process.kill(pid, 0);
    return true;
  } catch (error) { return error.code === 'EPERM'; }
}

// Waits for that to end, so no request starts Claude Code from files half replaced.
export async function claudeReady(folder) {
  while (claudeUpdating(folder)) await new Promise(resolve => setTimeout(resolve, 250));
}

// The caller's environment, without anything that would switch Claude away from its own sign-in.
function claudeEnvironment(extra = {}) {
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(ANTHROPIC_|CLAUDECODE$|CLAUDE_CODE_ENTRYPOINT$|CLAUDE_CODE_OAUTH_TOKEN$)/.test(key)));
  return { ...env, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1', DISABLE_TELEMETRY: '1', DISABLE_ERROR_REPORTING: '1', ...extra };
}

// The environment for reading the plan limits. Claude Code counts asking for them as nonessential
// traffic: told to avoid that, it only repeats what another Claude Code here saved within about the
// last hour, and otherwise gives none. The rest of what that setting turns off stays off.
function limitsEnvironment() {
  const { CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: _, ...env } = claudeEnvironment({ DISABLE_AUTOUPDATER: '1' });
  return env;
}

async function sdkQuery(options) {
  const { query } = await import('@anthropic-ai/claude-agent-sdk');
  await claudeReady();
  const pathToClaudeCodeExecutable = claudeExecutable();
  return query({ ...options, options: { ...options.options, pathToClaudeCodeExecutable, mcpServersDelivery: 'argv' } });
}

// Whether Claude Code on this machine is signed in with a Claude subscription. `signedIn` is
// undefined when Claude Code gave no answer (it timed out or printed something unreadable),
// which says nothing either way. `installed` is false without Claude Code; `apiKey` is true when
// it is signed in another way (an API key or the Anthropic Console), which is not the subscription.
export async function claudeStatus() {
  let executable, stdout;
  if (claudeUpdating()) return {};
  try { executable = claudeExecutable(); } catch { return { signedIn: false, installed: false }; }
  try {
    ({ stdout } = await execute(executable, ['auth', 'status', '--json'], { env: claudeEnvironment(), timeout: 10000, maxBuffer: 65536 }));
  } catch (error) {
    // Signed out, it exits 1 and still prints its status.
    if (!error.stdout) return {};
    stdout = error.stdout;
  }
  try {
    const value = JSON.parse(stdout);
    const signedIn = value.loggedIn === true && value.authMethod === 'claude.ai';
    return { signedIn, account: typeof value.email === 'string' ? value.email : undefined,
      ...(typeof value.orgName === 'string' ? { organization: value.orgName } : {}), ...(value.loggedIn === true && !signedIn ? { apiKey: true } : {}) };
  } catch { return {}; }
}

function modelName(model) {
  const base = model.value.replace(/\[1m\]$/, '').replace(/^claude-/, '');
  const family = base.match(/^[a-z]+/i)?.[0];
  if (!family || base === 'default') return model.displayName;
  const title = family[0].toUpperCase() + family.slice(1).toLowerCase();
  const resolved = typeof model.resolvedModel === 'string' ? model.resolvedModel : model.value;
  const number = resolved.match(new RegExp(`^claude-${family}-(\\d+(?:[-.]\\d{1,2})?)(?:-\\d{8})?(?:\\[1m\\])?$`, 'i'))?.[1];
  return number ? `${title} ${number.replace('-', '.')}` : model.displayName;
}

// Claude Code's list leaves the window out; Pi's catalog of Claude's models has it, as the channels runtime reads it
// (channels/src/claude/window.ts). A model with room for a million tokens runs at 400,000, as Claude Code
// runs it, or at the million when chosen. Opus 4.6 and Sonnet 4.6 run at 200,000 unless Claude Code is
// asked for their million as `[1m]`. A model newer than the catalog takes what Claude Code reported
// running it with, until then 200,000.
const million = 1000000;
const small = 200000;
const askedFor = /^claude-(opus|sonnet)-4-6$/;
const reported = new Map();

// Keep the window and output limit Claude Code reported running a model with (`ModelUsage`).
export function noteReportedModel(id, usage) {
  const { contextWindow, maxOutputTokens } = usage ?? {};
  if (typeof contextWindow !== 'number' || contextWindow <= 0) return;
  reported.set(id.replace(/\[1m\]$/, ''), { contextWindow, maxTokens: typeof maxOutputTokens === 'number' && maxOutputTokens > 0 ? maxOutputTokens : 32000 });
}

// The windows a model can run with (the first is its default; one or none means no choice) and its output limit.
export function claudeWindows(model) {
  const id = (model.resolvedModel ?? model.value).replace(/\[1m\]$/, '');
  const known = ANTHROPIC_MODELS[id] ?? ANTHROPIC_MODELS[id.replace(/-\d{8}$/, '')] ?? reported.get(id);
  const asked = [model.value, model.resolvedModel].some(name => name?.endsWith('[1m]'));
  const window = known?.contextWindow ?? small;
  const choices = askedFor.test(id) && !asked ? [small, million] : window >= million ? [400000, million] : [window];
  return { choices, maxTokens: known?.maxTokens ?? 32000 };
}

// The window a model runs at: the one chosen in Pi Durable's settings when it is one of its choices.
export function contextWindow(model, chosen) {
  const { choices } = claudeWindows(model);
  return choices.includes(chosen) ? chosen : choices[0];
}

// The model name Claude Code runs a model by: `[1m]` where its million must be asked for.
export function claudeModelName(model) {
  return askedFor.test(model.id.replace(/-\d{8}$/, '')) && model.contextWindow >= million ? `${model.id}[1m]` : model.id;
}

export function registerClaude(runtime, { dataDirectory, credentials }) {
  const cacheFile = join(dataDirectory, 'claude-models.json');
  const workspace = join(dataDirectory, 'claude-workspace');
  const state = { models: [], loading: undefined, windows: {} };
  const definitions = () => state.models.map(model => ({
    id: model.value, name: modelName(model), provider: claudeProvider, api, baseUrl: 'claude-agent-sdk://local',
    reasoning: Boolean(model.supportedEffortLevels?.length), input: ['text', 'image'],
    thinkingLevelMap: Object.fromEntries(['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'].map(level => [level,
      level === 'off' || model.supportedEffortLevels?.includes(level) ? level : null])),
    contextWindow: contextWindow(model, state.windows[`${claudeProvider}/${model.value}`]), maxTokens: claudeWindows(model).maxTokens,
    contextWindows: claudeWindows(model).choices, cost: zeroCost(),
  }));
  const signedIn = async () => Boolean(await credentials.current(claudeProvider));
  const stream = (model, context, options = {}) => claudeStream(model, context, options, workspace);
  runtime.registerNativeProvider({
    id: claudeProvider, name: 'Claude subscription',
    auth: { apiKey: {
      name: 'Claude Code sign-in',
      check: async () => await signedIn() ? { type: 'oauth', source: 'Claude Code' } : undefined,
      resolve: async () => await signedIn() ? { auth: {}, source: 'Claude Code' } : undefined,
    } },
    getModels: definitions, getAllModels: definitions, stream, streamSimple: stream,
  });
  return {
    // The windows chosen in Pi Durable's settings, by `provider/model`.
    setContextWindows(windows) { state.windows = windows && typeof windows === 'object' ? windows : {}; },
    // The models Claude Code offers this sign-in, cached in the data folder. `refresh` asks
    // Claude Code again; a list it could not give keeps the one there was.
    async loadModels({ refresh = false } = {}) {
      // A refresh asks Claude Code itself, after any load already on its way.
      if (refresh) await state.loading;
      if (state.models.length && !refresh) return;
      state.loading ??= (async () => {
        if (!refresh) {
          try {
            const saved = JSON.parse(await readFile(cacheFile, 'utf8'));
            if (Array.isArray(saved) && saved.length) { state.models = saved; return; }
          } catch {}
        }
        try {
          state.models = await discoverModels(workspace);
          await writeFile(cacheFile, JSON.stringify(state.models), { mode: 0o600 });
        } catch {}
      })().finally(() => { state.loading = undefined; });
      return state.loading;
    },
  };
}

// An empty streaming input starts the runtime without sending a model request.
async function discoverModels(workspace) {
  await mkdir(workspace, { recursive: true, mode: 0o700 });
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 15000);
  async function* input() { await new Promise(resolve => controller.signal.addEventListener('abort', resolve, { once: true })); }
  const session = await sdkQuery({ prompt: input(), options: {
    cwd: workspace, env: claudeEnvironment(), tools: [], settingSources: [], strictMcpConfig: true, mcpServers: {},
    persistSession: false, abortController: controller, stderr: () => {} } });
  try {
    const models = await session.supportedModels();
    if (!Array.isArray(models) || !models.every(model => typeof model?.value === 'string' && typeof model.displayName === 'string')) throw new Error('Claude did not list its models.');
    return models;
  } finally { clearTimeout(timer); controller.abort(); session.close?.(); }
}

// Claude Code's plan limits on this machine, as its own /usage reads them, with the account
// it is signed in as. It starts the runtime with an empty input, so no model request is
// made. Null when Claude Code is signed in some other way than a Claude subscription. When it
// is, but Claude Code could not get the limits, the account comes with an `error` instead. Claude
// Code names a subscription's plan even when the sign-in lacks the permission to read its limits.
export async function claudeLimits(workspace) {
  await mkdir(workspace, { recursive: true, mode: 0o700 });
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 30000);
  async function* input() { await new Promise(resolve => controller.signal.addEventListener('abort', resolve, { once: true })); }
  const session = await sdkQuery({ prompt: input(), options: {
    cwd: workspace, env: limitsEnvironment(), tools: [], settingSources: [], strictMcpConfig: true, mcpServers: {},
    persistSession: false, abortController: controller, stderr: () => {} } });
  try {
    const account = (await session.initializationResult())?.account ?? {};
    if (account.apiProvider && account.apiProvider !== 'firstParty') return null;
    const usage = await session.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET({ skipBehaviors: true });
    const available = usage?.rate_limits_available === true;
    if (!available && typeof account.subscriptionType !== 'string') return null;
    return {
      email: typeof account.email === 'string' ? account.email : null,
      organization: typeof account.organization === 'string' ? account.organization : null,
      plan: typeof account.subscriptionType === 'string' ? account.subscriptionType : usage.subscription_type ?? null,
      ...(available && usage.rate_limits ? { rateLimits: usage.rate_limits } : { error: available
        ? 'Claude Code could not get its limits. Try again later.'
        : 'This Claude Code sign-in cannot read its limits. Signing in to Claude again may fix it.' }),
    };
  } finally { clearTimeout(timer); controller.abort(); session.close?.(); }
}

const toolID = value => /^[A-Za-z0-9_-]{1,64}$/.test(value) ? value
  : value.replace(/[^A-Za-z0-9_-]/g, '_').slice(0, 47) + '_' + createHash('sha256').update(value).digest('hex').slice(0, 16);

function contentBlocks(content) {
  if (typeof content === 'string') return content ? [{ type: 'text', text: content }] : [];
  return (content ?? []).flatMap(block => block.type === 'text' ? (block.text ? [{ type: 'text', text: block.text }] : [])
    : block.type === 'image' ? [{ type: 'image', source: { type: 'base64', media_type: block.mimeType, data: block.data } }] : []);
}

// Pi's transcript as Claude Agent SDK input frames, plus the tool inventory and system prompt.
export function claudeRequest(context, model) {
  const inventory = getCurrentTools(context.messages).map(tool => ({ name: tool.name, description: tool.description, inputSchema: JSON.parse(JSON.stringify(tool.parameters)) }));
  const frames = [];
  // The prompt is the chat's first system message. A later one stays where it happened, as Pi keeps it
  // for an API that takes system messages mid-conversation: folded into the prompt, it would change the
  // head of the request, and the whole conversation after it would be written to the cache again.
  let system;
  for (const message of context.messages) {
    let role = message.role, content;
    if (role === 'system') {
      if (system === undefined) { system = getSystemMessageText(message); continue; }
      const update = renderSystemMessageUpdate(message);
      if (!update) continue;
      role = 'user';
      content = [{ type: 'text', text: `<system-reminder>\n${update}\n</system-reminder>` }];
    } else if (role === 'assistant') {
      content = message.content.flatMap(block => {
        if (block.type === 'text') return block.text ? [{ type: 'text', text: block.text }] : [];
        if (block.type === 'toolCall') return [{ type: 'tool_use', id: toolID(block.id), name: block.name, input: block.arguments }];
        // Signed thinking is valid only for the model that produced it.
        if (block.type === 'thinking' && block.thinkingSignature && message.api === api && message.model === model.id) {
          return [block.redacted ? { type: 'redacted_thinking', data: block.thinkingSignature } : { type: 'thinking', thinking: block.thinking, signature: block.thinkingSignature }];
        }
        return [];
      });
    } else if (role === 'toolResult') {
      role = 'user';
      content = [{ type: 'tool_result', tool_use_id: toolID(message.toolCallId), content: contentBlocks(message.content), is_error: message.isError === true }];
    } else content = contentBlocks(message.content);
    if (!content.length) continue;
    if (role === 'user' && frames.at(-1)?.type === 'user') frames.at(-1).message.content.push(...content);
    else frames.push({ type: role, message: { role, content }, parent_tool_use_id: null, session_id: '' });
  }
  if (frames.at(-1)?.type !== 'user') throw new Error('Claude needs a user message or tool result to answer.');
  markCache(frames);
  return { frames, inventory, system: system ?? '' };
}

// Claude Code ends each request with a message of its own (its environment and the date) and puts the
// conversation's only cache breakpoint on it. The next request is a new process that replays the history
// without that message, so nothing after the system prompt would ever be read from the cache. This adds a
// breakpoint on the conversation itself. That message also changes how the API reads the turn just before
// it: a breakpoint on a tool result or on the user's message there is never read back. One on a text after
// the tool results is, and so is one on the reply before a user's message (measured against the API).
function markCache(frames) {
  for (const { message: { content } } of frames) {
    const results = content.filter(block => block.type === 'tool_result');
    if (!results.length) continue;
    const rest = content.filter(block => block.type !== 'tool_result');
    content.splice(0, content.length, ...results, { type: 'text', text: resultsEnd }, ...rest);
  }
  const results = frames.at(-1).message.content.findLast(block => block.text === resultsEnd);
  const reply = frames.findLast(frame => frame.type === 'assistant');
  const at = results ?? reply?.message.content.findLast(block => cacheable.has(block.type));
  if (at) at.cache_control = { type: 'ephemeral', ttl: cacheTTL };
}

function claudeStream(model, context, options, workspace) {
  const stream = createAssistantMessageEventStream();
  const message = { role: 'assistant', api, provider: model.provider, model: model.id, content: [], timestamp: Date.now(), stopReason: 'stop',
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: zeroCost() } };
  run().then(() => {
    stream.push({ type: 'done', reason: message.stopReason, message });
    stream.end(message);
  }, error => {
    message.stopReason = options.signal?.aborted ? 'aborted' : 'error';
    message.errorMessage = options.signal?.aborted ? 'Cancelled.' : humanMessage(error);
    stream.push({ type: 'error', reason: message.stopReason, error: message });
    stream.end(message);
  });
  return stream;

  async function run() {
    const request = claudeRequest(context, model);
    const controller = new AbortController();
    const abort = () => controller.abort();
    options.signal?.addEventListener('abort', abort, { once: true });
    if (options.signal?.aborted) controller.abort();
    await mkdir(workspace, { recursive: true, mode: 0o700 });
    let query, timer, acknowledge, started = false, failure;
    const response = { message: undefined, complete: false, json: new Map() }, indices = new Map();
    const resetTimer = () => { clearTimeout(timer); timer = setTimeout(() => controller.abort(), 180000); timer.unref?.(); };
    try {
      const body = { tools: request.inventory.map(tool => ({ name: tool.name, description: tool.description, input_schema: tool.inputSchema })) };
      if (options.maxTokens) body.max_tokens = options.maxTokens;
      if (options.reasoning) {
        if (model.reasoning) body.thinking = { type: 'adaptive' };
        body.output_config = { effort: options.reasoning };
      } else body.thinking = { type: 'disabled' };
      const extraBody = JSON.stringify(body);
      // Claude Code takes the tools in one environment variable, which Linux caps at 128 KiB.
      if (Buffer.byteLength(extraBody) > maxExtraBody) {
        throw new Error(`This chat's tools are too large to send through Claude Code (${Math.round(Buffer.byteLength(extraBody) / 1024)} KB). Turn code mode to Only, or turn some tools off.`);
      }
      // Earlier user frames are appended without a model request; each waits for its zero-turn result.
      async function* input() {
        for (const [index, frame] of request.frames.entries()) {
          controller.signal.throwIfAborted();
          const replay = frame.type === 'user' && index < request.frames.length - 1;
          const waiting = replay ? new Promise(resolve => { acknowledge = resolve; }) : undefined;
          yield { ...frame, client_composed: true, ...(replay ? { shouldQuery: false } : {}) };
          if (waiting) await Promise.race([waiting, new Promise(resolve => controller.signal.addEventListener('abort', resolve, { once: true }))]);
        }
      }
      resetTimer();
      query = await sdkQuery({ prompt: input(), options: {
        cwd: workspace, model: claudeModelName(model), tools: [], settingSources: [], strictMcpConfig: true, persistSession: false,
        systemPrompt: { type: 'custom', prompt: request.system, snapshot: false },
        maxTurns: 1, permissionMode: 'dontAsk', includePartialMessages: true, abortController: controller, stderr: () => {},
        mcpServers: {},
        env: claudeEnvironment({ CLAUDE_CODE_EXTRA_BODY: extraBody, ENABLE_TOOL_SEARCH: 'false', CLAUDE_CODE_MAX_RETRIES: '0',
          CLAUDE_CODE_TOTAL_TOKENS_REMINDER: 'off', DISABLE_AUTO_COMPACT: '1', CLAUDE_CODE_PROMPT_CACHE_TTL: cacheTTL,
          ...(options.maxTokens ? { CLAUDE_CODE_MAX_OUTPUT_TOKENS: String(options.maxTokens) } : {}) }),
      } });
      for await (const event of query) {
        resetTimer();
        if (event.type === 'result') for (const [id, usage] of Object.entries(event.modelUsage ?? {})) noteReportedModel(id, usage);
        if (event.type === 'result' && acknowledge) {
          if (event.is_error || event.num_turns !== 0) throw new Error('Claude could not restore this conversation.');
          const resolve = acknowledge; acknowledge = undefined; resolve();
        } else if (event.type === 'result' && event.is_error) {
          failure = [event.result, ...(event.errors ?? [])].filter(Boolean).join(' ');
          break;
        } else if (event.type === 'assistant' && event.error) {
          failure = (event.message?.content ?? []).filter(block => block.type === 'text').map(block => block.text).join(' ') || String(event.error);
        } else if (event.type === 'stream_event' && event.parent_tool_use_id === null) {
          receive(event.event);
          if (response.complete) break;
        }
      }
      controller.signal.throwIfAborted();
      if (!response.complete && failure && notSignedIn.test(failure)) throw new Error(notSignedInMessage);
      if (!response.complete) throw new Error(failure || 'Claude stopped before completing its response.');
      finish();
    } finally {
      clearTimeout(timer);
      acknowledge?.();
      controller.abort();
      query?.close?.();
      options.signal?.removeEventListener('abort', abort);
    }

    // One Messages API streaming event of the first response.
    function receive(event) {
      if (event.type === 'error') throw new Error(event.error?.message ?? 'Claude could not complete its response.');
      if (event.type === 'message_start') {
        response.message = structuredClone(event.message);
        if (!started) { started = true; stream.push({ type: 'start', partial: message }); }
      } else if (event.type === 'content_block_start') {
        const block = structuredClone(event.content_block);
        response.message.content[event.index] = block;
        if (['text', 'thinking', 'redacted_thinking'].includes(block.type)) {
          const index = message.content.length; indices.set(event.index, index);
          message.content.push(block.type === 'text' ? { type: 'text', text: block.text ?? '' } : { type: 'thinking', thinking: block.thinking ?? '', ...(block.type === 'redacted_thinking' ? { redacted: true, thinkingSignature: block.data } : {}) });
          stream.push({ type: block.type === 'text' ? 'text_start' : 'thinking_start', contentIndex: index, partial: message });
        }
      } else if (event.type === 'content_block_delta') {
        const block = response.message.content[event.index], delta = event.delta;
        if (delta.type === 'input_json_delta') { response.json.set(event.index, (response.json.get(event.index) ?? '') + delta.partial_json); return; }
        const field = { text_delta: 'text', thinking_delta: 'thinking', signature_delta: 'signature' }[delta.type];
        if (!field) return;
        block[field] = (block[field] ?? '') + delta[field];
        if (field !== 'signature' && indices.has(event.index)) {
          const index = indices.get(event.index);
          message.content[index][field] += delta[field];
          stream.push({ type: field === 'text' ? 'text_delta' : 'thinking_delta', contentIndex: index, delta: delta[field], partial: message });
        }
      } else if (event.type === 'content_block_stop') {
        if (response.json.has(event.index)) {
          const text = response.json.get(event.index);
          response.message.content[event.index].input = text.trim() ? JSON.parse(text) : {};
          response.json.delete(event.index);
        }
        if (indices.has(event.index)) {
          const index = indices.get(event.index), block = message.content[index];
          stream.push({ type: block.type === 'text' ? 'text_end' : 'thinking_end', contentIndex: index, content: block.text ?? block.thinking, partial: message });
        }
      } else if (event.type === 'message_delta') {
        Object.assign(response.message, event.delta);
        Object.assign(response.message.usage, event.usage);
      } else if (event.type === 'message_stop') response.complete = true;
    }

    function finish() {
      const native = response.message;
      const names = new Set(request.inventory.map(tool => tool.name));
      message.content = native.content.map(block => {
        if (block.type === 'text') return { type: 'text', text: block.text };
        if (block.type === 'thinking') return { type: 'thinking', thinking: block.thinking, thinkingSignature: block.signature };
        if (block.type === 'redacted_thinking') return { type: 'thinking', thinking: '', redacted: true, thinkingSignature: block.data };
        if (block.type === 'tool_use' && names.has(block.name)) {
          return { type: 'toolCall', id: block.id, name: block.name, arguments: block.input ?? {} };
        }
        throw new Error('Claude returned a tool or block outside this conversation.');
      });
      for (const [index, block] of message.content.entries()) if (block.type === 'toolCall') {
        stream.push({ type: 'toolcall_start', contentIndex: index, partial: message });
        stream.push({ type: 'toolcall_end', contentIndex: index, toolCall: block, partial: message });
      }
      const usage = native.usage ?? {};
      message.usage.input = usage.input_tokens ?? 0; message.usage.output = usage.output_tokens ?? 0;
      message.usage.cacheRead = usage.cache_read_input_tokens ?? 0; message.usage.cacheWrite = usage.cache_creation_input_tokens ?? 0;
      message.usage.totalTokens = message.usage.input + message.usage.output + message.usage.cacheRead + message.usage.cacheWrite;
      message.responseId = native.id;
      message.rawStopReason = native.stop_reason;
      message.stopReason = message.content.some(block => block.type === 'toolCall') ? 'toolUse'
        : ['max_tokens', 'model_context_window_exceeded'].includes(native.stop_reason) ? 'length' : 'stop';
    }
  }
}
