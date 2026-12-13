import test from 'node:test';
import assert from 'node:assert/strict';
import { readLimits } from '../src/limits.mjs';
import { ServerCredentials } from '../src/credentials.mjs';

// Pi Durable's part of reading plan limits: the ChatGPT subscription's current token, renewed
// through pi-ai when it must be, and Claude Code's limits. Stand-ins answer for both; nothing
// reaches a provider.

const credentialsWith = (values, report = async () => {}) =>
  new ServerCredentials({ fetch: async () => ({ credentials: values }), report });

test('Without a ChatGPT sign-in only Claude is read', async () => {
  let asked;
  const runtime = { getAuth: async () => assert.fail('No ChatGPT sign-in to read.') };
  const result = await readLimits({ runtime, credentials: credentialsWith({}) },
    { dataDirectory: '/data', claude: async workspace => { asked = workspace; return { email: 'a@example.com', rateLimits: {} }; } });
  assert.equal(result.chatgpt, null);
  assert.deepEqual(result.claude, { email: 'a@example.com', rateLimits: {} });
  assert.equal(asked, '/data/claude-workspace');
});

test('The ChatGPT subscription gives its current token, and a failure says why', async () => {
  const credentials = credentialsWith({ 'openai-codex': { type: 'oauth', access: 'old', refresh: 'r', expires: 0 } });
  const runtime = { getAuth: async provider => { assert.equal(provider, 'openai-codex'); return { auth: { apiKey: 'renewed-token' } }; } };
  const result = await readLimits({ runtime, credentials }, { dataDirectory: '/data', claude: async () => null });
  assert.deepEqual(result, { chatgpt: { access: 'renewed-token' }, claude: null });

  const failing = { getAuth: async () => { throw new Error('Token refresh failed (HTTP 401)'); } };
  const failed = await readLimits({ runtime: failing, credentials }, { dataDirectory: '/data', claude: async () => null });
  assert.match(failed.chatgpt.error, /refresh failed/);
});

test('A Claude Code that does not answer in time is reported, and ChatGPT is still read', async () => {
  const credentials = credentialsWith({ 'openai-codex': { type: 'oauth', access: 'a', refresh: 'r', expires: 0 } });
  const runtime = { getAuth: async () => ({ auth: { apiKey: 'token' } }) };
  const result = await readLimits({ runtime, credentials },
    { dataDirectory: '/data', claude: () => new Promise(() => {}), claudeWait: 10 });
  assert.deepEqual(result.chatgpt, { access: 'token' });
  assert.match(result.claude.error, /did not answer/);
});
