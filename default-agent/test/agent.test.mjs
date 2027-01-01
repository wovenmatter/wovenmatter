import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { chmod, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { claudeExecutable, claudeModelName, claudeRequest, claudeStatus, claudeWindows, contextWindow, sdkQuery } from '../src/claude.mjs';
import { runs, updating, useClaude } from '../src/claude-use.mjs';
import { newestFirst } from '../src/models.mjs';
import { startAgent } from './fixtures/client.mjs';

async function folders(t) {
  const root = await mkdtemp(join(tmpdir(), 'pi-durable-test-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  return { data: join(root, 'data'), cwd: root };
}
// The synthetic provider's two models. A new chat takes its provider's newest.
const newest = 'synthetic/echo-2', older = 'synthetic/echo';
const text = (updates, kind = 'agent_message_chunk') => updates.filter(item => item.update.sessionUpdate === kind).map(item => item.update.content.text).join('');

test('a conversation survives a process restart', async t => {
  const { data, cwd } = await folders(t);
  const first = startAgent(t, { data, cwd });
  const { result: { sessionId } } = await first.request('session/new', { cwd, mcpServers: [] });
  assert.equal((await first.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'one' }] })).result.stopReason, 'end_turn');
  assert.equal((await first.request('woven/idle', { sessionId })).result, true);
  await first.stop();

  const second = startAgent(t, { data, cwd });
  const loaded = await second.request('session/load', { sessionId, cwd, mcpServers: [] });
  assert.equal(loaded.result.configOptions.find(option => option.id === 'model').currentValue, newest);
  await second.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'two' }] });
  assert.equal(text(second.updates), 'echo: two (turn 2)');
  await second.stop();
  assert.deepEqual(await readdir(data), ['pi-durable.sqlite']);
});

test('a recovered turn uses the model given on load before its first request', { timeout: 15000 }, async t => {
  const { data, cwd } = await folders(t);
  const first = startAgent(t, { data, cwd });
  const { result: { sessionId } } = await first.request('session/new', { cwd, mcpServers: [] });
  void first.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'work slowly and report model' }] });
  while (!first.updates.some(item => item.update.sessionUpdate === 'tool_call')) await new Promise(resolve => setTimeout(resolve, 10));
  await first.stop();

  const second = startAgent(t, { data, cwd });
  const loaded = await second.request('session/load', { sessionId, cwd, configOptions: [{ configId: 'model', value: older }] });
  assert.equal(loaded.result.configOptions.find(option => option.id === 'model').currentValue, older);
  while (!(await second.request('woven/idle', { sessionId })).result) await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal(text(second.updates), older.split('/')[1]);
});

test('loading an unknown session fails with -32002 and creates nothing', async t => {
  const { data, cwd } = await folders(t);
  const agent = startAgent(t, { data, cwd });
  const reply = await agent.request('session/load', { sessionId: '0190a000-0000-7000-8000-000000000000', cwd, mcpServers: [] });
  assert.equal(reply.error.code, -32002);
  await agent.stop();
  assert.equal(existsSync(join(data, 'pi-durable.sqlite')), false);
});

test('a prompt streams its answer, then reports how it stopped and what it used', async t => {
  const { data, cwd } = await folders(t);
  const agent = startAgent(t, { data, cwd });
  const { result: { sessionId } } = await agent.request('session/new', { cwd, mcpServers: [] });
  const reply = await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hello' }] });
  assert.equal(text(agent.updates), 'echo: hello (turn 1)');
  assert.deepEqual(reply.result, { stopReason: 'end_turn', usage: { inputTokens: 3, outputTokens: 2, cachedReadTokens: 1, cachedWriteTokens: 0 }, _meta: { model: newest } });
  await agent.stop();
});

