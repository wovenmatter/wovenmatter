import { join } from 'node:path';
import { claudeLimits, claudeStatus } from './claude.mjs';
import { humanMessage } from './rpc.mjs';

// What the server needs from Pi Durable to read this machine's plan limits: Claude Code's
// limits, which only its SDK reads, or null when Claude Code is not signed in here. The server
// reads the others itself. Claude Code is given up on after `claudeWait`, well before the
// server stops waiting for the answer.
export async function readLimits({ dataDirectory, claude = claudeReading, claudeWait = 20000 }) {
  let timer;
  const late = new Promise(resolve => {
    timer = setTimeout(() => resolve({ email: null, error: `Claude Code did not answer within ${claudeWait / 1000} seconds.` }), claudeWait);
  });
  const reading = await Promise.race([claude(join(dataDirectory, 'claude-workspace')), late]).finally(() => clearTimeout(timer));
  return { claude: reading };
}

async function claudeReading(workspace) {
  const status = await claudeStatus();
  if (status.signedIn === false) return null;
  try {
    return await claudeLimits(workspace);
  } catch (error) {
    return { email: status.account ?? null, error: humanMessage(error) };
  }
}
