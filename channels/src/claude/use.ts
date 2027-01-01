import { randomUUID } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as wait } from "node:timers/promises";

/**
 * Claude Code is shared with every Woven Matter server here, which may replace it for an update.
 * Each use of it leaves a file in a folder they all read, `claude.use.<process id>.<id>`. A server
 * that replaces it leaves `claude.updating.<process id>.<id>`, and the updater it runs one with its
 * process group's id, negative (`CLIUpdates` in the server). A use is left first and a mark looked
 * for after, and the server does the reverse, so one always sees the other. Pi Durable does the
 * same (`default-agent/src/claude-use.mjs`).
 */
const MARKS = "claude.updating.";

/**
 * A process that has ended stays on Linux, as a zombie, until its parent asks how it ended, which the
 * first process of a container may never do. It runs nothing, and a signal can't tell it from others.
 */
const PROCESSES = process.platform === "linux" ? "/proc" : undefined;
const codeOf = (error: unknown) => (error as NodeJS.ErrnoException).code;

/**
 * Whether a process, or for a negative id anything in that process group, still runs. What can't be
 * told counts as running (`ProcessLife` in the server).
 */
export function runs(holder: number, proc: string | undefined = PROCESSES): boolean {
  try {
    process.kill(holder, 0);
  } catch (error) {
    if (codeOf(error) === "ESRCH") return false;
  }
  // Twice: one can start another, and end, while the list is read.
  return !proc || listed(holder, proc) || listed(holder, proc);
}

function listed(holder: number, proc: string): boolean {
  try {
    // Where other users' processes are hidden, what is missing from the list says nothing.
    readFileSync(`${proc}/1/stat`);
    let ended = false;
    for (const id of holder > 0 ? [String(holder)] : readdirSync(proc).filter((name) => /^\d+$/.test(name))) {
      let stat: string;
      try {
        stat = readFileSync(`${proc}/${id}/stat`, "utf8");
      } catch (error) {
        if (codeOf(error) === "ENOENT" || codeOf(error) === "ESRCH") continue;
        return true;
      }
      // After the name, in parentheses, which can hold anything: its state, its parent and its group.
      const [state = "", , group] = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      if (holder < 0 && Number(group) !== -holder) continue;
      // A program's first thread can end, and look like this, while its others go on.
      if (!["Z", "X", "x"].includes(state) || readdirSync(`${proc}/${id}/task`).length !== 1) return true;
      ended = true;
    }
    return !ended;
  } catch {
    return true;
  }
}

/** A mark counts while its process or group runs, and when that can't be told. */
export function updating(folder: string, read: (folder: string) => string[] = (path) => readdirSync(path)): boolean {
  const gone = new Set<string>();
  for (;;) {
    let names: string[];
    try {
      names = read(folder).filter((name) => name.startsWith(MARKS) && !gone.has(name));
    } catch (error) {
      return codeOf(error) !== "ENOENT";
    }
    for (const name of names) {
      const holder = Number(name.slice(MARKS.length).split(".")[0]);
      const known = Number.isInteger(holder) && Math.abs(holder) > 1 && Math.abs(holder) <= 0x7fffffff;
      if (!known || runs(holder)) return true;
      gone.add(name);
    }
    // A server hands over to its updater, whose mark is there before the server's can count for nothing
    // but may have come after the folder was read. So with one gone, it is read again.
    if (!names.length) return false;
  }
}

/** A use of Claude Code, as a function that ends it, or undefined while it is being replaced. */
function useClaudeNow(folder: string): (() => void) | undefined {
  let file: string | undefined = join(folder, `claude.use.${process.pid}.${randomUUID()}`);
  try {
    mkdirSync(folder, { recursive: true, mode: 0o700 });
    writeFileSync(file, "", { flag: "wx", mode: 0o600 });
  } catch {
    // A folder that can't be written lets no server begin an update either.
    file = undefined;
  }
  const end = () => {
    if (file) rmSync(file, { force: true });
    file = undefined;
  };
  if (!updating(folder)) return end;
  end();
  return undefined;
}

/**
 * A use of Claude Code, once it is not being replaced, or a throw as soon as `signal` fires. Ask for
 * it before looking Claude Code up.
 */
export async function useClaude(
  { signal, folder = process.env.WOVEN_CLI_UPDATES }: { signal?: AbortSignal; folder?: string } = {},
): Promise<() => void> {
  for (;;) {
    signal?.throwIfAborted();
    if (!folder) return () => {};
    const end = useClaudeNow(folder);
    if (end) return end;
    await wait(250, undefined, { signal });
  }
}
