import test from 'node:test';
import { mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { crc32 } from 'node:zlib';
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

// A Linux install unpacks its Chromium download with this, so it needs no unzip.
// It is not a documented Playwright API, so check it keeps the executable.
test('the bundled Playwright unpacks a zip and keeps its executable bit', async t => {
  const folder = await mkdtemp(join(tmpdir(), 'woven-zip-'));
  t.after(() => rm(folder, { recursive: true, force: true }));
  // One stored file with Unix mode 0755 in a folder, as Chrome for Testing archives have it.
  const name = Buffer.from('chrome-headless-shell-linux64/chrome-headless-shell');
  const data = Buffer.from('#!/bin/sh\n');
  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50, 0);
  local.writeUInt16LE(20, 4);
  local.writeUInt32LE(crc32(data), 14);
  local.writeUInt32LE(data.length, 18);
  local.writeUInt32LE(data.length, 22);
  local.writeUInt16LE(name.length, 26);
  const central = Buffer.alloc(46);
  central.writeUInt32LE(0x02014b50, 0);
  central.writeUInt16LE(3 << 8 | 20, 4);
  central.writeUInt16LE(20, 6);
  central.writeUInt32LE(crc32(data), 16);
  central.writeUInt32LE(data.length, 20);
  central.writeUInt32LE(data.length, 24);
  central.writeUInt16LE(name.length, 28);
  central.writeUInt32LE((0o100755 << 16) >>> 0, 38);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(1, 8);
  end.writeUInt16LE(1, 10);
  end.writeUInt32LE(central.length + name.length, 12);
  end.writeUInt32LE(local.length + name.length + data.length, 16);
  const zip = join(folder, 'browser.zip');
  await writeFile(zip, Buffer.concat([local, name, data, central, name, end]));
  const require = createRequire(import.meta.url);
  const { utils } = require('../node_modules/playwright-core/lib/coreBundle.js');
  await utils.extractZip(zip, { dir: join(folder, 'out') });
  const shell = join(folder, 'out', name.toString());
  assert.equal(await readFile(shell, 'utf8'), '#!/bin/sh\n');
  assert.equal((await stat(shell)).mode & 0o777, 0o755);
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
