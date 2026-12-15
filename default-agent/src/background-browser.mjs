// One worker per session or bot. Private pipe commands are dispatched separately
// from untrusted tool arguments. No debugging socket or persistent page profile.
import { chromium } from 'playwright-core';
import { randomUUID } from 'node:crypto';
import { createInterface } from 'node:readline';
import { browserAction } from './browser-action.mjs';
import { fileURLToPath } from 'node:url';

const folder = process.platform === 'darwin' ? 'bin/browser' : process.arch === 'arm64' ? 'browser-aarch64' : 'browser-x86_64';
const executable = fileURLToPath(new URL('../' + folder + '/chrome-headless-shell', import.meta.url));

function setupError(error) {
  const message = String(error?.message);
  const missing = message.match(/(lib[\w.+-]+\.so[.\d]*): cannot open shared object file/);
  if (missing) return 'Chromium needs ' + missing[1] + '. Install the Chromium system libraries on this host.';
  if (/sandbox|namespace|zygote|Operation not permitted/i.test(message))
    return 'Chromium cannot start its sandbox. Check the host’s user namespace and AppArmor policy.';
  return 'Bundled Chromium could not start. Update this host and check its browser dependencies.';
}

const viewport = { width: 1280, height: 800 };
const sites = [undefined, 'None', 'Lax', 'Strict'];
const expiresIn = 10000;
class BrowserBusy extends Error {}
const json = value => ({ content: [{ type: 'text', text: JSON.stringify(value) }] });
const web = url => /^https?:$/.test(new URL(url).protocol) || url === 'about:blank';
const key = c => JSON.stringify([c.domain, c.path, c.name]);

