import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { ServerCredentials } from '../src/credentials.mjs';
import { createModels, defaultThinkingLevel, probeLocalServer, registerLocalServers, reportedContextWindow, reportedReasoning, thinkingLevels, unknownContextWindow } from '../src/models.mjs';
import { startAgent } from './fixtures/client.mjs';
import { startModelServer } from './fixtures/model-server.mjs';

const id = 'local-server-0190a000-0000-7000-8000-000000000001';

async function folders(t) {
  const root = await mkdtemp(join(tmpdir(), 'pi-durable-local-server-test-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  return { data: join(root, 'data'), cwd: root };
}

async function runtimeWith(t, servers) {
  const { data } = await folders(t);
  const credentials = new ServerCredentials({ fetch: async () => ({ credentials: { [id]: { type: 'apiKey', key: 'server-key' } } }), report: async () => {} });
  const { runtime } = await createModels({ dataDirectory: data, credentials });
  registerLocalServers(runtime, servers);
  return runtime;
}

test('background discovery updates reasoning and names with just a catalog read', async t => {
  const server = await startModelServer(t, { catalog: [{ id: 'local', name: 'Local model', reasoning: { supported_efforts: ['high'] } }] });
  const result = await probeLocalServer(server.url, server.key, { catalogOnly: true });
  assert.deepEqual(result.reasoning.local.efforts, ['high']);
  assert.equal(result.names.local, 'Local model');
  assert.deepEqual(server.requests, ['GET /v1/models']);
});

test("a connection check keeps each model's reported context window and display name, and none for a server that gives only ids", async t => {
  // Entries as vLLM, Magnitude, llama.cpp and OpenRouter give them, and one with only its id.
  const reporting = await startModelServer(t, { catalog: [
    { id: 'vllm-64k', object: 'model', owned_by: 'vllm', max_model_len: 65536 },
    { id: 'hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf', object: 'model', name: 'Qwen4 35B-A3B',
      context_length: 65536, top_provider: {}, supported_parameters: [] },
    { id: 'llama', object: 'model', owned_by: 'llamacpp', meta: { n_ctx: 32768, n_ctx_train: 262144 } },
    { id: 'routed', object: 'model', context_length: 1048576, top_provider: { context_length: 770000 } },
    { id: 'bare', object: 'model' },
    { id: 'named-as-id', object: 'model', name: 'named-as-id' },
    { id: 'blank-name', object: 'model', name: '   ' },
  ] });
  const probed = await probeLocalServer(reporting.url, reporting.key);
  assert.equal(probed.models.length, 7);
  assert.deepEqual(probed.contextWindows, { 'vllm-64k': 65536, 'hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf': 65536,
    llama: 32768, routed: 770000 });
  // Magnitude's display name is kept for showing; a name that only repeats the id, or is blank, is not.
  assert.deepEqual(probed.names, { 'hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf': 'Qwen4 35B-A3B' });

  const idsOnly = await startModelServer(t, { catalog: [{ id: 'magnitude', object: 'model', owned_by: 'local' }] });
  assert.deepEqual(await probeLocalServer(idsOnly.url, idsOnly.key), { url: idsOnly.url, models: ['magnitude'], contextWindows: {}, names: {}, reasoning: {} });
});

test('only a whole, positive number of tokens counts as a reported context window', () => {
  for (const value of [0, -1, 1.5, '65536', null, 2 ** 31, Number.NaN, Infinity]) assert.equal(reportedContextWindow({ id: 'm', context_length: value }), undefined);
  assert.equal(reportedContextWindow({ id: 'm', context_window: 131072 }), 131072);
  // llama.cpp's training length is not the window the server serves, and an LM Studio maximum is not what it loaded.
  assert.equal(reportedContextWindow({ id: 'm', meta: { n_ctx_train: 131072 } }), undefined);
  assert.equal(reportedContextWindow({ id: 'm', max_context_length: 262144 }), undefined);
});

test("each model server model gets its own context window and name, its output limit unchanged, and a model with none gets the small default", async t => {
  const runtime = await runtimeWith(t, [{ id, url: 'http://127.0.0.1:1/v1', models: ['qwen-64k', 'large', 'bare', 'broken'],
    contextWindows: { 'qwen-64k': 65536, large: 1048576, broken: 0 }, names: { 'qwen-64k': 'Qwen 64K', broken: ' ' } }]);
  assert.equal(runtime.getModel(id, 'qwen-64k').name, 'Qwen 64K');
  assert.equal(runtime.getModel(id, 'broken').name, 'broken');
  const window = model => runtime.getModel(id, model).contextWindow;
  assert.equal(window('qwen-64k'), 65536);
  assert.equal(window('large'), 1048576);
  assert.equal(window('bare'), unknownContextWindow);
  assert.equal(window('broken'), unknownContextWindow);
  assert.equal(runtime.getModel(id, 'qwen-64k').maxTokens, 4096);

  // A server saved before context windows were known registers as it did.
  const saved = await runtimeWith(t, [{ id, url: 'http://127.0.0.1:1/v1', models: ['bare'] }]);
  assert.equal(saved.getModel(id, 'bare').contextWindow, unknownContextWindow);
});

// Three turns of about 12,000 tokens each. The third has enough history to compact. In a
// 65,536-token window it is under the blocking threshold, so it goes on while a summary is
// made in the background; in the small default window it waits for the summary.
async function turnsBeforeTheFirstSummary(t, contextWindows) {
  const { data, cwd } = await folders(t);
  const server = await startModelServer(t, { catalog: [{ id: 'model', object: 'model' }], summaryDelay: 1500 });
  const agent = startAgent(t, { data, cwd, credentials: { [id]: { type: 'apiKey', key: server.key } },
    settings: { defaultModel: `${id}/model`, localServers: [{ id, url: server.url, models: ['model'], contextWindows }] } });
  const { result: { sessionId } } = await agent.request('session/new', { cwd, mcpServers: [] });
  for (let turn = 1; turn <= 3; turn++) {
    const reply = await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: `${turn} `.repeat(24000) }] });
    assert.equal(reply.result?.stopReason, 'end_turn', JSON.stringify(reply));
  }
  for (let waited = 0; !server.events.includes('summary-end') && waited < 10000; waited += 50) await new Promise(resolve => setTimeout(resolve, 50));
  const end = server.events.indexOf('summary-end');
  assert.ok(end >= 0, `No summary was made: ${server.events.join(', ')}`);
  return server.events.slice(0, end).filter(event => event === 'turn').length;
}

