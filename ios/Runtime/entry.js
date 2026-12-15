// Install JavaScriptCore's host primitives before SDK module initialization.
import './platform.js';
import { forwardInferenceStream } from './inference-stream.js';
import { Turns } from './turns.js';
import { Projection } from '../../default-agent/src/projection.mjs';
import { BACKGROUND_CONTEXT as context } from '@earendil-works/chord/context';
import { AssistantEntry, ConversationIdle, Harness, createRegistry, defineExtension, defineTool } from '@earendil-works/pi-durable';
import { SqliteStorage } from '@earendil-works/pi-durable/storage/sqlite';
import { countingSummaries, createUsageTable, saveSummaryUsage } from '../../default-agent/src/usage.mjs';
import { HostDatabase } from './sqlite.js';
import { createModels, createProvider } from '@earendil-works/pi-ai/models';
import { AssistantMessageEventStream } from '@earendil-works/pi-ai/utils/event-stream';

// One conversation per JavaScript context. Everything the host sees goes out as one ordered
// stream of plain events (`__wmEvent`). The conversation is kept as a machine's Pi Durable keeps
// it: the SDK's stock SQLite tables under the conversation's own prefix in the device's
// `pi-durable.sqlite`, with each compaction summary's usage in `woven_usage`
// (default-agent's usage.mjs), where the host counts its usage.
let configuration, harness, root, models, turns, projection, storage;
let turn;
let nextCall = 0;
const calls = new Map();
const emit = event => globalThis.__wmEvent(JSON.stringify(event));
// default-agent's `humanMessage` (rpc.mjs), whose module needs Node's readline: the first line, bounded.
const humanMessage = error => (String(error?.message ?? error ?? '').split('\n').find(line => line.trim()) ?? '').trim().slice(0, 500) || 'Pi Durable could not complete this request.';

function hostCall(kind, value, signal, onEvent) {
  const id = String(++nextCall);
  return new Promise((resolve, reject) => {
    const abort = () => {
      calls.delete(id); globalThis.__wmCancel(id);
      reject(signal.reason ?? new DOMException('The operation was aborted', 'AbortError'));
    };
    if (signal?.aborted) { abort(); return; }
    calls.set(id, { resolve, reject, onEvent, cleanup: () => signal?.removeEventListener('abort', abort) });
    signal?.addEventListener('abort', abort, { once: true });
    globalThis.__wmAsync(kind, id, JSON.stringify(value));
  });
}
globalThis.__wmComplete = (id, json) => {
  const pending = calls.get(id); if (!pending) return;
  calls.delete(id); pending.cleanup();
  const result = JSON.parse(json);
  if (result.ok) pending.resolve(result.value); else pending.reject(new Error(result.error));
};
globalThis.__wmStreamEvent = (id, json) => calls.get(id)?.onEvent?.(JSON.parse(json));

// The model's provider streams through the native inference closure. Credentials never enter
// the JavaScript heap, the transcript or the conversation directory.
function installModel(model) {
  const stream = (model, transcript, options = {}) => {
    const output = new AssistantMessageEventStream();
    const { signal, ...serializable } = options;
    delete serializable.apiKey; delete serializable.auth;
    void forwardInferenceStream(output, model, signal, onEvent => hostCall('inference', { model, context: transcript, options: serializable,
      scope: { conversationID: `${configuration.conversationID}:${options.sessionId ?? 'root'}`, externalConversationID: configuration.conversationID } }, signal, onEvent));
    return output;
  };
  models.setProvider(createProvider({ id: model.provider, models: [model],
    auth: { apiKey: { name: 'Native credentials', resolve: async () => ({ auth: { apiKey: 'native-managed' } }) } }, api: { stream, streamSimple: stream } }));
  return { provider: model.provider, modelId: model.id };
}

function tool(descriptor) {
  return defineTool({
    name: descriptor.name, description: descriptor.description, parameters: descriptor.parameters,
    ...(descriptor.replaySafe ? { replay: 'safe' } : {}),
    execute: async (args, api, toolContext) => {
      if (descriptor.question) {
        const answer = await hostCall('question', { id: api.callId, question: String(args.question ?? '') }, toolContext.abortSignal);
        return { output: [{ type: 'text', text: answer ?? 'The person declined to answer.' }], isError: answer == null };
      }
      const result = await hostCall('tool', { name: descriptor.name, arguments: args, callID: api.callId }, toolContext.abortSignal);
      return { output: [{ type: 'text', text: result.output }], isError: result.isError };
    },
  });
}

