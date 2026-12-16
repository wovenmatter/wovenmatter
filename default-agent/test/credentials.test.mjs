import test from 'node:test';
import assert from 'node:assert/strict';
import { ServerCredentials, borrowedMaxAgeMs, expiryMarginMs } from '../src/credentials.mjs';

// The server hands out the access token Codex or Grok Build holds now. Pi Durable never renews
// one: pi-ai's renewal path asks the server again instead.

const minutes = n => n * 60 * 1000;
const borrowed = (access, expires) => ({ type: 'oauth', access, expires });

function server(answers) {
  let asked = 0;
  const wanted = [];
  const credentials = new ServerCredentials({ fetch: async provider => {
    wanted.push(provider);
    return { credentials: answers[Math.min(asked++, answers.length - 1)] };
  } });
  return { credentials, wanted, get asked() { return asked; } };
}

test('renewing a borrowed token never runs pi-ai\'s renewal; the server\'s current token comes back', async () => {
  const fresh = borrowed('fresh', Date.now() + minutes(600));
  const stand = server([{ 'openai-codex': borrowed('old', Date.now() + minutes(2)) }, { 'openai-codex': fresh }]);
  assert.equal((await stand.credentials.read('openai-codex')).access, 'old');
  const renewed = await stand.credentials.modify('openai-codex', async () => assert.fail('pi-ai\'s renewal ran.'));
  assert.deepEqual(renewed, fresh);
  assert.equal(stand.asked, 2);
  assert.equal((await stand.credentials.read('openai-codex')).access, 'fresh');
});

test('a token the server cannot renew either asks for a new sign-in', async () => {
  const stand = server([{ xai: borrowed('ended', Date.now() - 1000) }]);
  await assert.rejects(stand.credentials.modify('xai', async () => assert.fail('pi-ai\'s renewal ran.')), /Grok sign-in has ended\. Sign in again/);
  // Signed out meanwhile: nothing to use, and still no renewal.
  const gone = server([{ xai: borrowed('ended', Date.now() - 1000) }, {}]);
  await gone.credentials.read('xai');
  assert.equal(await gone.credentials.modify('xai', async () => assert.fail('pi-ai\'s renewal ran.')), undefined);
});

test('a token within ten minutes of its end is asked of the server again, before pi-ai would renew it', async () => {
  assert.ok(expiryMarginMs > minutes(5));
  const stand = server([{ 'openai-codex': borrowed('ending', Date.now() + minutes(8)) }, { 'openai-codex': borrowed('fresh', Date.now() + minutes(600)) }]);
  assert.equal((await stand.credentials.read('openai-codex')).access, 'ending');
  // At most once every two seconds.
  assert.equal((await stand.credentials.read('openai-codex')).access, 'ending');
  stand.credentials.fetchedAt -= 3000;
  assert.equal((await stand.credentials.read('openai-codex')).access, 'fresh');
  assert.equal(stand.asked, 2);
  // A token with longer left is kept.
  stand.credentials.fetchedAt -= 3000;
  await stand.credentials.read('openai-codex');
  assert.equal(stand.asked, 2);
});

test('the server is told which provider a credential is for, so it waits only for that harness', async () => {
  const stand = server([{ anthropic: { type: 'apiKey', key: 'key' } }]);
  assert.equal((await stand.credentials.read('anthropic')).key, 'key');
  await stand.credentials.modify('anthropic');
  // A list of every provider names none.
  stand.credentials.fetchedAt = 0;
  await stand.credentials.list();
  assert.deepEqual(stand.wanted, ['anthropic', 'anthropic', undefined]);
});

test('a reply for one provider keeps the subscriptions it did not wait for; one for every provider replaces them', async () => {
  const chatGPT = borrowed('chatgpt', Date.now() + minutes(600));
  const stand = server([
    { 'openai-codex': chatGPT, anthropic: { type: 'apiKey', key: 'key' } },
    // Asked for Anthropic only: the server had no ChatGPT token in hand, and the Anthropic key was removed.
    { openrouter: { type: 'apiKey', key: 'other' } },
    // Asked for ChatGPT: it has ended there.
    { openrouter: { type: 'apiKey', key: 'other' } },
    {},
  ]);
  await stand.credentials.list();
  await stand.credentials.refresh('anthropic');
  assert.equal((await stand.credentials.read('openai-codex')).access, 'chatgpt');
  assert.equal(stand.credentials.has('anthropic'), false);
  await stand.credentials.refresh('openai-codex');
  assert.equal(stand.credentials.has('openai-codex'), false);
  await stand.credentials.refresh('xai');
  await stand.credentials.refresh();
  assert.equal(stand.credentials.has('openrouter'), false);
});

test('a borrowed token is asked of the server again after a minute, and dropped once the server no longer gives it', async () => {
  const stand = server([
    { 'openai-codex': borrowed('first', Date.now() + minutes(6000)), anthropic: { type: 'apiKey', key: 'key' } },
    { 'openai-codex': borrowed('other account', Date.now() + minutes(6000)), anthropic: { type: 'apiKey', key: 'key' } },
    { anthropic: { type: 'apiKey', key: 'key' } },
  ]);
  assert.equal((await stand.credentials.read('openai-codex')).access, 'first');
  assert.equal((await stand.credentials.read('openai-codex')).access, 'first');
  assert.equal(stand.asked, 1);
  // An API key is not asked again for its age.
  await stand.credentials.read('anthropic');
  assert.equal(stand.asked, 1);
  // Another account in Settings: a minute on, the server's current token replaces it.
  stand.credentials.borrowedAt.set('openai-codex', Date.now() - borrowedMaxAgeMs - 1);
  assert.equal((await stand.credentials.read('openai-codex')).access, 'other account');
  assert.deepEqual(stand.wanted.slice(-1), ['openai-codex']);
  // Removed in Settings: dropped.
  stand.credentials.borrowedAt.set('openai-codex', Date.now() - borrowedMaxAgeMs - 1);
  assert.equal(await stand.credentials.read('openai-codex'), undefined);
  assert.equal(stand.credentials.has('openai-codex'), false);
});
