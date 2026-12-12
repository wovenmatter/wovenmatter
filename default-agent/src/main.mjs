// Pi Durable for Woven Matter. `node src/main.mjs` serves one session's ACP
// agent on stdio; `node src/main.mjs --control` answers one settings request.
import { useInstalledSDK } from './sdk.mjs';

// Before anything loads the SDK, so an update installed with `update-sdk` is used.
useInstalledSDK();
if (process.argv.includes('--control')) await (await import('./control.mjs')).runControl();
else await (await import('./agent.mjs')).runAgent();