// Ends the turn once its run has settled: whatever is still open is finished first.
async function settle(running, settled) {
  if (turn !== running) return;
  if (settled?.status === 'done') await projection.through(settled.answer); else await projection.through(-1, 0);
  if (turn !== running) return;
  let failure = running.failure ?? null;
  if (settled?.status === 'done') {
    const answer = (await root.commit(tx => tx.entry(AssistantEntry, settled.answer), context))?.model?.[0];
    if (answer?.stopReason === 'length') failure = 'The reply reached its length limit.';
    else if (answer?.rawStopReason === 'refusal') failure = 'The model declined to answer.';
  } else if (settled && settled.reason !== 'aborted') {
    const detail = typeof settled.detail === 'string' ? settled.detail : settled.detail?.message;
    failure = humanMessage(detail ?? `The model did not answer (${settled.reason}).`);
  }
  // A steer admitted at the boundary owns the rest of this turn. Let its
  // submit handler register that ownership before publishing the end.
  if (running.admission) await running.admission.catch(() => {});
  if (turn !== running) return;
  turn = undefined;
  turns.end(failure);
}

function track(running, waiting) {
  turn = running;
  waiting.then(settled => settle(running, settled), error => { running.failure = humanMessage(error); return settle(running); });
}

const methods = {
  async open(config) {
    if (harness) throw new Error('This conversation is already open.');
    configuration = config;
    models = createModels({ authContext: { env: async () => undefined, fileExists: async () => false } });
    configuration.model = installModel(JSON.parse(config.modelJSON));
    const registry = createRegistry();
    registry.install(defineExtension({ name: 'wovenmatter-ios', tools: config.tools.map(tool) }));
    const log = line => globalThis.__wmLog(String(line));
    const database = new HostDatabase(request => hostCall('sqlite', request));
    storage = await SqliteStorage.open(database, { prefix: config.prefix });
    // Each compaction summary's usage is saved with its time once it returns.
    const counted = await createUsageTable(database, log)
      ? countingSummaries(models, reply => saveSummaryUsage(database, config.conversationID, reply, { log })) : models;
    harness = await Harness.open(storage, { models: counted, registry,
      onReport: error => log(error?.message ?? error) }, context);
    root = await harness.root(context, { agent: { model: configuration.model } });
    // Model, thinking and instructions are this device's choice, applied before anything runs.
    await root.configure({ model: configuration.model, instructions: config.instructions, thinkingLevel: config.thinkingLevel }, context);
    turns = new Turns(emit);
    projection = turns.projection(Projection);
    // A run that a close or a relaunch cut short is not continued: the host has
    // already saved that turn as stopped, so it is settled as aborted here, before
    // anything is watched, and the next message starts a turn of its own.
    const before = await root.watch(context);
    const cutShort = Boolean(before.value.docs?.['pi.live']?.run);
    await before.stop();
    if (cutShort) await root.abort(context);
    projection.attach(await root.watch(context));
    harness.resume();
  },
  async send({ text }) {
    if (turn) throw new Error('A turn is already running. Steer it or interrupt it first.');
    const running = {};
    turns.user(text);
    try {
      const submission = await root.submit({ type: 'input', content: text, requestId: crypto.randomUUID(), whenBusy: 'reject' }, context);
      track(running, submission.wait(context));
    } catch (error) {
      turn = running; running.failure = humanMessage(error);
      await settle(running);
    }
  },
  // Hand mid-turn input directly to the SDK.
  async steer({ text }) {
    if (!turn) return false;
    const running = turn;
    let submission;
    try {
      running.admission = root.submit({ type: 'input', content: text, requestId: crypto.randomUUID(), whenBusy: 'steer', whenIdle: 'reject' }, context);
      submission = await running.admission;
    } catch (error) {
      if (error instanceof ConversationIdle) return false;
      throw error;
    }
    // The SDK can settle the original input and start a second run for a steer.
    // Only the latest accepted input can finish the visible turn.
    if (turn) {
      turns.user(text);
      track({}, submission.wait(context));
    }
    return true;
  },
  async interrupt() { if (turn) await root.abort(context); },
  async configure({ modelJSON, thinkingLevel }) {
    if (turn) throw new Error('Wait for the current response before changing the model or thinking.');
    const change = {};
    if (modelJSON !== undefined) change.model = configuration.model = installModel(JSON.parse(modelJSON));
    if (thinkingLevel !== undefined) change.thinkingLevel = thinkingLevel;
    await root.configure(change, context);
  },
  // Suspends pending work; the next open continues it.
  async close() {
    const running = turn; turn = undefined;
    if (running) turns.end('The conversation was closed during the turn.');
    await harness?.close(context); harness = undefined; root = undefined;
    await storage?.close().catch(() => {}); storage = undefined;
  },
};

globalThis.__wmDispatch = (id, method, json) => {
  Promise.resolve().then(() => {
    if (!Object.hasOwn(methods, method)) throw new Error('Unknown runtime operation');
    return methods[method](JSON.parse(json));
  }).then(value => globalThis.__wmReply(id, JSON.stringify({ ok: true, value: value ?? null })),
    error => globalThis.__wmReply(id, JSON.stringify({ ok: false, error: humanMessage(error) })));
};
