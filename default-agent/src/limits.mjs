import { join } from 'node:path';
import { claudeLimits, claudeStatus } from './claude.mjs';
import { humanMessage } from './rpc.mjs';

// A reading that leaves out part of who it is for takes it from the sign-in's status, unless
// the two name different accounts.
function named(reading, account) {
  const agree = field => !reading[field] || !account[field] || reading[field].toLowerCase() === account[field].toLowerCase();
  if (!reading || !agree('email') || !agree('organization')) return reading;
  return { ...reading, email: reading.email || account.email, organization: reading.organization || account.organization };
}

// What the server needs from Pi Durable to read this machine's plan limits: Claude Code's
// limits, which only its SDK reads, or null when Claude Code is not signed in here. The server
// reads the others itself. Claude Code is given up on after `claudeWait`, well before the
// server stops waiting for the answer. A failure names the account Claude Code is signed in
// as, once it said: the Usage page leaves out a failure that names no one.
export async function readLimits({ dataDirectory, status = claudeStatus, claude = claudeLimits, claudeWait = 20000 }) {
  let account = { email: null, organization: null };
  const read = async () => {
    const found = await status();
    if (found.signedIn === false) return null;
    account = { email: found.account ?? null, organization: found.organization ?? null };
    try {
      return named(await claude(join(dataDirectory, 'claude-workspace')), account);
    } catch (error) {
      return { ...account, error: humanMessage(error) };
    }
  };
  let timer;
  const late = new Promise(resolve => {
    timer = setTimeout(() => resolve({ ...account, error: `Claude Code did not answer within ${claudeWait / 1000} seconds.` }), claudeWait);
  });
  return { claude: await Promise.race([read(), late]).finally(() => clearTimeout(timer)) };
}