export async function launchBrowser(executablePath, prefix = 'live-') {
  const browser = await chromium.launch({ executablePath, chromiumSandbox: true, headless: true,
    env: Object.fromEntries(['HOME', 'PATH', 'LANG', 'TMPDIR'].filter(k => process.env[k]).map(k => [k, process.env[k]])) });
  const context = await browser.newContext({ viewport, serviceWorkers: 'block' });
  const tabs = new Map();
  const downloads = new Map();
  const budgets = new Map();
  let acting = false, controller, pendingInputs = Promise.resolve();
  const active = () => controller && controller.until > Date.now();
  const tabInfo = tab => ({ id: tab.id, title: tab.title, url: tab.page.url() });
  const list = () => [...tabs.values()].map(tabInfo);
  const get = id => {
    const tab = tabs.get(id);
    if (!tab || tab.page.isClosed()) throw new Error('Tab closed. List background tabs again.');
    return tab;
  };

  function register(page) {
    if (tabs.size >= 12) { void page.close().catch(() => {}); return; }
    const tab = { id: prefix + randomUUID(), page, title: '', sequence: 0 };
    tabs.set(tab.id, tab);
    page.on('close', () => {
      tabs.delete(tab.id);
      if (controller?.tab === tab.id) controller = undefined;
      clearTimeout(tab.stop);
      clearTimeout(tab.dialogTimer);
    });
    page.on('domcontentloaded', () => { page.title().then(t => { tab.title = t.slice(0, 300); }).catch(() => {}); });
    page.on('dialog', dialog => {
      const answer = tab.answer;
      if (answer) {
        (answer.accept ? dialog.accept(answer.text) : dialog.dismiss()).catch(() => {});
      } else {
        tab.dialog = dialog;
        const timer = setTimeout(() => {
          if (tab.dialog === dialog) { tab.dialog = undefined; void dialog.dismiss().catch(() => {}); }
        }, 15000).unref();
        tab.dialogTimer = timer;
      }
    });
    return tab;
  }
  context.on('page', register);

  // Hold only the newest frame. Stop capturing shortly after the last viewer leaves.
  async function capture(tab) {
    if (!tab.capture) {
      tab.capture = (async () => {
        const cdp = await context.newCDPSession(tab.page);
        cdp.on('Page.screencastFrame', ({ data, sessionId }) => {
          if (data.length < 900000) { tab.frame = data; tab.sequence++; }
          setTimeout(() => cdp.send('Page.screencastFrameAck', { sessionId }).catch(() => {}), 65).unref();
        });
        await cdp.send('Page.startScreencast', { format: 'jpeg', quality: 60, maxWidth: viewport.width, maxHeight: viewport.height });
        return cdp;
      })();
    }
    clearTimeout(tab.stop);
    tab.stop = setTimeout(() => {
      tab.capture.then(cdp => cdp.detach()).catch(() => {});
      tab.capture = undefined;
      tab.frame = undefined;
    }, 3000).unref();
    await tab.capture;
  }

  async function view({ action, tab: id, sequence, x, y, text }, viewer) {
    if (action === 'list') return { tabs: list() };
    const tab = get(id), page = tab.page;
    const owns = () => active() && controller.viewer === viewer && controller.tab === id;
    if (action === 'take') {
      if (acting || (active() && !owns())) throw new BrowserBusy('The browser is busy. Try again shortly.');
      controller = { viewer, tab: id, until: Date.now() + expiresIn };
    } else if (action === 'release') {
      if (owns()) controller = undefined;
    } else if (action === 'frame') {
      if (owns()) controller.until = Date.now() + expiresIn;
      await capture(tab);
    } else {
      if (!owns()) throw new Error('Take control first.');
      const input = async () => {
        if (!owns()) throw new Error('Control expired.');
        switch (action) {
          case 'move': await page.mouse.move(x, y); break;
          case 'down': case 'up':
            await page.mouse.move(x, y); await page.mouse[action](); break;
          case 'wheel': await page.mouse.wheel(x, y); break;
          case 'text': await page.keyboard.insertText(text); break;
          case 'key': await page.keyboard.press(text); break;
          case 'back': case 'forward': case 'reload':
            await page[{back:'goBack',forward:'goForward',reload:'reload'}[action]]({ waitUntil: 'commit', timeout: 5000 }); break;
          case 'close': await page.close(); break;
          default: throw new Error('Unsupported input.');
        }
      };
      const result = pendingInputs.then(input);
      pendingInputs = result.catch(() => {});
      await result;
    }
    let frame;
    if (action === 'frame' && tab.frame && sequence !== tab.sequence) {
      const now = performance.now();
      for (const [key, record] of budgets) if (now - record.start >= 1000) budgets.delete(key);
      const budget = budgets.get(viewer) ?? { start:now, remaining:owns() ? 2000000 : 1000000 };
      if (budget.remaining >= tab.frame.length && (budgets.has(viewer) || budgets.size < 32)) {
        frame = tab.frame;
        budget.remaining -= frame.length;
        budgets.set(viewer, budget);
      }
    }
    return { controlling: !!owns(), busy: !!active(), url: page.url(), sequence: tab.sequence,
      frame };
  }

  async function agent(input) {
    if (input.action === 'tabs') return json(list().map(({ id, ...info }) => ({ tabId: id, ...info })));
    if (acting) throw new BrowserBusy('The previous browser action is still running. Try again shortly.');
    if (active()) throw new BrowserBusy('Someone has control. Wait until they release the browser.');
    acting = true;
    try {
      await pendingInputs;
      if (input.action === 'open') {
        input.url ??= 'about:blank';
        if (!web(input.url)) throw new Error('Use HTTP(S) or about:blank.');
        if (tabs.size >= 12) throw new Error('Close another background tab first.');
        const page = await context.newPage();
        const tab = [...tabs.values()].find(t => t.page === page);
        try {
          await page.goto(input.url, { waitUntil: 'domcontentloaded', timeout: 20000 });
          return json({ tabId: tab.id, title: await page.title(), url: page.url() });
        } catch (error) { await page.close().catch(() => {}); throw error; }
      }
      const tab = get(input.tabId), { page } = tab;
      if (input.action === 'dialog') {
        const dialog = tab.dialog;
        if (!dialog) throw new Error('There is no pending dialog.');
        clearTimeout(tab.dialogTimer);
        tab.dialog = undefined;
        if (input.accept === false) await dialog.dismiss();
        else await dialog.accept(input.text);
        return json({ handled:true });
      }
      if (input.action === 'close') { await page.close(); return json({closed:true}); }
      if (input.action === 'focus') { await page.bringToFront(); return json(tabInfo(tab)); }
      if (input.action === 'downloads') return json([...downloads.values()].map(d => d.receipt));
      if (input.action === 'read-download') {
        const d = downloads.get(input.id), offset = input.offset ?? 0;
        if (!d || !Number.isSafeInteger(offset) || offset < 0 || offset > d.bytes.length) throw new Error('Unknown download or offset.');
        const bytes = d.bytes.subarray(offset, offset + 384 * 1024);
        return json({ ...d.receipt, offset, data: bytes.toString('base64'), done: offset + bytes.length === d.bytes.length });
      }
      const waitDownload = async () => {
        const download = await page.waitForEvent('download', { timeout: 20000 });
        try {
          const parts = [];
          let size = 0;
          for await (const data of await download.createReadStream()) {
            if ((size += data.length) > 64 * 1024 * 1024) throw new Error('Download too large.');
            parts.push(data);
          }
          const receipt = { id: randomUUID(), name: download.suggestedFilename(), size, status: 'complete' };
          downloads.clear();
          downloads.set(receipt.id, { receipt, bytes: Buffer.concat(parts) });
          return receipt;
        } finally { await download.delete().catch(() => {}); }
      };
      tab.answer = input;
      try { return await browserAction(page, input, waitDownload); }
      finally { tab.answer = undefined; }
    } finally { acting = false; }
  }

  // Keep the exact imported attributes when Chromium normalizes unspecified
  // SameSite, priority and expiry. Never export partitioned cookies.
  const imported = new Map();
  async function cookies() {
    return (await context.cookies()).filter(c => !c.partitionKey).map(c => {
      const original = imported.get(key(c));
      const same = original && original.value === c.value;
      return { name:c.name, value:c.value, domain:c.domain, path:c.path, secure:c.secure, httpOnly:c.httpOnly,
        expires:c.expires < 0 ? undefined : c.expires, sameSite:same && !original.sameSite && c.sameSite === 'Lax' ? 0 : sites.indexOf(c.sameSite),
        priority:same ? original.priority : 1 };
    });
  }
  async function dispatch({ kind, command, viewer, input, setting = [], removing = [] }) {
    switch (kind) {
      case 'view': return { view: await view(command, viewer) };
      case 'agent': return { result: { isError:false, ...await agent(input) } };
      case 'status': return { view: { tabs: list() } };
      case 'read': return { cookies: await cookies() };
      case 'apply': {
        const rejected = new Map();
        for (const c of removing) {
          await context.clearCookies({ name:c.name, domain:c.domain, path:c.path });
          imported.delete(key(c));
        }
        for (const c of setting) {
          const { name, value, domain, path, secure, httpOnly, expires } = c;
          try {
            await context.addCookies([{ name, value, domain, path, secure, httpOnly, expires, sameSite:sites[c.sameSite] }]);
            imported.set(key(c), c);
          } catch {
            rejected.set(key(c), { name, domain, path });
          }
        }
        // Chromium can silently decline a cookie. Missing imports must never
        // turn into apparent sign-outs on the next observation.
        if (setting.length) {
          const seen = new Set((await cookies()).map(key));
          for (const c of setting) {
            if (!seen.has(key(c))) {
              imported.delete(key(c));
              rejected.set(key(c), { name:c.name, domain:c.domain, path:c.path });
            }
          }
        }
        return { rejected: [...rejected.values()] };
      }
      default: throw new Error('Unknown browser command.');
    }
  }
  return { dispatch, close: () => browser.close(), browser };
}

