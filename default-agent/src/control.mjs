import { mkdir } from 'node:fs/promises';
import { createInterface } from 'node:readline';
import { claudeStatus } from './claude.mjs';
import { ServerCredentials } from './credentials.mjs';
import { catalog, createModels, probeLocalServer, providerList, registerLocalServers } from './models.mjs';
import { readLimits } from './limits.mjs';
import { humanMessage } from './rpc.mjs';
import { updateSDK } from './sdk.mjs';
import { dataDirectory } from './data.mjs';

// One request on stdin, one JSON line with its result or error on stdout, then exit.
export async function runControl(sdkVersion) {
  const data = dataDirectory();
  await mkdir(data, { recursive: true, mode: 0o700 });
  const write = value => new Promise(resolve => process.stdout.write(JSON.stringify(value) + '\n', resolve));
  const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
  const request = await new Promise((resolve, reject) => {
    lines.on('line', line => {
      try { resolve(JSON.parse(line)); } catch {}
    });
    lines.once('close', () => reject(new Error('No request was given.')));
  });
  try {
    const result = await perform(request, { data });
    if (request.action === 'providers') result.sdkVersion = sdkVersion;
    await write({ result });
    process.exit(0);
  } catch (error) {
    await write({ error: humanMessage(error) });
    process.exit(1);
  }
}

async function perform(request, { data }) {
  if (request.action === 'update-sdk') return updateSDK(data);
  if (request.action === 'local-catalogs') {
    // One short-lived process for all the local servers. Each failure preserves only that server's old list.
    return Promise.all(request.servers.map(async ({ url, key }) =>
      probeLocalServer(url, key, { catalogOnly: true }).catch(() => null)));
  }
  if (request.action === 'probe-local-server') return probeLocalServer(request.url, request.key);
  if (request.action === 'limits') return readLimits({ dataDirectory: data });
  // Only the catalog needs credentials and model servers; the server passes them in with the request.
  const credentials = new ServerCredentials({ fetch: async () => ({ credentials: request.credentials ?? {} }) });
  const models = await createModels({ dataDirectory: data, credentials });
  const { runtime } = models;
  registerLocalServers(runtime, request.localServers);
  // With the providers, how Claude Code is signed in here (null when it gave no answer) and
  // as whom, so the server's Claude sign-in follows Claude Code's own.
  if (request.action === 'providers') {
    const claude = await claudeStatus();
    return { providers: providerList(runtime), claudeSignedIn: claude.signedIn ?? null, claudeAccount: claude.signedIn ? claude.account ?? null : null,
      claudeInstalled: claude.installed !== false, claudeAPIKey: claude.apiKey === true };
  }
  if (request.action === 'models') return { models: await catalog(models, { refresh: request.refresh === true }) };
  throw new Error(`Unknown action ${request.action}.`);
}
