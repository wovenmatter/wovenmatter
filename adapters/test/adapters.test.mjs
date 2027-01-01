import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const json = path => JSON.parse(readFileSync(path, 'utf8'));
const { harnesses } = json(join(root, '../harnesses/catalog.json'));
const lock = json(join(root, 'package-lock.json'));

// Each adapter starts as the server starts it: Node by its full path, the script the
// package names, the person's CLI in the adapter's own variable, and a PATH with
// neither Node nor a CLI on it. The CLI is a stand-in; no provider is reached.
for (const [id, variable] of [['codex', 'CODEX_PATH'], ['claude_code', 'CLAUDE_CODE_EXECUTABLE']]) {
  test(`${id}: the locked adapter answers ACP with only the person's CLI`, async t => {
    const harness = harnesses.find(harness => harness.id === id);
    const folder = join(root, 'node_modules', harness.adapterPackage);
    const manifest = json(join(folder, 'package.json'));
    assert.equal(manifest.version, lock.packages['node_modules/' + harness.adapterPackage].version);
    const home = mkdtempSync(join(tmpdir(), 'adapter-'));
    t.after(() => rmSync(home, { recursive: true, force: true }));
    const cli = join(home, 'cli');
    // Codex's app server, as far as its own initialize; anything else is recorded and refused.
    writeFileSync(cli, `#!${process.execPath}
require('node:fs').appendFileSync(${JSON.stringify(join(home, 'calls'))}, process.argv.slice(2).join(' ') + '\\n');
if (process.argv[2] !== 'app-server') process.exit(1);
require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
  const { id, method } = JSON.parse(line);
  if (id !== undefined) console.log(JSON.stringify(method === 'initialize'
    ? { id, result: { userAgent: 'codex/1.0.0', codexHome: ${JSON.stringify(home)}, platformFamily: 'unix', platformOs: 'test' } }
    : { id, error: { code: -32601, message: 'not offered' } }));
});
`);
    chmodSync(cli, 0o755);
    mkdirSync(join(home, 'codex'));
    const adapter = spawn(process.execPath, [join(folder, manifest.bin[harness.command]), ...harness.arguments], {
      env: { HOME: home, PATH: '/usr/bin:/bin', CODEX_HOME: join(home, 'codex'), CLAUDE_CONFIG_DIR: join(home, 'claude'), [variable]: cli },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    t.after(() => adapter.kill('SIGKILL'));
    let errors = '';
    adapter.stderr.on('data', data => { errors += data; });
    const answered = new Promise((accept, reject) => {
      createInterface({ input: adapter.stdout }).on('line', line => {
        const message = JSON.parse(line);
        if (message.id === 1) accept(message);
      });
      adapter.on('close', code => reject(new Error(`The adapter ended (${code}): ${errors}`)));
    });
    adapter.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {
      protocolVersion: 1, clientCapabilities: {}, clientInfo: { name: 'Woven Matter', version: '1' } } }) + '\n');
    const { result, error } = await answered;
    assert.equal(error, undefined, errors);
    assert.equal(result.protocolVersion, 1);
    assert.equal(result.agentInfo.version, manifest.version);
    assert.equal(result.agentCapabilities.loadSession, true);
    if (id === 'codex') assert.match(readFileSync(join(home, 'calls'), 'utf8'), /^app-server/);
  });
}

test('no build of a CLI is installed with the adapters', () => {
  const builds = Object.entries(lock.packages).filter(([, entry]) => entry.optional).map(([path]) => path);
  assert.ok(builds.length > 0);
  assert.deepEqual(builds.filter(path => existsSync(join(root, path))), []);
});
