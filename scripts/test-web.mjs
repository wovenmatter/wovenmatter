// Functional smoke test on a new library with no tailnet and a stand-in agent.
// Supply a compiled woven-server and an already installed Chrome or Chromium.
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { copyFile, mkdtemp, mkdir, realpath, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { createInterface } from 'node:readline'
import { chromium } from '../default-agent/node_modules/playwright-core/index.mjs'
import { testChat } from './test-support/web-chat.mjs'
import { testLibrary } from './test-support/web-library.mjs'

const [server, chrome] = process.argv.slice(2)
if (!server || !chrome) throw Error('Usage: node scripts/test-web.mjs WOVEN-SERVER CHROMIUM')
const home = await realpath(await mkdtemp(join(tmpdir(), 'woven-web-')))
const data = join(home, 'data')
const release = join(home, 'release')
const assets = join(release, 'resources', 'web')
const executable = join(release, 'woven-server')
const children = new Set()
let browser, page
const issues = []

async function launch(...args) {
  const child = spawn(executable, args, {
    env: { HOME: home, WOVEN_SECRET_STORE: 'file', PATH: '/usr/bin:/bin',
      ...(args[0] === '--web' ? {} : { WOVEN_RESOURCES: join(release, 'resources') }) }
  })
  children.add(child)
  child.stderr.resume()
  child.on('exit', () => children.delete(child))
  const lines = createInterface({ input: child.stdout })
  const line = await Promise.race([
    once(lines, 'line').then(([text]) => text),
    once(child, 'exit').then(([code]) => { throw Error('Server exited on startup (' + code + ')') }),
    new Promise((_, reject) => setTimeout(() => reject(Error('Server startup timeout')), 30000).unref())
  ])
  return { child, line }
}

async function stop(child) {
  if (!children.has(child)) return
  const exit = once(child, 'exit')
  child.kill()
  const timeout = setTimeout(() => child.kill('SIGKILL'), 5000)
  await exit
  clearTimeout(timeout)
}

async function screenshot(name) {
  if (process.env.WOVEN_WEB_SCREENSHOTS) {
    await page.screenshot({ path: join(process.env.WOVEN_WEB_SCREENSHOTS, name + '.png') })
  }
}

async function exercise(url) {
  browser = await chromium.launch({ executablePath: chrome, headless: true })
  page = await browser.newPage({ viewport: { width: 1280, height: 800 } })
  page.setDefaultTimeout(9000)
  page.on('pageerror', error => issues.push(error.message))
  page.on('response', response => { if (!response.ok()) issues.push(response.status() + ' ' + new URL(response.url()).pathname) })
  page.on('console', entry => { if (entry.type() === 'error') issues.push(entry.text()) })
  const click = name => page.getByRole('button', { name, exact: true }).first().click()
  const nav = page.locator('#navigation')
  const open = name => nav.getByRole('button', { name, exact: true }).click()
  const select = name => page.getByRole('radio', { name, exact: true }).click()
  const action = name => page.getByRole('menuitem', { name, exact: true }).click()
  await page.goto(url)
  await page.getByPlaceholder('Message Stand-in…').waitFor()
  assert.equal(new URL(page.url()).hash, '')
  assert.equal(await page.title(), 'Woven Matter')
  await screenshot('new')
  await testChat(page)
  console.log('Chat, streaming, prompt, interruption and file transfer passed.')
  await screenshot('chat')
  await testLibrary(page)
  console.log('Note, sandboxed App state and Library passed.')

  await open('New project')
  await page.getByPlaceholder('Name', { exact: true }).fill('Browser tests')
  await click('Create')
  await page.locator('.rail-title').getByText('Browser tests').waitFor()
  await click('Chats')
  await click('New chat')
  await page.getByPlaceholder('Message Stand-in…').fill('Workspace test')
  await click('Send')
  await page.locator('.msg-assistant').filter({ hasText: 'Workspace test' }).waitFor()
  await page.locator('#contents .content-row').first().waitFor()
  await page.locator('#contents .content-row').first().click({ button: 'right' })
  await action('Pin')
  await page.getByText('Pinned', { exact: true }).waitFor()
  await page.locator('#contents .unread-dot').waitFor({ state: 'hidden' })
  await screenshot('project')
  await click('Back')
  await nav.getByText('Inbox', { exact: true }).click()
  await page.locator('#contents .content-row').first().click({ button: 'right' })
  await action('Settle')
  await click('Settled')
  await page.locator('#contents .content-row').last().click({ button: 'right' })
  await action('Un-settle')
  await click('Back')
  await open('Scheduled tasks')
  await click('New task')
  await page.getByLabel('Task title').fill('Future task')
  await page.getByLabel('Scheduled task prompt').fill('Scheduled test')
  await click('Save')
  await page.getByText('Future task', { exact: true }).first().click()
  await click('Delete')
  await click('Delete task')
  await page.getByText('No scheduled tasks.').waitFor()
  await open('Databases')
  await click('New database')
  await page.getByLabel('Database name').fill('Workspace data')
  await click('Create')
  const query = page.getByLabel('SQL', { exact: true })
  await query.fill('CREATE TABLE sample (name TEXT)')
  await click('Run change')
  await page.getByText('sample', { exact: true }).first().waitFor()
  await query.fill("SELECT 'from the database' AS result")
  await click('Run query')
  await page.getByText('from the database', { exact: true }).first().waitFor()
  console.log('Project, schedule and database passed.')

  await open('Settings')
  await page.getByText('General', { exact: true }).first().click()
  await select('Dark Green')
  await select('Split')
  await page.locator('#workspace[data-layout=split]').waitFor()
  await screenshot('split')
  await select('Single')
  await select('Light')
  await page.locator('html[data-theme=light]').waitFor()
  await select('Green')
  await screenshot('settings')
  await open('Usage')
  await page.getByRole('button', { name: 'Refresh', exact: true }).waitFor()
  assert.equal(await page.locator('.usage-banner').count(), 0)
  await select('Limits')
  await page.getByRole('button', { name: 'Check accounts' }).waitFor()
  await open('Channels')
  await page.locator('#contents').getByText('Channels', { exact: true }).first().waitFor()
  await click('Back')
  await open('All projects')
  await click('Chats')
  await page.locator('.content-row').first().click()
  await page.locator('.msg-assistant').first().waitFor()
  await page.setViewportSize({ width: 390, height: 844 })
  await screenshot('narrow')
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), 390)
  await click('Show sidebar')
  await page.locator('.content-row').first().click()
  await page.getByPlaceholder('Message Stand-in…').waitFor()
  for (const width of [760, 904, 1400]) {
    await page.setViewportSize({ width, height: 800 })
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width)
    await screenshot('chat-' + width)
  }
  await page.setViewportSize({ width: 1100, height: 790 })
  await page.reload()
  await page.getByPlaceholder('Message Stand-in…').waitFor()
  await screenshot('reload')
  assert.deepEqual(issues, [])
}

