import test from 'node:test';
import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { setTimeout as wait } from 'node:timers/promises';
import { launchBrowser } from '../src/background-browser.mjs';

test('the packaged Chromium selection matches the locked Playwright runtime', async () => {
  const record = JSON.parse(await readFile(new URL('../browser-build.json', import.meta.url)));
  const { browsers } = JSON.parse(await readFile(new URL('../node_modules/playwright-core/browsers.json', import.meta.url)));
  assert.equal(record.version, browsers.find(b => b.name === 'chromium-headless-shell').browserVersion);
  for (const platform of ['mac-arm64', 'mac-x64', 'linux64', 'linux-arm64'])
    assert.match(record.sha256[platform], /^[a-f0-9]{64}$/);
});

// Opt in with a verified headless shell. Never downloads or touches real profiles.
test('a viewer takes and releases the exact live page', { skip: !process.env.WOVEN_TEST_SHELL }, async t => {
  const server = createServer((_, response) => {
    response.setHeader('Content-Type', 'text/html');
    response.end('<title>Fixture</title><input autofocus><button>Next</button>');
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  const browser = await launchBrowser(process.env.WOVEN_TEST_SHELL);
  t.after(() => browser.close());
  const agent = async input => JSON.parse((await browser.dispatch({ kind:'agent', input })).result.content[0].text);
  const url = 'http://127.0.0.1:' + server.address().port;
  const { tabId } = await agent({ action:'open', url });
  const view = async (action, fields = {}, viewer = 'first') => (await browser.dispatch({
    kind:'view', viewer, command:{ action, tab:tabId, ...fields }
  })).view;
  assert.equal((await view('list')).tabs[0].id, tabId);
  await agent({ action:'fill', tabId, selector:'input', text:'unfinished' });
  let frame;
  for (let i = 0; i < 50 && !frame; i++) {
    frame = (await view('frame')).frame;
    if (!frame) await wait(100);
  }
  assert.equal(Buffer.from(frame, 'base64')[0], 255);
  await assert.rejects(view('text', {text:'oops'}));
  assert.ok((await view('take')).controlling);
  await assert.rejects(view('take', {}, 'other'));
  await assert.rejects(agent({ action:'close', tabId }));
  await view('key', {text:'End'});
  await view('text', {text:' handoff'});
  await view('release');
  assert.equal(await agent({ action:'evaluate', tabId, code:"document.querySelector('input').value" }), 'unfinished handoff');
  await assert.rejects(agent({ action:'navigate', tabId, url:'file:///etc/hosts' }));
  await assert.rejects(agent({ action:'read', tabId }));
  const cookie = { domain:'example.test', path:'/', name:'__Host-test', value:'synthetic', httpOnly:true, secure:true, sameSite:2, priority:1 };
  const invalid = { ...cookie, name:'invalid', domain:'' };
  const applied = await browser.dispatch({ kind:'apply', setting:[invalid, cookie] });
  assert.equal(applied.rejected.length, 1);
  const [context] = browser.browser.contexts();
  assert.equal((await context.cookies('https://sub.example.test')).length, 0);
  assert.equal((await context.cookies('https://example.test')).length, 1);
  assert.deepEqual((await browser.dispatch({kind:'read'})).cookies, [{ ...cookie, expires:undefined }]);
  await browser.dispatch({ kind:'apply', removing:[cookie] });
  assert.deepEqual((await browser.dispatch({kind:'read'})).cookies, []);
  await agent({ action:'close', tabId });
  assert.deepEqual(await agent({ action:'tabs' }), []);
});
