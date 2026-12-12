import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { sdkPackages, sdkRoot } from '../src/sdk.mjs';

test('an installed SDK never overrides a newer bundled dependency or mixes package graphs', t => {
  const data = realpathSync(mkdtempSync(join(tmpdir(), 'sdk-')));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const bundled = join(data, 'bundle');
  const installed = join(data, 'sdk', 'installed');
  function manifest(root, name, version) {
    const folder = join(root, 'node_modules', name);
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, 'package.json'), JSON.stringify({ version }));
  }
  for (const name of sdkPackages) manifest(bundled, name, '1.9.0');
  manifest(installed, sdkPackages[0], '1.10.0');
  symlinkSync(installed, join(data, 'sdk', 'current'));
  assert.equal(sdkRoot(data, bundled), bundled);
  for (const name of sdkPackages) manifest(installed, name, '1.10.0');
  assert.equal(sdkRoot(data, bundled), installed);
  manifest(installed, sdkPackages[0], '1.11.0-beta.1');
  assert.equal(sdkRoot(data, bundled), bundled);
  manifest(installed, sdkPackages[0], '1.10.0');
  manifest(bundled, sdkPackages[1], '1.11.0');
  assert.equal(sdkRoot(data, bundled), bundled);
});
