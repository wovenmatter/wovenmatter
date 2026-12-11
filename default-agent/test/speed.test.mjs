import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fastModeRefused, noteFastMode } from '../src/claude.mjs';
import { atSpeed } from '../src/session.mjs';
import { Speeds, parseCodexSpeeds } from '../src/speed.mjs';

// A ChatGPT token for `account`, as its claims carry it.
const token = account => ['x', Buffer.from(JSON.stringify({ 'https://api.openai.com/auth': { chatgpt_account_id: account } })).toString('base64url'), 'x'].join('.');
const catalog = { models: [
  { slug: 'gpt-sol', service_tiers: [{ id: 'ultrafast' }, { id: 'priority' }] },
  { slug: 'gpt-astra', service_tiers: [{ id: 'priority' }] },
  { slug: 'gpt-luna', service_tiers: [] },
] };

async function speeds(t, { account = 'one', claude, dataDirectory, getAuth, fetch } = {}) {
  if (!dataDirectory) {
    dataDirectory = await mkdtemp(join(tmpdir(), 'woven-speed-'));
    t.after(() => rm(dataDirectory, { recursive: true, force: true }));
  }
  const asked = [];
  const value = new Speeds({
    dataDirectory, claude,
    runtime: { getAuth: getAuth ?? (async () => ({ auth: { apiKey: token(account) }, source: 'test' })) },
    codexRelease: async () => '1.2.3',
    fetch: async (url, init) => { asked.push({ url, init }); return fetch ? fetch() : new Response(JSON.stringify(catalog)); },
  });
  return { value, asked };
}

test("ChatGPT speeds are the account's own tiers for each model, standard first", async t => {
  assert.deepEqual(parseCodexSpeeds(catalog), { 'gpt-sol': ['fast', 'ultrafast'], 'gpt-astra': ['fast'] });
  const { value, asked } = await speeds(t);
  assert.deepEqual(value.offered({ provider: 'openai-codex', id: 'gpt-sol' }), ['standard']);
  assert.equal(await value.refresh(), true);
  assert.equal(asked.length, 1);
  assert.match(asked[0].url, /client_version=1\.2\.3$/);
  assert.equal(asked[0].init.headers['chatgpt-account-id'], 'one');
  assert.deepEqual(value.offered({ provider: 'openai-codex', id: 'gpt-sol' }), ['standard', 'fast', 'ultrafast']);
  assert.deepEqual(value.offered({ provider: 'openai-codex', id: 'gpt-luna' }), ['standard']);
  // Within the hour the saved tiers stand.
  assert.equal(await value.refresh(), false);
  assert.equal(asked.length, 1);
  const dataDirectory = value.file.slice(0, -'/codex-speeds.json'.length);
  const sol = { provider: 'openai-codex', id: 'gpt-sol' };
  // Another chat's process has them before it says its options, without asking again.
  const reopened = await speeds(t, { dataDirectory });
  await reopened.value.ready(sol);
  assert.equal(reopened.asked.length, 0);
  assert.deepEqual(reopened.value.offered(sol), ['standard', 'fast', 'ultrafast']);
  // A sign-in that cannot be read now keeps them.
  const offline = await speeds(t, { dataDirectory, getAuth: async () => { throw new Error('offline'); } });
  await offline.value.ready(sol);
  assert.deepEqual(offline.value.offered(sol), ['standard', 'fast', 'ultrafast']);
  // Another account's are not its own; a catalog it cannot read is saved, so the next chat does not wait on it.
  const other = await speeds(t, { account: 'two', dataDirectory, fetch: () => new Response('', { status: 403 }) });
  await other.value.ready({ provider: 'claude-subscription', id: 'opus' });
  assert.equal(other.asked.length, 0);
  await other.value.ready(sol);
  assert.equal(other.asked.length, 1);
  assert.deepEqual(other.value.offered(sol), ['standard']);
  const next = await speeds(t, { account: 'two', dataDirectory });
  await next.value.ready(sol);
  assert.equal(next.asked.length, 0);
  // An unreadable copy is none.
  await writeFile(value.file, '');
  const emptied = await speeds(t, { dataDirectory });
  await emptied.value.ready(sol);
  assert.equal(emptied.asked.length, 1);
  assert.deepEqual(emptied.value.offered(sol), ['standard', 'fast', 'ultrafast']);
});

test('a ChatGPT request at a faster speed names its service tier, and one at standard speed none', async t => {
  const { value } = await speeds(t);
  await value.refresh();
  const sol = { provider: 'openai-codex', id: 'gpt-sol' };
  const astra = { provider: 'openai-codex', id: 'gpt-astra' };
  const models = {
    streamSimple: async (model, input, options) => options.onPayload?.({ input }, model) ?? { input },
  };
  const at = speed => atSpeed(models, value, () => speed);
  assert.equal((await at('ultrafast').streamSimple(sol, 'hi', {})).service_tier, 'ultrafast');
  assert.equal((await at('fast').streamSimple(sol, 'hi', { onPayload: body => ({ ...body, kept: true }) })).kept, true);
  assert.equal((await at('fast').streamSimple(sol, 'hi', {})).service_tier, 'priority');
  // A speed the model does not offer this account is not sent.
  assert.equal((await at('ultrafast').streamSimple(astra, 'hi', {})).service_tier, undefined);
  assert.equal((await at('standard').streamSimple(sol, 'hi', {})).service_tier, undefined);
});

test('Claude offers Fast mode where Claude Code supports it, until Claude says the account cannot use it', async t => {
  const state = { fastModeRefusedAt: 0 };
  const claude = { supportsFastMode: id => !fastModeRefused(state) && id === 'opus' };
  const { value } = await speeds(t, { claude });
  const opus = { provider: 'claude-subscription', id: 'opus' };
  assert.deepEqual(value.offered(opus), ['standard', 'fast']);
  assert.deepEqual(value.offered({ provider: 'claude-subscription', id: 'haiku' }), ['standard']);
  assert.equal(value.apply(opus, 'fast', {}).fastMode, true);
  noteFastMode(state, { type: 'system', subtype: 'init', fast_mode_state: 'off', fast_mode_disabled_reason: 'sdk_opt_in_required' });
  assert.deepEqual(value.offered(opus), ['standard', 'fast']);
  noteFastMode(state, { type: 'result', fast_mode_state: 'off', fast_mode_disabled_reason: 'extra_usage_disabled' });
  assert.deepEqual(value.offered(opus), ['standard']);
  assert.equal(value.apply(opus, 'fast', {}).fastMode, undefined);
  // Until an hour on, when Claude is asked again.
  state.fastModeRefusedAt -= 60 * 60 * 1000;
  assert.deepEqual(value.offered(opus), ['standard', 'fast']);
});