test('credentials come from the server, an ended one is asked of it again rather than renewed, and none reach the disk', async t => {
  const { data, cwd } = await folders(t);
  // The synthetic provider fails a renewal; the server's current token is `test-key`.
  const expired = { type: 'oauth', access: 'expired-access', expires: Date.now() - 1000 };
  const current = { type: 'oauth', access: 'test-key', expires: Date.now() + 3600000 };
  const agent = startAgent(t, { data, cwd, credentials: asked => ({ synthetic: asked === 1 ? expired : current }) });
  const { result: { sessionId } } = await agent.request('session/new', { cwd, mcpServers: [] });
  const reply = await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hi' }] });
  assert.equal(reply.result.stopReason, 'end_turn');
  assert.ok(agent.credentialRequests >= 2);
  assert.equal(agent.notifications.some(message => message.method?.startsWith('woven/credentials')), false);
  await agent.stop();
  for (const name of await readdir(data, { recursive: true })) {
    const contents = await readFile(join(data, name)).catch(() => Buffer.alloc(0));
    for (const secret of ['expired-access', 'test-key']) assert.equal(contents.includes(secret), false, `${secret} in ${name}`);
  }
});

test('a subagent shows as a task tool call carrying its answer', async t => {
  const { data, cwd } = await folders(t);
  const agent = startAgent(t, { data, cwd });
  const { result: { sessionId } } = await agent.request('session/new', { cwd, mcpServers: [] });
  await agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'delegate this' }] });
  const call = agent.updates.find(item => item.update.sessionUpdate === 'tool_call')?.update;
  assert.equal(call.title, 'Count');
  assert.equal(call._meta.wovenKind, 'task');
  const done = agent.updates.find(item => item.update.sessionUpdate === 'tool_call_update' && item.update.status === 'completed')?.update;
  assert.equal(done.toolCallId, call.toolCallId);
  assert.equal(done.content[0].content.text, 'echo: child work (turn 1)');
  await agent.stop();
});

test('a message sent during a turn steers it, and the turn answers once', async t => {
  const { data, cwd } = await folders(t);
  const agent = startAgent(t, { data, cwd });
  const { result: { sessionId } } = await agent.request('session/new', { cwd, mcpServers: [] });
  const turn = agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'work slowly' }] });
  while (!agent.updates.some(item => item.update.sessionUpdate === 'tool_call')) await new Promise(resolve => setTimeout(resolve, 10));
  const steered = await agent.request('_session/steering', { sessionId, prompt: [{ type: 'text', text: 'and this' }] });
  assert.deepEqual(steered.result, { outcome: 'injected' });
  assert.equal((await turn).result.stopReason, 'end_turn');
  assert.equal(text(agent.updates), 'echo: and this (turn 2)');
  const idle = await agent.request('_session/steering', { sessionId, prompt: [{ type: 'text', text: 'late' }] });
  assert.equal(idle.result.outcome, 'promptRequired');
  await agent.stop();
});

test('a model chosen during a turn is taken at once, and the turn goes on with it', async t => {
  const { data, cwd } = await folders(t);
  const agent = startAgent(t, { data, cwd });
  const { result: { sessionId } } = await agent.request('session/new', { cwd, mcpServers: [] });
  const turn = agent.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'work slowly' }] });
  while (!agent.updates.some(item => item.update.sessionUpdate === 'tool_call')) await new Promise(resolve => setTimeout(resolve, 10));
  const changed = await agent.request('session/set_config_option', { sessionId, configId: 'model', value: older });
  assert.equal(changed.result.configOptions.find(option => option.id === 'model').currentValue, older);
  const reply = (await turn).result;
  assert.equal(reply.stopReason, 'end_turn');
  assert.equal(reply._meta.model, older);
  await agent.stop();
});

test('Claude runs the first executable claude on PATH, or says it is not installed', async t => {
  const { cwd } = await folders(t);
  const [none, plain, installed] = ['none', 'plain', 'installed'].map(name => join(cwd, name));
  for (const folder of [none, plain, installed]) await mkdir(folder);
  await writeFile(join(plain, 'claude'), '');
  await writeFile(join(installed, 'claude'), '#!/bin/sh\n');
  await chmod(join(installed, 'claude'), 0o755);
  assert.equal(claudeExecutable([none, plain, installed].join(delimiter)), join(installed, 'claude'));
  assert.throws(() => claudeExecutable([none, plain].join(delimiter)), { message: 'Claude Code is not installed on this machine.' });
});

