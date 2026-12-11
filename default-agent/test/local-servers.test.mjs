import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { ServerCredentials } from '../src/credentials.mjs';
import { createModels, probeLocalServer, registerLocalServers, reportedContextWindow, unknownContextWindow } from '../src/models.mjs';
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
  assert.deepEqual(await probeLocalServer(idsOnly.url, idsOnly.key), { url: idsOnly.url, models: ['magnitude'], contextWindows: {}, names: {} });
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
