import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const agent = fileURLToPath(new URL('..', import.meta.url));

test('the bundled SDK runs whatever an earlier release downloaded into the data folder', t => {
  const data = mkdtempSync(join(tmpdir(), 'sdk-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  // A newer update, which fails if anything loads it.
  for (const name of ['@earendil-works/pi-durable', '@earendil-works/pi-ai', '@earendil-works/pi-coding-agent', '@earendil-works/chord']) {
    const folder = join(data, 'sdk', 'update', 'node_modules', name);
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, 'package.json'), JSON.stringify({ name, version: '99.0.0', main: 'index.js' }));
    writeFileSync(join(folder, 'index.js'), "throw new Error('the earlier SDK update was loaded');");
  }
  symlinkSync('update', join(data, 'sdk', 'current'));
  const output = execFileSync(process.execPath, [join(agent, 'src/main.mjs'), '--control'], {
    input: JSON.stringify({ action: 'providers' }) + '\n', encoding: 'utf8',
    // No Claude Code to ask for its sign-in.
    env: { HOME: data, PATH: '/usr/bin:/bin', WOVEN_PI_DATA: data },
  });
  const locked = JSON.parse(readFileSync(join(agent, 'package-lock.json'), 'utf8')).packages['node_modules/@earendil-works/pi-durable'].version;
  assert.equal(JSON.parse(output).result.sdkVersion, locked);
});
