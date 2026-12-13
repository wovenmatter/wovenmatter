import { randomUUID } from 'node:crypto';
import { readFile, realpath, stat } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';
import { BACKGROUND_CONTEXT } from '@earendil-works/chord/context';
import { CodemodeSandbox } from '@earendil-works/pi-codemode';
import { AgentDoc, AssistantEntry, ConversationIdle, Harness, UsageDoc, createRegistry, defineExtension, section } from '@earendil-works/pi-durable';
import { NodeExecutionEnv } from '@earendil-works/pi-durable/env/node';
import { CODEMODE_TOOL_NAME, createCodemodeExtension } from '@earendil-works/pi-durable/codemode';
import { createNodePhotonImages } from '@earendil-works/pi-durable/images/node';
import { SqliteStorage } from '@earendil-works/pi-durable/storage/sqlite';
import { openNodeSqliteDatabase } from '@earendil-works/pi-durable/storage/sqlite/node';
import { createCodingTools } from '@earendil-works/pi-durable/tools';
import { claudeProvider } from './claude.mjs';
import { AgentError, humanMessage } from './rpc.mjs';
import { availableModels, catalog, defaultThinkingLevel, localLimitError, modelReference, offeredModels, refreshCatalogs, thinkingLevels } from './models.mjs';
import { Projection } from './projection.mjs';
import { speedNames, standard } from './speed.mjs';
import { Subagents, Workflow, connectMcp, createSearch } from './tools.mjs';
import { countingSummaries, createUsageTable, saveSummaryUsage } from './usage.mjs';

const context = BACKGROUND_CONTEXT;
export const SESSION_NOT_FOUND = -32002;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Every session keeps the SDK's stock SQLite tables in the one shared file, under
// its own table prefix: the SDK allows only one writer per storage, and each
// session runs in its own process.
const tablePrefix = sessionId => `s${sessionId.replaceAll('-', '').toLowerCase()}_`;
export const databasePath = dataDirectory => join(dataDirectory, 'pi-durable.sqlite');

