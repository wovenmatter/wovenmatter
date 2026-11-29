import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { loginMethod } from '../src/control.mjs';
import { ServerCredentials } from '../src/credentials.mjs';
import { createModels } from '../src/models.mjs';

// The choice pi-ai's ChatGPT sign-in asks for, read from pi-ai itself. The question comes
// before anything reaches OpenAI, and the test stops the sign-in there.
async function chatGPTChoice(t) {
  const data = await mkdtemp(join(tmpdir(), 'pi-sign-in-test-'));
  t.after(() => rm(data, { recursive: true, force: true }));
  const credentials = new ServerCredentials({ fetch: async () => ({ credentials: {} }), report: async () => {} });
  const { runtime } = await createModels({ dataDirectory: data, credentials });
  const stop = new Error('stop here');
  let asked;
  await assert.rejects(runtime.login('openai-codex', 'oauth', {
    signal: AbortSignal.timeout(5000),
    prompt: async prompt => { asked = prompt; throw stop; },
    notify: () => assert.fail('The sign-in went further than its question.'),
  }, {}), stop);
  assert.equal(asked?.type, 'select');
  return asked;
}

test('a browser on this machine gets ChatGPT\'s browser sign-in', async t => {
  assert.equal(loginMethod(await chatGPTChoice(t), { browser: true }), 'browser');
});

test('a sign-in from any other device gets ChatGPT\'s device code sign-in', async t => {
  assert.equal(loginMethod(await chatGPTChoice(t), { browser: false }), 'device_code');
});

test('a choice without the method needed fails instead of taking another', () => {
  const browserOnly = { message: 'Pick one', options: [{ id: 'browser', label: 'Browser' }] };
  assert.throws(() => loginMethod(browserOnly, { browser: false }), /device code/);
});
