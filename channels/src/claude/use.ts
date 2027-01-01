import { randomUUID } from "node:crypto";
import { mkdirSync, readdirSync, rmSync, writeFileSync } from "node:fs";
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

/** A mark counts while its process or group lives, and when that can't be told. */
function updating(folder: string): boolean {
  let names: string[];
  try {
    names = readdirSync(folder);
  } catch (error) {
    return (error as NodeJS.ErrnoException).code !== "ENOENT";
  }
  return names.some((name) => {
    if (!name.startsWith(MARKS)) return false;
    const holder = Number(name.slice(MARKS.length).split(".")[0]);
    if (!Number.isInteger(holder) || Math.abs(holder) < 2) return true;
    try {
      process.kill(holder, 0);
      return true;
    } catch (error) {
      return (error as NodeJS.ErrnoException).code !== "ESRCH";
    }
  });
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