test("a 65,536-token model server model compacts by its own window: its third turn does not wait for the summary", async t => {
  assert.equal(await turnsBeforeTheFirstSummary(t, { model: 65536 }), 3);
});

test('a model server that gives only ids compacts by the small default window: its third turn waits for the summary', async t => {
  assert.equal(await turnsBeforeTheFirstSummary(t, {}), 2);
});

// Magnitude's catalog entries, as its /models gives them: a top-level `reasoning` with non-contiguous efforts.
const qwen4 = 'hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf';
const flashNext = 'hf:magnitudedev/Qwen3.8-Flash-Next-GGUF/Q4_K_M/Qwen3.8-Flash-Next-Q4_K_M.gguf';
const magnitudeCatalog = [
  { id: qwen4, object: 'model', name: 'Qwen4 35B-A3B', context_length: 65536,
    reasoning: { supported_efforts: ['none', 'low', 'high', 'xhigh'], default_effort: 'high', default_enabled: true, mandatory: false } },
  { id: flashNext, object: 'model', name: 'Qwen3.8 Flash-Next', context_length: 65536,
    reasoning: { supported_efforts: ['none', 'low', 'medium', 'xhigh'], default_effort: 'xhigh', default_enabled: true, mandatory: false } },
  { id: 'bare', object: 'model' },
];
const magnitudeReasoning = {
  [qwen4]: { efforts: ['none', 'low', 'high', 'xhigh'], defaultEffort: 'high', defaultEnabled: true, mandatory: false },
  [flashNext]: { efforts: ['none', 'low', 'medium', 'xhigh'], defaultEffort: 'xhigh', defaultEnabled: true, mandatory: false },
};

test("a connection check keeps each model's reported reasoning, and none for a model that reports none", async t => {
  const server = await startModelServer(t, { catalog: magnitudeCatalog });
  const probed = await probeLocalServer(server.url, server.key);
  assert.deepEqual(probed.models, [qwen4, flashNext, 'bare']);
  assert.deepEqual(probed.reasoning, magnitudeReasoning);
});

