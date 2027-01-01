// Pi Durable for Woven Matter. `node src/main.mjs` serves one session's ACP
// agent on stdio; `node src/main.mjs --control` answers one settings request.
if (process.argv.includes('--control')) await (await import('./control.mjs')).runControl();
else await (await import('./agent.mjs')).runAgent();
