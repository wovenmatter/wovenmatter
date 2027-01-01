import { randomUUID } from 'node:crypto';
import { mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Claude Code is shared with every Woven Matter server here, which may replace it for an update. Each
// use of it leaves a file in a folder they all read, `claude.use.<process id>.<id>`, and a server that
// replaces it leaves `claude.updating` with its own process id (`CLIUpdates` in the server). A use is
// left first and the mark looked for after, and the server does the reverse, so one always sees the other.

const folderHere = () => process.env.WOVEN_CLI_UPDATES;

// A mark left by a server that died counts for nothing.
function updating(folder) {
  const mark = join(folder, 'claude.updating');
  try {
    const pid = Number(readFileSync(mark, 'utf8'));
    if (!(pid > 0) || Date.now() - statSync(mark).mtimeMs > 900000) return false;
    process.kill(pid, 0);
    return true;
  } catch (error) { return error.code === 'EPERM'; }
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

// The same, once it is not being replaced. Ask for it before looking Claude Code up.
export async function useClaude(folder = folderHere()) {
  for (;;) {
    const end = useClaudeNow(folder);
    if (end) return end;
    await new Promise(resolve => setTimeout(resolve, 250));
  }
}
