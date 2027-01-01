import { randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Claude Code is shared with every Woven Matter server here, which may replace it for an update.
 * Each use of it leaves a file in a folder they all read, `claude.use.<process id>.<id>`, and a
 * server that replaces it leaves `claude.updating` with its own process id (`CLIUpdates` in the
 * server). A use is left first and the mark looked for after, and the server does the reverse, so
 * one always sees the other. Pi Durable does the same (`default-agent/src/claude-use.mjs`).
 */

/** A mark left by a server that died counts for nothing. */
function updating(folder: string): boolean {
  const mark = join(folder, "claude.updating");
  try {
    const pid = Number(readFileSync(mark, "utf8"));
    if (!(pid > 0) || Date.now() - statSync(mark).mtimeMs > 900_000) return false;
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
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

/** A use of Claude Code, once it is not being replaced. Ask for it before looking Claude Code up. */
export async function useClaude(folder = process.env.WOVEN_CLI_UPDATES): Promise<() => void> {
  if (!folder) return () => {};
  for (;;) {
    const end = useClaudeNow(folder);
    if (end) return end;
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
}
