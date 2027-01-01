import { randomUUID } from 'node:crypto';
import { mkdirSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';

// Claude Code is shared with every Woven Matter server here, which may replace it for an update. Each
// use of it leaves a file in a folder they all read, `claude.use.<process id>.<id>`. A server that
// replaces it leaves `claude.updating.<process id>.<id>`, and the updater it runs one with its process
// group's id, negative (`CLIUpdates` in the server). A use is left first and a mark looked for after,
// and the server does the reverse, so one always sees the other.

const folderHere = () => process.env.WOVEN_CLI_UPDATES;
const marks = 'claude.updating.';

// A mark counts while its process or group lives, and when that can't be told.
function updating(folder) {
  let names;
  try { names = readdirSync(folder); } catch (error) { return error.code !== 'ENOENT'; }
  return names.some(name => {
    if (!name.startsWith(marks)) return false;
    const holder = Number(name.slice(marks.length).split('.')[0]);
    if (!Number.isInteger(holder) || Math.abs(holder) < 2) return true;
    try { process.kill(holder, 0); return true; } catch (error) { return error.code !== 'ESRCH'; }
  });
}

// A use of Claude Code, as a function that ends it, or undefined while it is being replaced. Without
// the folder, or when it can't be written, no server can begin an update either.
export function useClaudeNow(folder = folderHere()) {
  if (!folder) return () => {};
  let file = join(folder, `claude.use.${process.pid}.${randomUUID()}`);
  try {
    mkdirSync(folder, { recursive: true, mode: 0o700 });
    writeFileSync(file, '', { flag: 'wx', mode: 0o600 });
  } catch { file = undefined; }
  const end = () => { if (file) rmSync(file, { force: true }); file = undefined; };
  if (!updating(folder)) return end;
  end();
}

// The same, once it is not being replaced, or a throw as soon as `signal` fires. Ask for it before
// looking Claude Code up.
export async function useClaude({ signal, folder = folderHere() } = {}) {
  for (;;) {
    signal?.throwIfAborted();
    const end = useClaudeNow(folder);
    if (end) return end;
    await wait(250, undefined, { signal });
  }
}
