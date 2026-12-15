#!/usr/bin/env node
// codex-acp sets approvalPolicy on every turn, overriding even CODEX_CONFIG.
// In Full access, "never" can discard app access requests before ACP sees
// them. Let MCP ask, leaving every other approval category and the sandbox
// alone. The adapter still handles all replies, including refusals.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { pipeline } from 'node:stream/promises';

function request(line) {
  if (!line.includes('turn/start')) return line;
  let message;
  try { message = JSON.parse(line); } catch { return line; }
  const { method, params } = message;
  if (method !== 'turn/start' || params?.approvalPolicy !== 'never'
      || params.sandboxPolicy?.type !== 'dangerFullAccess' || params.approvalsReviewer !== 'user') return line;
  params.approvalPolicy = { granular: {
    mcp_elicitations: true, request_permissions: false, rules: false, sandbox_approval: false, skill_approval: false,
  } };
  return JSON.stringify(message);
}

const { WOVEN_CODEX_CLI: cli, ...env } = process.env;
const args = process.argv.slice(2);
const filter = args[0] === 'app-server';
const child = spawn(cli, args, { env: { ...env, CODEX_PATH: cli }, stdio: [filter ? 'pipe' : 'inherit', 'inherit', 'inherit'] });
for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, () => child.kill(signal));
child.on('exit', (code, signal) => {
  if (signal) {
    process.removeAllListeners(signal);
    process.kill(process.pid, signal);
  } else process.exit(code);
});

if (filter) {
  try {
    await pipeline(process.stdin, async function* (input) {
      for await (const line of createInterface({ input, crlfDelay: Infinity })) yield request(line) + '\n';
    }, child.stdin);
  } catch (error) {
    if (error.code !== 'EPIPE' && error.code !== 'ERR_STREAM_PREMATURE_CLOSE') {
      child.kill();
      throw error;
    }
  }
}