test('a use of Claude Code shows while it lasts, and waits while a server here replaces it', async t => {
  const { cwd } = await folders(t);
  const folder = join(cwd, 'updates'), mark = join(folder, `claude.updating.${process.pid}.a`);
  const uses = async () => (await readdir(folder)).filter(name => name.startsWith(`claude.use.${process.pid}.`));
  const first = await useClaude({ folder }), second = await useClaude({ folder });
  assert.equal((await uses()).length, 2);
  first(); first();
  assert.equal((await uses()).length, 1);
  second();
  await writeFile(mark, '');
  process.env.WOVEN_CLI_UPDATES = folder;
  t.after(() => { delete process.env.WOVEN_CLI_UPDATES; });
  assert.deepEqual(await claudeStatus(), {});
  let end;
  const start = useClaude({ folder }).then(ended => { end = ended; });
  await new Promise(resolve => setTimeout(resolve, 400));
  assert.equal(end, undefined);
  // One that waits holds nothing the server would wait for.
  assert.deepEqual(await uses(), []);
  await rm(mark);
  await start;
  assert.equal((await uses()).length, 1);
  end();
  // A mark left by a server that is gone holds nothing.
  for (const gone of ['999999999', '-999999999']) await writeFile(join(folder, `claude.updating.${gone}.a`), '');
  (await useClaude({ folder }))();
  // One nobody can be told from holds.
  await writeFile(join(folder, 'claude.updating.someone'), '');
  assert.deepEqual(await claudeStatus(), {});
});

// A process group that is there until the test ends, and one process that is not.
function group(t) {
  const child = spawn('/bin/sleep', ['20'], { detached: true, stdio: 'ignore' });
  t.after(() => child.kill('SIGKILL'));
  return { id: child.pid, gone: spawnSync('/usr/bin/true').pid };
}

test('what has ended and only waits for its parent holds nothing, and what nobody can tell holds', async t => {
  const { cwd } = await folders(t);
  const { id } = group(t), proc = join(cwd, 'proc'), other = id + 1;
  // As Linux lists them: each process's state, group and number of threads.
  const list = async listed => {
    await rm(proc, { recursive: true, force: true });
    for (const [pid, state, of, threads] of [[1, 'S', 1, 1], ...listed]) {
      for (let thread = 0; thread < threads; thread++) await mkdir(join(proc, `${pid}/task/${pid + thread}`), { recursive: true });
      await writeFile(join(proc, `${pid}/stat`), `${pid} (a) S 1 (b) ${state} 1 ${of} 0 0`);
    }
  };
  for (const [listed, one, all] of [
    [[[id, 'Z', id, 1]], false, false],
    [[[id, 'Z', id, 1], [other, 'Z', id, 1], [id + 2, 'S', 7, 1]], false, false],
    [[[id, 'Z', id, 1], [other, 'S', id, 1]], false, true],
    // Its first thread has ended and others go on.
    [[[id, 'Z', id, 3]], true, true],
    [[[id, 'S', id, 1]], true, true],
    // It answers a signal and is not in the list.
    [[[other, 'Z', 7, 1]], true, true],
  ]) {
    await list(listed);
    assert.deepEqual([runs(id, proc), runs(-id, proc)], [one, all], JSON.stringify(listed));
  }
  // Where others' processes are hidden, and without any list.
  await list([[id, 'Z', id, 1]]);
  await rm(join(proc, '1'), { recursive: true });
  assert.ok(runs(-id, proc) && runs(-id, join(proc, 'missing')));
});