function sessionExists(path, sessionId) {
  let database;
  try { database = new DatabaseSync(path, { readOnly: true }); }
  catch { return false; }
  try { return Boolean(database.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?").get(`${tablePrefix(sessionId)}conversations`)); }
  finally { database.close(); }
}

async function directory(value) {
  if (typeof value !== 'string' || !value.startsWith('/')) throw new AgentError('Give the session an absolute working directory.', -32602);
  try {
    const path = await realpath(value);
    if ((await stat(path)).isDirectory()) return path;
  } catch {}
  throw new AgentError(`The working directory ${value} is unavailable.`, -32602);
}

// AGENTS.md (or CLAUDE.md) from the working directory up to the file system root.
async function projectInstructions(cwd) {
  const found = [];
  for (let path = cwd; ; path = dirname(path)) {
    for (const name of ['AGENTS.md', 'CLAUDE.md']) {
      const text = await readFile(join(path, name), 'utf8').catch(() => undefined);
      if (text?.trim()) { found.unshift(text.trim()); break; }
    }
    if (dirname(path) === path) return found.join('\n\n');
  }
}

function promptContent(blocks = []) {
  const content = [];
  for (const block of blocks) {
    if (block.type === 'text') content.push({ type: 'text', text: block.text });
    else if (block.type === 'image' && block.data) content.push({ type: 'image', data: block.data, mimeType: block.mimeType });
    else if (block.type === 'resource' && typeof block.resource?.text === 'string') content.push({ type: 'text', text: `<file uri="${block.resource.uri}">\n${block.resource.text}\n</file>` });
    else if (block.type === 'resource_link') {
      const path = block.uri?.startsWith('file:') ? fileURLToPath(block.uri) : block.uri;
      content.push({ type: 'text', text: `Attached file: ${path}` });
    }
  }
  if (!content.length) throw new AgentError('The prompt is empty.', -32602);
  return content;
}

// Code mode, as Settings sets it: `on` offers the model the `codemode` tool beside the others, `only` offers it
// nothing else (its scripts call every other tool), and `off` leaves code mode out, its prompt section too.
export const codeModes = ['on', 'only', 'off'];
// A model running at a million tokens (`applyContextWindows`).
const wholeWindow = 1000000;
const wholeWindowReserve = 33000;
const codeModeOf = settings => codeModes.includes(settings?.codeMode) ? settings.codeMode : 'on';
// The estimated tokens the `codemode` section may spend declaring the tools the model is not itself offered: enough
// for every Woven tool and the built-in ones, so with code mode alone a script never has to search for one.
export const codemodeInlineBudget = 24000;

// How scripts reach the MCP tools, added to the prompt while code mode is selected.
function codemodeGuide(input, codemode, mcp) {
  if (!input.agent.extensions.some(extension => extension.name === codemode.name)) return undefined;
  const example = mcp.extensions.flatMap(extension => extension.tools ?? []).find(tool => tool.name.endsWith('__list_sessions'))
    ?? mcp.extensions.flatMap(extension => extension.tools ?? [])[0];
  if (!example) return undefined;
  return [
    `Scripts call these tools as \`tools.<identifier>\`, for example \`await tools.${example.name}({})\`; each keeps its normal permissions.`,
    'Such a tool resolves to its value as the codemode section says: each Woven tool to a JSON object. Everything listed has its own id as `id`; any other id is named as the argument that takes it (`sessionID`, `artifactID`). Pass ids straight back as arguments. One that returned images (a screenshot from `preview_html`, `browser`, `computer` or `simulator`) has them as `images`: show one with `image(result.images[0])`. A tool rejects with its error text when it fails, and one rejected call fails a whole `Promise.all` unless each call is caught.',
    'A visual reply that `render_html` publishes from a script is shown in the chat as from a direct call.',
    'To show or check a large page, write it to an HTML file with your own tools and give `render_html` or `preview_html` its absolute `path` instead of `html`, rather than writing the page into the script.',
  ].join(' ');
}

const usageTotals = state => {
  const total = { inputTokens: 0, outputTokens: 0, cachedReadTokens: 0, cachedWriteTokens: 0 };
  for (const usage of [...Object.values(state?.models ?? {}), ...Object.values(state?.tools ?? {})]) {
    total.inputTokens += usage.input ?? 0; total.outputTokens += usage.output ?? 0;
    total.cachedReadTokens += usage.cacheRead ?? 0; total.cachedWriteTokens += usage.cacheWrite ?? 0;
  }
  return total;
};

// `models` with each streamed request at the speed `speed()` gives, where its model offers it.
export function atSpeed(models, speeds, speed) {
  return new Proxy(models, {
    get(target, key) {
      const value = Reflect.get(target, key, target);
      if (key !== 'streamSimple' || typeof value !== 'function') return typeof value === 'function' ? value.bind(target) : value;
      return (model, input, options) => value.call(target, model, input, speeds.apply(model, speed(), options));
    },
  });
}

export class Session {
  // `readSettings` asks the server for this machine's Pi Durable settings again; each prompt does, so changes to code
  // mode and local model limits apply from the next turn.
  static async open({ models, settings = {}, readSettings = async () => settings, dataDirectory, sessionId, cwd, mcpServers, systemPrompt, configOptions, notify, create }) {
    const path = databasePath(dataDirectory);
    if (!create && (!uuid.test(sessionId ?? '') || !sessionExists(path, sessionId))) throw new AgentError('There is no Pi Durable session with that ID.', SESSION_NOT_FOUND);
    const root = await directory(cwd);
    const session = new Session(models, settings, readSettings, sessionId, root, notify);
    await session.start(path, mcpServers ?? [], systemPrompt, configOptions);
    return session;
  }
  constructor(models, settings, readSettings, sessionId, cwd, notify) {
    this.models = models; this.settings = settings; this.readSettings = readSettings; this.sessionId = sessionId; this.cwd = cwd;
    this.send = update => notify('session/update', { sessionId, update });
    this.busy = false;
    this.speed = standard;
  }
  async start(path, mcpServers, systemPrompt, configOptions = []) {
    this.mcp = await connectMcp(mcpServers, this.cwd);
    const instructions = await projectInstructions(this.cwd);
    const registry = createRegistry();
    registry.install(createCodingTools({ images: await createNodePhotonImages() }));
    registry.install(Workflow);
    registry.install(createSearch(this.models.credentials, this.settings.searchProvider));
    registry.install(Subagents);
    for (const extension of this.mcp.extensions) registry.install(extension);
    // One sandbox for the session's scripts. A script has no deadline unless it sets `timeout_ms` itself, so one
    // waiting on a person or a long tool is not cut off.
    this.sandbox = new CodemodeSandbox({ memoryLimitBytes: 256 * 1024 * 1024 });
    this.codemode = createCodemodeExtension({ sandbox: this.sandbox, inlineBudget: codemodeInlineBudget });
    registry.install(this.codemode);
    registry.install(defineExtension({ name: 'woven-context', sections: [
      section('environment', () => `Working directory: ${this.cwd}`, { tag: false }),
      section('woven', () => [systemPrompt, ...this.mcp.instructions].filter(Boolean).join('\n\n') || undefined, { tag: false }),
      section('woven-codemode', input => codemodeGuide(input, this.codemode, this.mcp), { tag: false }),
      section('project', () => instructions || undefined, { tag: false }),
    ] }));
    const database = await openNodeSqliteDatabase(path);
    this.storage = await SqliteStorage.open(database, { prefix: tablePrefix(this.sessionId) });
    try {
      await this.begin(database, registry, configOptions);
    } catch (error) {
      // A session that could not start leaves its store closed.
      await this.harness?.close(context).catch(() => {});
      await this.storage.close().catch(() => {});
      throw error;
    }
  }
  async begin(database, registry, configOptions) {
    // Each compaction summary's usage is saved with its time once it returns.
    const counted = await createUsageTable(database)
      ? countingSummaries(this.models.runtime, reply => saveSummaryUsage(database, this.sessionId, reply))
      : this.models.runtime;
    // Every request of the chat runs at its speed; compaction summaries at the standard one.
    const models = atSpeed(counted, this.models.speeds, () => this.speed);
    this.harness = await Harness.open(this.storage, {
      models, registry,
      env: target => new NodeExecutionEnv({ cwd: target.cwd ?? this.cwd }),
      // A person often takes longer than Pi's default five minutes between messages, so the
      // conversation stays cached for Pi's long lifetime: an hour on Anthropic, a day on OpenAI.
      settings: { toolExecution: 'parallel', compaction: { enabled: true }, stream: { cacheRetention: 'long' } },
    }, context);
    this.conversation = await this.harness.root(context, { agent: { cwd: this.cwd } });
    const agent = await this.harness.snapshot(AgentDoc, this.conversation.id, context);
    if (agent?.cwd && agent.cwd !== this.cwd) await this.conversation.configure({ cwd: this.cwd }, context);
    await this.applyCodeMode(codeModeOf(this.settings));
    await this.applyContextWindows(this.settings);
    this.projection = new Projection(this.send);
    this.projection.attach(await this.conversation.watch(context));
    // A discovery process lives only until the server has read its options.
    if (process.env.WOVEN_PI_DISCOVERY === '1') {
      this.harness.resume();
      await Promise.all([catalog(this.models, { refresh: true }), this.models.speeds.refresh()]);
      return;
    }
    // Work left unfinished can make a request as soon as scheduling resumes.
    // Apply the chat's choices first, leaving each unavailable option alone.
    await this.ensureModel();
    await this.models.speeds.ready(await this.currentModel());
    for (const { configId, value } of configOptions) {
      try { await this.applyOption(configId, value); } catch (error) {
        if (!(error instanceof AgentError && error.code === -32602)) throw error;
      }
    }
    this.harness.resume();
    void Promise.all([refreshCatalogs(this.models), this.models.speeds.refresh()]).then(async changed => {
      if (!changed.some(Boolean)) return;
      // A speed the account's catalog no longer offers the model goes back to the standard one.
      if (!this.models.speeds.offered(await this.currentModel()).includes(this.speed)) this.speed = standard;
      await this.send({ sessionUpdate: 'config_option_update', configOptions: await this.configOptions() });
    }).catch(() => {});
  }
  // The conversation's code mode, from what its agent selects.
  codeModeIn(agent) {
    if (!Array.isArray(agent?.extensions) && agent?.extensions?.remove?.includes(this.codemode.name)) return 'off';
    return Array.isArray(agent?.modelTools) && agent.modelTools.length === 1 && agent.modelTools[0] === CODEMODE_TOOL_NAME ? 'only' : 'on';
  }
  async applyCodeMode(mode) {
    if (this.codeModeIn(await this.agentState()) === mode) return;
    const tool = this.codemode.tools.find(item => item.name === CODEMODE_TOOL_NAME);
    await this.conversation.configure({ extensions: mode === 'off' ? { remove: [this.codemode] } : null, modelTools: mode === 'only' ? [tool] : null }, context);
  }
  // The context windows chosen in the settings. Claude Code refuses a request within about 23,000 tokens
  // of a model's whole million, sooner than Pi Durable's usual reserve would compact: a model running at
  // the million keeps more room free.
  async applyContextWindows(settings) {
    this.models.claude?.setContextWindows(settings?.contextWindows);
    const whole = this.models.runtime.getModels(claudeProvider).filter(model => model.contextWindow >= wholeWindow);
    const compaction = whole.length ? { modelOverrides: Object.fromEntries(whole.map(model => [`${model.provider}/${model.id}`, { reserveTokens: wholeWindowReserve }])) } : undefined;
    const { compaction: current } = await this.agentState();
    if (JSON.stringify(current ?? null) !== JSON.stringify(compaction ?? null)) await this.conversation.configure({ compaction: compaction ?? null }, context);
  }
  async agentState() { return await this.harness.snapshot(AgentDoc, this.conversation.id, context) ?? {}; }
  async currentModel() {
    const { model } = await this.agentState();
    return model ? this.models.runtime.getModel(model.provider, model.modelId) : undefined;
  }
  async offered() { return offeredModels(await availableModels(this.models), this.settings); }
  // A new conversation starts on the settings' default model, else the first offered, at that model's default
  // thinking level. A conversation whose level its model does not offer goes to the model's default: one with
  // none chosen yet, or whose model server stopped offering its level. So the level shown is the one sent.
  async ensureModel() {
    const current = await this.currentModel();
    if (current) {
      const level = defaultThinkingLevel(current);
      if (level && !thinkingLevels(current).includes((await this.agentState()).thinkingLevel)) await this.conversation.configure({ thinkingLevel: level }, context);
      return;
    }
    const [model] = await this.offered();
    if (model) await this.conversation.configure({ model: { provider: model.provider, modelId: model.id }, thinkingLevel: defaultThinkingLevel(model) }, context);
  }
  async configOptions() {
    await this.ensureModel();
    const available = await this.offered();
    const current = await this.currentModel();
    const { thinkingLevel } = await this.agentState();
    const options = available.map(model => ({ value: modelReference(model), name: model.name, description: localLimitError(model) ?? this.models.runtime.getProvider(model.provider)?.name }));
    if (current && !options.some(option => option.value === modelReference(current))) options.unshift({ value: modelReference(current), name: current.name });
    const levels = thinkingLevels(current);
    // A model server's own default level says so.
    const serverDefault = current?.defaultThinkingLevel;
    const level = value => {
      const name = value[0].toUpperCase() + value.slice(1);
      return value === serverDefault ? { value, name: `${name} (default)`, description: "The model server's default" } : { value, name };
    };
    const speeds = this.models.speeds.offered(current);
    return [
      { id: 'model', name: 'Model', category: 'model', type: 'select', currentValue: current ? modelReference(current) : null, options },
      ...(levels.length > 1 ? [{ id: 'thinking', name: 'Thinking', category: 'thought_level', type: 'select', currentValue: levels.includes(thinkingLevel) ? thinkingLevel : levels[0],
        options: levels.map(level) }] : []),
      // The speed is the chat's while its process runs; Woven gives it again when the chat opens.
      ...(speeds.length > 1 ? [{ id: 'speed', name: 'Speed', category: 'speed', type: 'select', currentValue: speeds.includes(this.speed) ? this.speed : standard,
        options: speeds.map(value => ({ value, name: speedNames[value] })) }] : []),
    ];
  }
  async setConfigOption(configId, value) {
    await this.applyOption(configId, value);
    return this.configOptions();
  }
  async applyOption(configId, value) {
    // Also during a turn: pi-durable applies a change from the turn's next model request.
    if (configId === 'model') {
      const slash = String(value).indexOf('/');
      const model = slash > 0 ? this.models.runtime.getModel(value.slice(0, slash), value.slice(slash + 1)) : undefined;
      if (!model) throw new AgentError('That model is not available.', -32602);
      const current = await this.currentModel();
      if (current && modelReference(current) === value) return;
      // A level the person chose carries over when the new model offers it. Otherwise, including when the level
      // was only the last model's default, the new model starts on its own default.
      const { thinkingLevel } = await this.agentState();
      const chosen = thinkingLevels(model).includes(thinkingLevel) && thinkingLevel !== defaultThinkingLevel(current);
      await this.conversation.configure({ model: { provider: model.provider, modelId: model.id }, thinkingLevel: chosen ? thinkingLevel : defaultThinkingLevel(model) ?? null }, context);
      // The account's tiers, read when a ChatGPT model is first chosen, so the options it answers with offer its
      // speeds. A speed carries over to a model that offers it, as the harnesses carry theirs.
      await this.models.speeds.ready(model);
      if (!this.models.speeds.offered(model).includes(this.speed)) this.speed = standard;
    } else if (configId === 'thinking') {
      if (!thinkingLevels(await this.currentModel()).includes(value)) throw new AgentError('That thinking level is not available for this model.', -32602);
      if ((await this.agentState()).thinkingLevel !== value) await this.conversation.configure({ thinkingLevel: value }, context);
    } else if (configId === 'speed') {
      if (!this.models.speeds.offered(await this.currentModel()).includes(value)) throw new AgentError('That speed is not available for this model.', -32602);
      this.speed = value;
    } else throw new AgentError('Unknown option.', -32602);
  }
  async idleForUpdate() {
    const live = await this.harness.inspect(context);
    return !this.busy && !live.tasks.length && !live.submissions.length;
  }

  async prompt(blocks) {
    if (this.busy) throw new AgentError('This session is already answering. Wait or cancel it first.');
    this.busy = true;
    try {
      const content = promptContent(blocks);
      const settings = await this.readSettings().catch(() => undefined);
      const selected = (await this.agentState()).model;
      if (selected?.provider.startsWith('local-server-')) {
        if (!settings) throw new AgentError('Could not read the local model limits. Try again.');
        if (!this.models.runtime.getModel(selected.provider, selected.modelId)) {
          throw new AgentError('That local model is no longer available. Check the server in Settings or choose another model.');
        }
      }
      if (settings) await this.applyCodeMode(codeModeOf(settings));
      await this.ensureModel();
      if (settings) await this.applyContextWindows(settings);
      const model = await this.currentModel();
      if (!model) throw new AgentError('No model is available. Sign in to a provider or add an API key in Settings.');
      const error = localLimitError(model);
      if (error) throw new AgentError(error);
      const before = usageTotals(await this.harness.snapshot(UsageDoc, this.conversation.id, context));
      const submission = await this.conversation.submit({ type: 'input', content, requestId: randomUUID(), whenBusy: 'reject' }, context);
      const settled = await submission.wait(context);
      if (settled.status === 'done') await this.projection.through(settled.answer);
      else await this.projection.through(-1, 0);
      const after = usageTotals(await this.harness.snapshot(UsageDoc, this.conversation.id, context));
      const usage = Object.fromEntries(Object.entries(after).map(([key, value]) => [key, value - before[key]]));
      if (settled.status === 'done') {
        const answer = (await this.conversation.commit(tx => tx.entry(AssistantEntry, settled.answer), context))?.model?.[0];
        const stopReason = answer?.stopReason === 'length' ? 'max_tokens' : answer?.rawStopReason === 'refusal' ? 'refusal' : 'end_turn';
        return { stopReason, usage, _meta: { model: answer ? `${answer.provider}/${answer.model}` : modelReference(await this.currentModel()) } };
      }
      if (settled.reason === 'aborted') return { stopReason: 'cancelled', usage, _meta: { model: modelReference(await this.currentModel()) } };
      const detail = typeof settled.detail === 'string' ? settled.detail : settled.detail?.message;
      throw new AgentError(humanMessage(detail ?? `The model did not answer (${settled.reason}).`));
    } finally { this.busy = false; }
  }
  // ACP's `_session/steering`: the message joins the run working on the prompt, after its
  // current tool round, and that prompt answers once for both. With no run working it takes
  // nothing and says so, the way the extension's `promptRequired` does.
  async steer(blocks) {
    const content = promptContent(blocks);
    if (!this.busy) return { outcome: 'promptRequired', reason: 'noRunningTurn' };
    try {
      await this.conversation.submit({ type: 'input', content, requestId: randomUUID(), whenBusy: 'steer', whenIdle: 'reject' }, context);
    } catch (error) {
      if (error instanceof ConversationIdle) return { outcome: 'promptRequired', reason: 'noRunningTurn' };
      throw error;
    }
    return { outcome: 'injected' };
  }
  async cancel() { await this.conversation.abort(context); }
  async close() {
    // The sandbox first: a script it was running resumes in the next process.
    await this.sandbox?.close().catch(() => {});
    await this.harness?.close(context).catch(() => {});
    await this.mcp?.close();
  }
}
