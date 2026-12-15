import { randomUUID } from 'node:crypto';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { claudeStatus } from './claude.mjs';
import { ServerCredentials, toWire } from './credentials.mjs';
import { catalog, createModels, probeLocalServer, providerList, registerLocalServers, subscriptions } from './models.mjs';
import { readLimits } from './limits.mjs';
import { humanMessage } from './rpc.mjs';
import { updateSDK } from './sdk.mjs';
import { dataDirectory } from './data.mjs';

// One request on stdin, JSON lines on stdout, then exit. Logins can ask questions:
// `{"event":{"prompt":{id,message}}}` is answered with `{"answerTo":id,"answer":…}`.
export async function runControl(sdkVersion) {
  const data = dataDirectory();
  await mkdir(data, { recursive: true, mode: 0o700 });
  const write = value => new Promise(resolve => process.stdout.write(JSON.stringify(value) + '\n', resolve));
  const answers = new Map();
  const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
  // A login ends when the server closes stdin.
  const closed = new Promise(resolve => lines.once('close', resolve));
  const request = await new Promise((resolve, reject) => {
    lines.on('line', line => {
      let message;
      try { message = JSON.parse(line); } catch { return; }
      if (message.answerTo !== undefined) { answers.get(message.answerTo)?.(String(message.answer ?? '')); answers.delete(message.answerTo); }
      else resolve(message);
    });
    lines.once('close', () => reject(new Error('No request was given.')));
  });
  const ask = message => new Promise(resolve => {
    const id = randomUUID();
    answers.set(id, resolve);
    void write({ event: { prompt: { id, message } } });
  });
  try {
    const result = await perform(request, { data, write, ask, closed });
    if (request.action === 'providers') result.sdkVersion = sdkVersion;
    await write({ result });
    process.exit(0);
  } catch (error) {
    await write({ error: humanMessage(error) });
    process.exit(1);
  }
}

async function perform(request, { data, write, ask, closed }) {
  if (request.action === 'update-sdk') return updateSDK(data);
  if (request.action === 'local-catalogs') {
    // One short-lived process for all the local servers. Each failure preserves only that server's old list.
    return Promise.all(request.servers.map(async ({ url, key }) =>
      probeLocalServer(url, key, { catalogOnly: true }).catch(() => null)));
  }
  if (request.action === 'probe-local-server') return probeLocalServer(request.url, request.key);
  // Only the catalog and the limits need credentials and model servers; the server passes them in
  // with the request. A credential renewed meanwhile goes back in the result, for the server to keep.
  const renewed = {};
  const credentials = new ServerCredentials({ fetch: async () => ({ credentials: request.credentials ?? {} }),
    report: async (provider, credential) => { renewed[provider] = credential; } });
  const models = await createModels({ dataDirectory: data, credentials });
  const { runtime } = models;
  if (request.action === 'limits') return { ...await readLimits(models, { dataDirectory: data }), renewed };
  registerLocalServers(runtime, request.localServers);
  // With the providers, whether Claude Code is signed in here (null when it gave no answer) and
  // as whom, so the server's Claude sign-in follows Claude Code's own.
  if (request.action === 'providers') {
    const claude = await claudeStatus();
    return { providers: providerList(runtime), claudeSignedIn: claude.signedIn ?? null, claudeAccount: claude.signedIn ? claude.account ?? null : null };
  }
  if (request.action === 'models') return { models: await catalog(models, { refresh: request.refresh === true }) };
  if (request.action !== 'login') throw new Error(`Unknown action ${request.action}.`);
  if (!subscriptions.some(provider => provider.id === request.provider)) throw new Error('That provider does not sign in with a subscription.');
  // Claude is Claude Code's own sign-in, which the server runs.
  if (request.provider === 'claude-subscription') throw new Error('Claude signs in through Claude Code.');
  const deviceID = await installationID(data);
  const controller = new AbortController();
  // A sign-in gives up after 20 minutes, and a device code gets its full 15 from when it is issued,
  // so the code's own expiry is what the person sees.
  let timer;
  const giveUpIn = minutes => { clearTimeout(timer); timer = setTimeout(() => controller.abort(), minutes * 60 * 1000); };
  giveUpIn(20);
  void closed.then(() => controller.abort());
  let method;
  try {
    const credential = await runtime.login(request.provider, 'oauth', {
      signal: controller.signal,
      prompt: prompt => {
        if (prompt.type !== 'select') return ask(prompt.message);
        method = loginMethod(prompt, { browser: request.browser === true });
        return Promise.resolve(method);
      },
      notify: event => {
        if (event.type === 'auth_url') void write({ event: { url: event.url, instructions: event.instructions ?? 'Open this link to sign in.' } });
        else if (event.type === 'device_code') {
          giveUpIn(16);
          void write({ event: { url: event.verificationUri, code: event.userCode, instructions: 'Open this link and enter the code.' } });
        }
        else if (event.message) void write({ event: { instructions: event.message } });
      },
    }, { getDeviceId: () => deviceID, agentName: 'Woven Matter' });
    return { credential: toWire(credential) };
  } catch (error) {
    throw method === 'device_code' ? deviceCodeFailure(error) : error;
  } finally { clearTimeout(timer); }
}

// ChatGPT's sign-in offers two methods. The browser one returns to a listener on this
// machine, so it is only for a browser here; from anywhere else the device code one runs.
export function loginMethod(prompt, { browser }) {
  const wanted = browser ? 'browser' : 'device_code';
  if (prompt.options?.some(option => option.id === wanted)) return wanted;
  throw new Error(`This sign-in no longer offers the ${browser ? 'browser' : 'device code'} method Woven Matter uses (${prompt.message}).`);
}

// OpenAI turns ChatGPT's device code sign-in on per account (security settings) or per
// workspace (an admin's permissions), and doesn't say how a refusal looks. So a clear refusal
// (pi-ai's "not enabled", a 401 or 403, or an answer saying denied, disabled or not enabled)
// and a code that expires name that setting. Any other failure keeps pi-ai's own explanation.
const deviceCodeSetting = 'Turn on device code sign-in in ChatGPT\'s security settings, or for a workspace account ask its admin to allow it in the workspace permissions. Then sign in again.';
export function deviceCodeFailure(error) {
  const message = error instanceof Error ? error.message : String(error);
  const status = Number(/status (\d{3})/.exec(message)?.[1]);
  const refused = /device code login is not enabled/i.test(message)
    || (/device (code request|auth) failed/i.test(message) && (status === 401 || status === 403 || /denied|disabled|not[ _]enabled/i.test(message)));
  if (refused) {
    return new Error(`ChatGPT refused the one-time code${status ? ` (status ${status})` : ''}. ${deviceCodeSetting}`, { cause: error });
  }
  if (message === 'Device flow timed out') {
    return new Error(`The one-time code expired before ChatGPT confirmed the sign-in. If ChatGPT wouldn't accept it, device code sign-in may be off. ${deviceCodeSetting}`, { cause: error });
  }
  return error;
}

// A stable identifier for this installation, which some sign-ins send.
async function installationID(data) {
  const file = join(data, 'device-id');
  const saved = (await readFile(file, 'utf8').catch(() => '')).trim();
  if (saved) return saved;
  const id = randomUUID();
  await writeFile(file, id, { mode: 0o600 });
  return id;
}