test('only named efforts count as reported reasoning, with a default that is one of them', () => {
  for (const reasoning of [undefined, null, true, 'high', {}, { supported_efforts: [] }, { supported_efforts: 'high' }, { supported_efforts: [1, null, '', 'has space', 'x'.repeat(33)] }]) {
    assert.equal(reportedReasoning({ id: 'm', reasoning }), undefined, JSON.stringify(reasoning));
  }
  assert.deepEqual(reportedReasoning({ id: 'm', reasoning: { supported_efforts: ['low', 'low', 'auto', 7], default_effort: 'medium', default_enabled: 'yes', mandatory: 1 } }),
    { efforts: ['low', 'auto'] });
});

test("each model server model offers exactly the levels its server reports, starting on the server's default", async t => {
  const runtime = await runtimeWith(t, [{ id, url: 'http://127.0.0.1:1/v1', models: [qwen4, flashNext, 'mandatory', 'unasked', 'unknown', 'bare'], reasoning: {
    ...magnitudeReasoning,
    mandatory: { efforts: ['none', 'low', 'high'], defaultEffort: 'none', mandatory: true },
    unasked: { efforts: ['none', 'medium', 'max'], defaultEffort: 'max', defaultEnabled: false },
    unknown: { efforts: ['auto', 'ultra'], defaultEffort: 'auto' },
  } }]);
  const model = name => runtime.getModel(id, name);
  // Non-contiguous levels: Off for `none`, and nothing the server did not list.
  assert.deepEqual(thinkingLevels(model(qwen4)), ['off', 'low', 'high', 'xhigh']);
  assert.equal(defaultThinkingLevel(model(qwen4)), 'high');
  assert.deepEqual(thinkingLevels(model(flashNext)), ['off', 'low', 'medium', 'xhigh']);
  assert.equal(defaultThinkingLevel(model(flashNext)), 'xhigh');
  // Reasoning a model cannot turn off offers no Off, whatever its efforts say.
  assert.deepEqual(thinkingLevels(model('mandatory')), ['low', 'high']);
  assert.equal(defaultThinkingLevel(model('mandatory')), 'low');
  // A model that does not reason unasked starts on Off.
  assert.deepEqual(thinkingLevels(model('unasked')), ['off', 'medium', 'max']);
  assert.equal(defaultThinkingLevel(model('unasked')), 'off');
  // Efforts Pi Durable has no level for leave the model as one without reasoning, like one that reports none.
  for (const name of ['unknown', 'bare']) {
    assert.equal(model(name).reasoning, false, name);
    assert.deepEqual(thinkingLevels(model(name)), ['off'], name);
    assert.equal(defaultThinkingLevel(model(name)), undefined, name);
  }

  // A server saved before reasoning was kept registers as it did.
  const saved = await runtimeWith(t, [{ id, url: 'http://127.0.0.1:1/v1', models: [qwen4], contextWindows: {} }]);
  assert.equal(saved.getModel(id, qwen4).reasoning, false);
});

const thinkingOption = reply => (reply.result?.configOptions ?? []).find(option => option.id === 'thinking');
const efforts = server => server.turns.map(body => body.reasoning?.effort ?? null);