try {
  await mkdir(data)
  execFileSync('python3', [join(import.meta.dirname, 'prepare-web.py'), assets])
  // Match the layout delivered by LinuxInstall and the environment of a new
  // terminal, where the web command has neither a data path nor a unit env.
  await copyFile(resolve(server), executable)
  await writeFile(join(release, 'resources', 'app-version'), 'test')
  const args = [data, '--app-version', 'test', '--tailnet', 'none', '--stand-in-runtime',
    '--folders', join(home, 'projects'), '--name', 'Workstation']
  const instance = await launch(...args)
  const web = await launch('--web')
  await exercise(web.line)
  await stop(instance.child)
  await page.getByText('Reconnecting to Woven Matter…').waitFor()
  await launch(...args)
  await page.locator('#status').waitFor({ state: 'hidden' })
  await page.getByPlaceholder('Message Stand-in…').waitFor()
  console.log('Settings, channel navigation, mobile layout, reload and reconnect passed.')
} catch (error) {
  if (page) {
    await screenshot('error')
    console.error((await page.locator('body').innerText()).slice(-1200))
  }
  console.error([...issues, error.stack].join('\n').replace(/#[0-9a-f]{64}/g, '#…'))
  process.exitCode = 1
} finally {
  await browser?.close()
  await Promise.all([...children].map(stop))
  await rm(home, { recursive: true, force: true })
}