test('a server that dies as it hands an update to its updater never frees Claude Code', async t => {
  const { cwd } = await folders(t);
  const { id, gone } = group(t), folder = join(cwd, 'updates');
  await mkdir(folder);
  const dead = `claude.updating.${gone}.a`, looks = [[dead], [dead, `claude.updating.-${id}.a`]];
  // The updater's mark comes just after the first look.
  assert.equal(updating(folder, () => looks.length > 1 ? looks.shift() : looks[0]), true);
  assert.equal(updating(folder, () => [dead]), false);
  for (const holder of ['-2147483648', '2147483648', '-99999999999999999999', '0', '1', '-1', '', 'x']) {
    assert.equal(updating(folder, () => [`claude.updating.${holder}.a`]), true, holder);
  }
});

test('a request given up on while Claude Code is replaced stops waiting and starts nothing', { timeout: 10000 }, async t => {
  const { cwd } = await folders(t);
  const folder = join(cwd, 'updates'), mark = join(folder, `claude.updating.${process.pid}.a`), ran = join(cwd, 'ran');
  await mkdir(folder);
  await writeFile(mark, '');
  await writeFile(join(cwd, 'claude'), `#!/bin/sh\necho x >> '${ran}'\n`);
  await chmod(join(cwd, 'claude'), 0o755);
  const path = process.env.PATH;
  process.env.PATH = cwd + delimiter + path;
  process.env.WOVEN_CLI_UPDATES = folder;
  t.after(() => { delete process.env.WOVEN_CLI_UPDATES; process.env.PATH = path; });
  const query = signal => sdkQuery({ prompt: (async function* () {})(), options: { cwd, abortController: signal } });
  const waiting = new AbortController(), started = Date.now();
  setTimeout(() => waiting.abort(), 300);
  await assert.rejects(query(waiting), { name: 'AbortError' });
  assert.ok(Date.now() - started < 2000);
  // Nor does one begin that was given up on before, with nothing to wait for.
  await rm(mark);
  await assert.rejects(query(waiting), { name: 'AbortError' });
  assert.deepEqual(await readdir(folder), []);
  await assert.rejects(readFile(ran), { code: 'ENOENT' });
});

test("Claude's sign-in is what Claude Code reports: signed in, signed out, or no answer", async t => {
  const { cwd } = await folders(t);
  const path = process.env.PATH;
  t.after(() => { process.env.PATH = path; });
  const status = async script => {
    await writeFile(join(cwd, 'claude'), `#!/bin/sh\n${script}\n`);
    await chmod(join(cwd, 'claude'), 0o755);
    process.env.PATH = cwd;
    return claudeStatus();
  };
  assert.deepEqual(await status(`echo '{"loggedIn":true,"authMethod":"claude.ai","email":"person@example.com"}'`), { signedIn: true, account: 'person@example.com' });
  // Signed out, Claude Code exits 1 and still prints its status.
  assert.deepEqual(await status(`echo '{"loggedIn":false,"authMethod":"none"}'; exit 1`), { signedIn: false, account: undefined });
  assert.deepEqual(await status(`echo '{"loggedIn":true,"authMethod":"api_key"}'`), { signedIn: false, account: undefined, apiKey: true });
  assert.deepEqual(await status('echo starting; exit 2'), {});
  process.env.PATH = join(cwd, 'none');
  assert.deepEqual(await claudeStatus(), { signedIn: false, installed: false });
});

test('Claude sees each tool under the name Pi gives it, and calls come back under it', () => {
  const tool = (name) => ({ name, description: name, parameters: { type: 'object', properties: {} } });
  const messages = [
    { role: 'system', content: 'Use mcp__woven__list_sessions.', toolsAdded: [tool('mcp__woven__list_sessions'), tool('read'), tool('codemode')] },
    { role: 'user', content: 'Which chats?' },
    { role: 'assistant', api: 'claude-agent-sdk', model: 'sonnet', content: [{ type: 'toolCall', id: 'call_1', name: 'mcp__woven__list_sessions', arguments: {} }] },
    { role: 'toolResult', toolCallId: 'call_1', content: [{ type: 'text', text: '{"sessions":[]}' }] },
  ];
  const request = claudeRequest({ messages }, { id: 'sonnet' });
  assert.deepEqual(request.inventory.map(entry => entry.name), ['mcp__woven__list_sessions', 'read', 'codemode']);
  assert.equal(request.frames[1].message.content[0].name, 'mcp__woven__list_sessions');
});