async function run() {
  const lines = createInterface({ input: process.stdin });
  let worker;
  lines.once('close', () => { if (worker) void worker.close(); else process.exit(0); });
  const send = packet => process.stdout.write(JSON.stringify(packet) + '\n');
  let starting;
  for await (const line of lines) {
    const packet = JSON.parse(line);
    starting ??= launchBrowser(executable, process.argv[2]).then(value => {
      worker = value;
      worker.browser.on('disconnected', () => process.exit(0));
      return worker;
    });
    void starting.then(w => w.dispatch(packet)).then(reply => {
      if (Buffer.byteLength(JSON.stringify(reply.result ?? {})) > 1024 * 1024) throw new Error('Browser result too large.');
      send({ id:packet.id, ...reply });
    }).catch(error => {
      // Raw Playwright errors can contain page content and private values.
      send({ id:packet.id, error: !worker ? setupError(error)
        : error instanceof BrowserBusy ? error.message : 'Browser action failed. Check the tab, control and page state.' });
    });
  }
}

if (import.meta.main && process.argv[2] === '--check') {
  try {
    const worker = await launchBrowser(executable);
    try { await worker.dispatch({ kind:'agent', input:{ action:'open', url:'about:blank' } }); }
    finally { await worker.close(); }
  } catch (error) {
    console.log(setupError(error));
    process.exitCode = 1;
  }
} else if (import.meta.main) await run();
