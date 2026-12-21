import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { test } from 'node:test'

const repo = resolve(import.meta.dirname, '../..')
const read = path => readFileSync(path, 'utf8')

test('the packaged web UI has a complete set of scripts, styles and local assets', t => {
  const assets = mkdtempSync(join(tmpdir(), 'woven-assets-'))
  t.after(() => rmSync(assets, { recursive: true, force: true }))
  execFileSync('python3', [join(repo, 'scripts/prepare-web.py'), assets])
  const names = readdirSync(assets)
  const contains = name => assert.ok(names.includes(name), 'Missing asset ' + name)
  for (const name of ['app.js', 'sandbox.html', 'index.html', 'artifact-state.js', 'Inter.ttf', 'FONT_LICENSES.txt']) contains(name)
  for (const name of names) {
    if (!/\.(css|html|js)$/.test(name)) continue
    const source = read(join(assets, name))
    if (name.endsWith('.js')) execFileSync(process.execPath, ['--check', join(assets, name)])
    for (const [, path] of source.matchAll(/(?:from ['"]\.\/|(?:src|href)=["']\/|url\(["']\/)([\w.-]+)["']/g)) contains(path)
  }
})

// Check browser call sites against the same request types the Swift router
// admits. Keep protocol method definitions in WovenProtocol alone.
test('browser RPC names are declared in the protocol and allowed by the server', () => {
  const folder = join(repo, 'protocol/Sources/WovenProtocol')
  const methods = new Map()
  for (const file of readdirSync(folder).filter(n => n.endsWith('.swift'))) {
    for (const [, type, method] of read(join(folder, file)).matchAll(/public struct (\w+): (?:Request|Subscription) \{\s*public static let method = "([^"]+)"/g)) {
      methods.set(type, method)
    }
  }
  const policy = read(join(repo, 'server/Sources/WovenServerCore/BrowserMethods.swift'))
  const allowed = new Set()
  for (const [, type] of policy.matchAll(/(\w+)\.method/g)) {
    assert.ok(methods.has(type), 'Unknown request ' + type)
    allowed.add(methods.get(type))
  }
  const web = join(repo, 'web')
  for (const file of readdirSync(web).filter(n => n.endsWith('.js'))) {
    const sites = /\b(?:call\(|subscribe\(|request\(|mutate\(|follow\(subscribe,\s*|get\('[a-z]+',\s*)'([\w.]+)'/g
    for (const [, method] of read(join(web, file)).matchAll(sites)) {
      assert.ok(allowed.has(method), file + ' calls an unavailable method ' + method)
    }
  }
})