test("Claude repeats a chat up to the last request's cache breakpoint, and keeps its prompt", () => {
  const messages = [
    { role: 'system', content: 'You are Pi.', sections: { memory: '<memory>\nnothing yet\n</memory>' } },
    { role: 'user', content: 'hi' },
  ];
  const sent = () => { const request = claudeRequest({ messages }, { id: 'sonnet' }); return { system: request.system, frames: JSON.stringify(request.frames.map(frame => frame.message)) }; };
  const mark = ',"cache_control":{"type":"ephemeral","ttl":"1h"}';
  const reply = content => ({ role: 'assistant', api: 'claude-agent-sdk', model: 'sonnet', content });
  // After tool results, the breakpoint is on a text that follows them.
  messages.push(reply([{ type: 'toolCall', id: 'toolu_1', name: 'read', arguments: {} }]),
    { role: 'toolResult', toolCallId: 'toolu_1', content: [{ type: 'text', text: 'a' }], isError: false });
  const first = sent();
  assert.ok(first.frames.endsWith(`"text":"<system-reminder>End of tool results.</system-reminder>"${mark}}]}]`));
  // Before a user's message, it is on the reply. New memory arrives as a later system message. In the
  // prompt, it would change the head of the request.
  messages.push(reply([{ type: 'text', text: 'Hello.' }]),
    { role: 'system', content: '', sections: { memory: '<memory>\nlikes tea\n</memory>' } }, { role: 'user', content: 'and now?' });
  const second = sent();
  assert.ok(second.frames.startsWith(first.frames.slice(0, first.frames.indexOf(mark))));
  assert.equal(second.frames.split(mark).length, 2);
  assert.ok(second.frames.includes(`"text":"Hello."${mark}}`));
  assert.match(second.frames, /likes tea.*and now\?/);
  assert.equal(second.system, first.system);
});

test('a Claude model runs at a window it offers, the million asked for as [1m] where it must be', () => {
  const opus = { value: 'opus', resolvedModel: 'claude-opus-5-5' }, older = { value: 'claude-opus-4-6' };
  assert.deepEqual(claudeWindows(opus).choices, [400000, 1000000]);
  assert.equal(contextWindow(opus), 400000);
  assert.equal(contextWindow(opus, 1000000), 1000000);
  assert.equal(contextWindow(opus, 123), 400000);
  assert.deepEqual(claudeWindows(older).choices, [200000, 1000000]);
  assert.equal(claudeModelName({ id: 'claude-opus-4-6', contextWindow: contextWindow(older) }), 'claude-opus-4-6');
  assert.equal(claudeModelName({ id: 'claude-opus-4-6', contextWindow: contextWindow(older, 1000000) }), 'claude-opus-4-6[1m]');
  assert.equal(claudeModelName({ id: 'opus', contextWindow: 1000000 }), 'opus');
});

test('the catalog lists each provider newest first, Default on top', () => {
  const listed = [['default', 'Default (recommended)'], ['claude-opus-4-5-20251101', 'Opus 4.5'], ['gpt-6', 'GPT-6'],
    ['opus', 'Opus 5.5'], ['claude-fable-5-2[1m]', 'Fable 5.2'], ['gpt-6.2-sol', 'GPT-6.2 Sol'], ['gpt-6.1', 'GPT-6.1']];
  assert.deepEqual(newestFirst(listed.map(([id, name]) => ({ id, name }))).map(model => model.id),
    ['default', 'gpt-6.2-sol', 'gpt-6.1', 'gpt-6', 'opus', 'claude-fable-5-2[1m]', 'claude-opus-4-5-20251101']);
});
