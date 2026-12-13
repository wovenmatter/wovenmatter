import { join } from 'node:path';
import { claudeLimits, claudeStatus } from './claude.mjs';
import { humanMessage } from './rpc.mjs';

// What the server needs from Pi Durable to read this machine's plan limits: a current
// access token for the ChatGPT subscription (renewed first when it has expired, as a chat
// would renew it) and Claude Code's limits. The server reads ChatGPT's limits itself and
// keeps any renewed credential. Each part is null when this machine has no such sign-in.
export async function readLimits({ runtime, credentials }, { dataDirectory, claude = claudeReading }) {
  const [chatgpt, claudeResult] = await Promise.all([
    chatGPTAccess(runtime, credentials),
    claude(join(dataDirectory, 'claude-workspace')),
  ]);
  return { chatgpt, claude: claudeResult };
}

async function chatGPTAccess(runtime, credentials) {
  if (!(await credentials.providers()).includes('openai-codex')) return null;
  try {
    const access = (await runtime.getAuth('openai-codex'))?.auth?.apiKey;
    return access ? { access } : { error: 'The ChatGPT sign-in has no access token. Sign in again.' };
  } catch (error) {
    return { error: humanMessage(error) };
  }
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
