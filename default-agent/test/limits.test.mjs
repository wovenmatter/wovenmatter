import test from 'node:test';
import assert from 'node:assert/strict';
import { readLimits } from '../src/limits.mjs';

// Pi Durable's part of reading plan limits: Claude Code's. A stand-in answers for it; nothing
// reaches a provider. ChatGPT and Grok are read by the server from Codex and Grok Build.

test('Claude Code is read in its own workspace', async () => {
  let asked;
  const result = await readLimits({ dataDirectory: '/data',
    claude: async workspace => { asked = workspace; return { email: 'a@example.com', rateLimits: {} }; } });
  assert.deepEqual(result, { claude: { email: 'a@example.com', rateLimits: {} } });
  assert.equal(asked, '/data/claude-workspace');
});

test('Without a Claude sign-in nothing is read', async () => {
  assert.deepEqual(await readLimits({ dataDirectory: '/data', claude: async () => null }), { claude: null });
});

test('A Claude Code that does not answer in time is reported', async () => {
  const result = await readLimits({ dataDirectory: '/data', claude: () => new Promise(() => {}), claudeWait: 10 });
  assert.match(result.claude.error, /did not answer/);
});