test('the thinking selector follows the selected model server model, and each turn sends the level selected', async t => {
  const { data, cwd } = await folders(t);
  const server = await startModelServer(t, { catalog: magnitudeCatalog });
  const references = [qwen4, flashNext, 'bare'].map(model => `${id}/${model}`);
  const localServers = [{ id, url: server.url, models: [qwen4, flashNext, 'bare'], reasoning: magnitudeReasoning }];
  const agent = startAgent(t, { data, cwd, credentials: { [id]: { type: 'apiKey', key: server.key } },
    settings: { defaultModel: references[0], models: references, localServers } });
  const created = await agent.request('session/new', { cwd, mcpServers: [] });
  const { sessionId } = created.result;
  const prompt = async () => assert.equal((await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hi' }] })).result?.stopReason, 'end_turn');
  const set = (configId, value) => agent.request('session/set_config_option', { sessionId, configId, value });

  // The picker offers each model by its full id; a new chat starts on Qwen4 at its server's default.
  const picker = created.result.configOptions.find(option => option.id === 'model');
  assert.deepEqual(picker.options.map(option => option.value).sort(), [...references].sort());
  assert.equal(picker.currentValue, references[0]);
  assert.deepEqual(thinkingOption(created).options, [{ value: 'off', name: 'Off' }, { value: 'low', name: 'Low' },
    { value: 'high', name: 'High (default)', description: "The model server's default" }, { value: 'xhigh', name: 'Xhigh' }]);
  assert.equal(thinkingOption(created).currentValue, 'high');
  await prompt();

  // Switching models while on the default moves to the new model's default.
  let reply = await set('model', references[1]);
  assert.deepEqual(thinkingOption(reply).options.map(option => option.value), ['off', 'low', 'medium', 'xhigh']);
  assert.equal(thinkingOption(reply).currentValue, 'xhigh');
  await prompt();

  // A level the person chose carries over to a model that offers it.
  await set('thinking', 'low');
  reply = await set('model', references[0]);
  assert.equal(thinkingOption(reply).currentValue, 'low');
  await prompt();

  // Off is sent as `none`, not left to the server.
  reply = await set('thinking', 'off');
  assert.equal(thinkingOption(reply).currentValue, 'off');
  await prompt();

  // A level the model does not offer is refused, and the selection stays.
  reply = await set('thinking', 'medium');
  assert.match(reply.error?.message ?? '', /not available/);

  // A model without reasoning metadata offers no levels, keeps none, and its turns name no effort.
  await set('thinking', 'xhigh');
  reply = await set('model', references[2]);
  assert.equal(thinkingOption(reply), undefined);
  await prompt();

  // Back on Qwen4, with no level chosen for it, it starts on its default again.
  reply = await set('model', references[0]);
  assert.equal(thinkingOption(reply).currentValue, 'high');
  await prompt();

  assert.deepEqual(efforts(server), ['high', 'xhigh', 'low', 'none', null, 'high']);
  // Every turn names its model by the server's own id.
  assert.deepEqual(server.turns.map(body => body.model), [qwen4, flashNext, qwen4, qwen4, 'bare', qwen4]);
});

test('a reopened chat keeps the level chosen, and goes to the default when its model server no longer offers it', async t => {
  const { data, cwd } = await folders(t);
  const server = await startModelServer(t, { catalog: magnitudeCatalog });
  const reference = `${id}/${qwen4}`;
  const open = reasoning => startAgent(t, { data, cwd, credentials: { [id]: { type: 'apiKey', key: server.key } },
    settings: { defaultModel: reference, models: [reference], localServers: [{ id, url: server.url, models: [qwen4], reasoning }] } });

  // Saved before reasoning was reported: the chat had no level.
  let agent = open(undefined);
  const created = await agent.request('session/new', { cwd, mcpServers: [] });
  const { sessionId } = created.result;
  assert.equal(thinkingOption(created), undefined);
  await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hi' }] });
  await agent.stop();

  // Once its server reports reasoning, the chat it never chose a level for uses the server's default.
  agent = open(magnitudeReasoning);
  let loaded = await agent.request('session/load', { sessionId, cwd, mcpServers: [] });
  assert.equal(thinkingOption(loaded).currentValue, 'high');
  await agent.request('session/set_config_option', { sessionId, configId: 'thinking', value: 'low' });
  await agent.stop();

  // Its level is kept.
  agent = open(magnitudeReasoning);
  loaded = await agent.request('session/load', { sessionId, cwd, mcpServers: [] });
  assert.equal(thinkingOption(loaded).currentValue, 'low');
  await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hi' }] });
  await agent.stop();

  // The server stops offering it: the chat goes to the default, and sends that.
  agent = open({ [qwen4]: { efforts: ['none', 'high', 'xhigh'], defaultEffort: 'xhigh', defaultEnabled: true, mandatory: false } });
  loaded = await agent.request('session/load', { sessionId, cwd, mcpServers: [] });
  assert.equal(thinkingOption(loaded).currentValue, 'xhigh');
  await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hi' }] });

  assert.deepEqual(efforts(server), [null, 'low', 'xhigh']);
});
