import test from 'node:test';
import assert from 'node:assert/strict';
import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { claudeLimits } from '../src/claude.mjs';
import { readLimits } from '../src/limits.mjs';

// Pi Durable's part of reading plan limits: Claude Code's. A stand-in answers for it; nothing
// reaches a provider. ChatGPT and Grok are read by the server from Codex and Grok Build.

const status = async () => ({ signedIn: true, account: 'a@example.com', organization: 'Org' });

test('Claude Code is read in its own workspace', async () => {
  let asked;
  const result = await readLimits({ dataDirectory: '/data', status,
    claude: async workspace => { asked = workspace; return { email: 'a@example.com', organization: 'Org', rateLimits: {} }; } });
  assert.deepEqual(result, { claude: { email: 'a@example.com', organization: 'Org', rateLimits: {} } });
  assert.equal(asked, join('/data', 'claude-workspace'));
});

test('Without a Claude sign-in nothing is read', async () => {
  const claude = async () => assert.fail('Claude Code was asked for limits.');
  assert.deepEqual(await readLimits({ dataDirectory: '/data', status: async () => ({ signedIn: false }), claude }), { claude: null });
});

test('A reading that fails or takes too long names the account it was for', async () => {
  const failed = await readLimits({ dataDirectory: '/data', status, claude: async () => { throw new Error('It broke.'); } });
  assert.deepEqual(failed, { claude: { email: 'a@example.com', organization: 'Org', error: 'It broke.' } });
  const late = await readLimits({ dataDirectory: '/data', status, claude: () => new Promise(() => {}), claudeWait: 50 });
  assert.equal(late.claude.email, 'a@example.com');
  assert.equal(late.claude.organization, 'Org');
  assert.match(late.claude.error, /did not answer/);
});

test('A reading takes what it leaves out of its account from the sign-in, never from another account', async () => {
  const read = async reading => (await readLimits({ dataDirectory: '/data', status, claude: async () => reading })).claude;
  const whole = { email: 'a@example.com', organization: 'Org' };
  assert.deepEqual(await read({ email: null, organization: null, error: 'No limits.' }), { ...whole, error: 'No limits.' });
  assert.deepEqual(await read({ email: 'A@example.com', organization: null, rateLimits: {} }), { ...whole, email: 'A@example.com', rateLimits: {} });
  for (const other of [{ email: 'b@example.com', organization: null }, { email: null, organization: 'Other' }]) {
    assert.deepEqual(await read({ ...other, rateLimits: {} }), { ...other, rateLimits: {} });
  }
  assert.equal(await read(null), null);
});

test('A Claude Code that never says who is signed in is still reported', async () => {
  const result = await readLimits({ dataDirectory: '/data', status: () => new Promise(() => {}), claudeWait: 10 });
  assert.equal(result.claude.email, null);
  assert.match(result.claude.error, /did not answer/);
});

// A stand-in for the installed Claude Code. As the real one does, it gives no limits when told
// to avoid nonessential traffic, though it is signed in and says its plan has limits.
async function installClaude(t, usage, plan = 'Claude Max') {
  const folder = await mkdtemp(join(tmpdir(), 'woven-claude-'));
  const path = process.env.PATH, setting = process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC;
  t.after(async () => {
    process.env.PATH = path;
    if (setting === undefined) delete process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC;
    else process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = setting;
    await rm(folder, { recursive: true, force: true });
  });
  await writeFile(join(folder, 'claude.mjs'), `
    import { createInterface } from 'node:readline';
    const usage = ${JSON.stringify(usage)};
    if (process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC) usage.rate_limits = null;
    for await (const line of createInterface({ input: process.stdin })) {
      const { type, request_id, request } = JSON.parse(line);
      if (type !== 'control_request') continue;
      const response = request.subtype === 'initialize'
        ? { commands: [], models: [], account: { email: 'a@example.com', organization: 'Org', subscriptionType: ${JSON.stringify(plan)}, apiProvider: 'firstParty' } }
        : request.subtype === 'get_usage' ? usage : {};
      console.log(JSON.stringify({ type: 'control_response', response: { subtype: 'success', request_id, response } }));
    }`);
  await writeFile(join(folder, 'claude'), `#!/bin/sh\nexec "${process.execPath}" "${join(folder, 'claude.mjs')}"\n`);
  await chmod(join(folder, 'claude'), 0o755);
  process.env.PATH = folder + delimiter + path;
  // Set on this machine too, it must not reach the reading.
  process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1';
  return join(folder, 'workspace');
}

const account = { email: 'a@example.com', organization: 'Org', plan: 'Claude Max' };

test('Claude Code is let ask its provider for the limits', async t => {
  const limits = { seven_day: { utilization: 40, resets_at: null } };
  const workspace = await installClaude(t, { rate_limits_available: true, rate_limits: limits });
  assert.deepEqual(await claudeLimits(workspace), { ...account, rateLimits: limits });
});

test('Limits Claude Code could not get are a failure of the account, not a missing sign-in', async t => {
  const workspace = await installClaude(t, { rate_limits_available: true, rate_limits: null });
  assert.deepEqual(await claudeLimits(workspace), { ...account, error: 'Claude Code could not get its limits. Try again later.' });
});

test('A subscription whose sign-in may not read its limits stays an account', async t => {
  const workspace = await installClaude(t, { rate_limits_available: false, rate_limits: null });
  const { error, ...rest } = await claudeLimits(workspace);
  assert.deepEqual(rest, account);
  assert.match(error, /cannot read its limits/);
});

test('A sign-in without a subscription has no limits to show', async t => {
  const workspace = await installClaude(t, { rate_limits_available: false, rate_limits: null }, null);
  assert.equal(await claudeLimits(workspace), null);
});
