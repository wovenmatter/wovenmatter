import { randomUUID } from 'node:crypto';
import { mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';

// Claude Code is shared with every Woven Matter server here, which may replace it for an update. Each
// use of it leaves a file in a folder they all read, `claude.use.<process id>.<id>`. A server that
// replaces it leaves `claude.updating.<process id>.<id>`, and the updater it runs one with its process
// group's id, negative (`CLIUpdates` in the server). A use is left first and a mark looked for after,
// and the server does the reverse, so one always sees the other.

const folderHere = () => process.env.WOVEN_CLI_UPDATES;
const marks = 'claude.updating.';

// A process that has ended stays on Linux, as a zombie, until its parent asks how it ended, which the
// first process of a container may never do. It runs nothing, and a signal can't tell it from others.
const processes = process.platform === 'linux' ? '/proc' : undefined;

// Whether a process, or for a negative id anything in that process group, still runs. What can't be
// told counts as running (`ProcessLife` in the server).
export function runs(holder, proc = processes) {
  try { process.kill(holder, 0); } catch (error) { if (error.code === 'ESRCH') return false; }
  // Twice: one can start another, and end, while the list is read.
  return !proc || listed(holder, proc) || listed(holder, proc);
}

function listed(holder, proc) {
  try {
    // Where other users' processes are hidden, what is missing from the list says nothing.
    readFileSync(`${proc}/1/stat`);
    let ended = false;
    for (const id of holder > 0 ? [holder] : readdirSync(proc).filter(name => /^\d+$/.test(name))) {
      let stat;
      try { stat = readFileSync(`${proc}/${id}/stat`, 'utf8'); } catch (error) {
        if (error.code === 'ENOENT' || error.code === 'ESRCH') continue;
        return true;
      }
      // After the name, in parentheses, which can hold anything: its state, its parent and its group.
      const [state, , group] = stat.slice(stat.lastIndexOf(')') + 2).split(' ');
      if (holder < 0 && Number(group) !== -holder) continue;
      // A program's first thread can end, and look like this, while its others go on.
      if (!['Z', 'X', 'x'].includes(state) || readdirSync(`${proc}/${id}/task`).length !== 1) return true;
      ended = true;
    }
    return !ended;
  } catch { return true; }
}

// A mark counts while its process or group runs, and when that can't be told.
export function updating(folder, read = readdirSync) {
  const gone = new Set();
  for (;;) {
    let names;
    try { names = read(folder).filter(name => name.startsWith(marks) && !gone.has(name)); } catch (error) { return error.code !== 'ENOENT'; }
    for (const name of names) {
      const holder = Number(name.slice(marks.length).split('.')[0]);
      if (!Number.isInteger(holder) || Math.abs(holder) < 2 || Math.abs(holder) > 0x7fffffff || runs(holder)) return true;
      gone.add(name);
    }
    // A server hands over to its updater, whose mark is there before the server's can count for nothing
    // but may have come after the folder was read. So with one gone, it is read again.
    if (!names.length) return false;
  }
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
