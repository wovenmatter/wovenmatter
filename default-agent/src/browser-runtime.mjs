// The Woven MCP's browser tool for one action on one embedded CEF page. The
// app runs this with the bundled Node and relays CDP between it and the page
// over stdio; CEF never opens a debugging port. Playwright connects to a
// private loopback WebSocket that exposes only that page.
//
// stdin: one line {target: {id, url, title}, version, input}, then
// {native: <CDP message from the page>} lines.
// stdout: {cdp: <CDP message for the page>} lines, then {result} or {error}.
import { browserAction } from './browser-action.mjs';
import { chromium } from 'playwright-core';
import { WebSocketServer } from 'ws';
import { randomUUID } from 'node:crypto';
import { createInterface } from 'node:readline';

async function createCEFBridge({ target, version, sendNative, receiveNative }) {
  const token = randomUUID(), sessionId = 'woven-page';
  const server = new WebSocketServer({ host: '127.0.0.1', port: 0, maxPayload: 4 * 1024 * 1024 });
  await new Promise((resolve, reject) => { server.once('listening', resolve); server.once('error', reject); });
  let peer, nextId = 0, utilityWorld;
  const calls = new Map();
  const info = { targetId: target.id, type: 'page', title: target.title, url: target.url, attached: true, browserContextId: 'woven-context' };
  const unsubscribe = receiveNative(message => {
    if (message.method === 'Runtime.executionContextCreated' && message.params.context.name === '__woven_utility_world') {
      message = { ...message, params: { ...message.params, context: { ...message.params.context, name: utilityWorld } } };
    }
    if (message.id !== undefined) {
      const call = calls.get(message.id);
      if (!call) return;
      calls.delete(message.id);
      if (call.resolve) { if (message.error) call.reject(new Error(message.error.message)); else call.resolve(message.result); return; }
      if (peer?.readyState !== 1) return;
      peer.send(JSON.stringify({ ...message, id: call.id, ...(call.sessionId ? { sessionId: call.sessionId } : {}) }));
    } else if (peer?.readyState === 1) peer.send(JSON.stringify({ ...message, sessionId: message.sessionId ?? sessionId }));
  });
  server.on('connection', (socket, request) => {
    if (peer || request.url !== '/' + token) { socket.close(1008); return; }
    peer = socket;
    socket.on('message', bytes => {
      let message;
      try { message = JSON.parse(bytes.toString()); } catch { socket.close(1008); return; }
      const { id, method, params = {}, sessionId: incomingSession } = message;
      const reply = result => socket.send(JSON.stringify({ id, result, ...(incomingSession ? { sessionId: incomingSession } : {}) }));
      if (!incomingSession) {
        if (method === 'Browser.getVersion') return reply({ protocolVersion: '1.3', product: 'Chrome/' + version, revision: '', userAgent: 'WovenMatter/CEF (Macintosh)' });
        if (method === 'Target.getTargetInfo') return reply({ targetInfo: info });
        if (method === 'Target.getTargets') return reply({ targetInfos: [info] });
        if (method === 'Target.setAutoAttach') {
          if (params.autoAttach) socket.send(JSON.stringify({ method: 'Target.attachedToTarget', params: { sessionId, targetInfo: info, waitingForDebugger: false } }));
          return reply({});
        }
        // The app owns download destinations and completion, not Playwright.
        if (method === 'Browser.setDownloadBehavior') return reply({});
        return socket.send(JSON.stringify({ id, error: { code: -32601, message: 'This connection controls one embedded page.' } }));
      }
      const nativeId = ++nextId;
      if (params.worldName?.startsWith('__playwright_utility_world_')) {
        utilityWorld = params.worldName; params.worldName = '__woven_utility_world';
      }
      calls.set(nativeId, { id, sessionId: incomingSession });
      sendNative({ id: nativeId, method, params, ...(incomingSession === sessionId ? {} : { sessionId: incomingSession }) });
    });
  });
  return {
    endpoint: `ws://127.0.0.1:${server.address().port}/${token}`,
    setTargetId: id => { info.targetId = id; },
    command: (method, params) => new Promise((resolve, reject) => {
      const id = ++nextId; calls.set(id, { resolve, reject }); sendNative({ id, method, params });
    }),
    close: async () => { unsubscribe(); peer?.terminate(); await new Promise(resolve => server.close(resolve)); }
  };
}

const write = packet => process.stdout.write(JSON.stringify(packet) + '\n');
const lines = createInterface({ input: process.stdin });
const inputClosed = new Promise(resolve => lines.once('close', resolve));
const listeners = new Set();
const first = await new Promise(resolve => lines.once('line', line => resolve(JSON.parse(line))));
lines.on('line', line => { try { const packet = JSON.parse(line); if (packet.native) for (const listener of listeners) listener(packet.native); } catch {} });
const bridge = await createCEFBridge({ ...first, sendNative: cdp => write({ cdp }), receiveNative: listener => { listeners.add(listener); return () => listeners.delete(listener); } });
let browser;
try {
  if (first.input.action === 'dialog') {
    // An open JavaScript dialog blocks the page, so answer it without Playwright.
    await bridge.command('Page.handleJavaScriptDialog', { accept: first.input.accept ?? true, promptText: first.input.text });
    write({ result: { content: [{ type: 'text', text: 'Browser dialog handled.' }] } });
  } else {
    // Chromium identifies the main frame by its native target ID. A UI tab UUID
    // cannot substitute for this: Playwright would lose the utility context.
    const { frameTree } = await bridge.command('Page.getFrameTree', {});
    bridge.setTargetId(frameTree.frame.id);
    browser = await chromium.connectOverCDP(bridge.endpoint, { noDefaults: true, timeout: 15000 });
    const page = browser.contexts()[0]?.pages()[0];
    if (!page) throw new Error('The embedded page is unavailable.');
    // Playwright normally dismisses dialogs. `accept` answers a site's
    // confirmation or prompt raised by this same action.
    page.on('dialog', dialog => {
      (first.input.accept ? dialog.accept(first.input.text) : dialog.dismiss()).catch(() => {});
    });
    const waitDownload = () => new Promise((resolve, reject) => {
      const listener = message => {
        if (message.method !== 'Woven.downloadComplete') return;
        clearTimeout(timer); listeners.delete(listener); resolve(message.params);
      };
      const timer = setTimeout(() => { listeners.delete(listener); reject(new Error('Download timed out.')); }, 20000);
      listeners.add(listener);
    });
    write({ result: await browserAction(page, first.input, waitDownload) });
  }
} catch (error) {
  write({ error: String(error?.message ?? error).slice(0, 2000) });
} finally {
  // CEF may send more events after the result and before the app reads it.
  // The app detaches the page and closes stdin once it has the result.
  await inputClosed;
  await browser?.close().catch(() => {});
  await bridge.close(); lines.close();
}
