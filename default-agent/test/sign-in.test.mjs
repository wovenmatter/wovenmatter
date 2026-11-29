import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { deviceCodeFailure, loginMethod } from '../src/control.mjs';
import { ServerCredentials } from '../src/credentials.mjs';
import { createModels } from '../src/models.mjs';

async function temporaryFolder(t) {
  const folder = await mkdtemp(join(tmpdir(), 'pi-sign-in-test-'));
  t.after(() => rm(folder, { recursive: true, force: true }));
  return folder;
}

// The choice pi-ai's ChatGPT sign-in asks for, read from pi-ai itself. The question comes
// before anything reaches OpenAI, and the test stops the sign-in there.
async function chatGPTChoice(t) {
  const credentials = new ServerCredentials({ fetch: async () => ({ credentials: {} }), report: async () => {} });
  const { runtime } = await createModels({ dataDirectory: await temporaryFolder(t), credentials });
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

test('ChatGPT\'s browser sign-in runs for a browser on this machine, its device code sign-in otherwise', async t => {
  const choice = await chatGPTChoice(t);
  assert.equal(loginMethod(choice, { browser: true }), 'browser');
  assert.equal(loginMethod(choice, { browser: false }), 'device_code');
  // A choice without the method needed fails instead of taking another.
  assert.throws(() => loginMethod({ message: 'Pick one', options: [{ id: 'browser' }] }, { browser: false }));
});

// Pi Durable's control process running a ChatGPT sign-in for another machine, with OpenAI
// stood in for (`scenario`). Returns the error the server would show.
async function deviceCodeSignInError(t, scenario) {
  const child = spawn(process.execPath, [
    '--import', fileURLToPath(new URL('./fixtures/openai-stand-in.mjs', import.meta.url)),
    fileURLToPath(new URL('../src/main.mjs', import.meta.url)), '--control',
  ], { env: { ...process.env, WOVEN_PI_DATA: await temporaryFolder(t), WOVEN_TEST_OPENAI: scenario }, stdio: ['pipe', 'pipe', 'inherit'] });
  t.after(() => child.kill());
  // Stdin stays open: the server closing it cancels a sign-in.
  child.stdin.write(JSON.stringify({ action: 'login', provider: 'openai-codex', browser: false }) + '\n');
  for await (const line of createInterface({ input: child.stdout })) {
    const message = JSON.parse(line);
    if (message.result) assert.fail('The sign-in should have failed.');
    if (message.error) return message.error;
  }
  assert.fail('Pi Durable ended without an answer.');
}

test('a refused one-time code names the ChatGPT setting to turn on; any other failure keeps its own explanation', async t => {
  for (const refused of ['not-enabled', 'denied']) {
    assert.match(await deviceCodeSignInError(t, refused), /security settings.*workspace/, refused);
  }
  for (const [other, status] of [['outage', '503'], ['bad-request', '400']]) {
    const message = await deviceCodeSignInError(t, other);
    assert.match(message, new RegExp(status), other);
    assert.doesNotMatch(message, /security settings/, other);
  }
  // A code that expires names the setting too; pi-ai's clock-drift advice is kept.
  assert.match(deviceCodeFailure(new Error('Device flow timed out')).message, /security settings/);
  const drift = new Error('Device flow timed out after one or more slow_down responses. This is often caused by clock drift.');
  assert.equal(deviceCodeFailure(drift), drift);
});
