import { execFile } from "node:child_process";
import { mkdir, readdir, rm } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";
import type { HarnessOptions } from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";

const run = promisify(execFile);

export type HarnessEnvFactory = NonNullable<HarnessOptions["env"]>;

/**
 * Where a bot's tools run. With an adapter the bot gets Pi Durable's coding tools (bash, read,
 * write, edit), all executing in that environment.
 */
export interface BotEnvironmentAdapter {
  /** The `HarnessOptions.env` callback for one bot. */
  harnessEnv(botId: string): HarnessEnvFactory;
  /** The bot's own folder, its tools' working directory. */
  folder(botId: string): string;
  /** A soft delete: release what the bot holds while it runs. Never removes its files. */
  dispose(botId: string): Promise<void>;
  /** The user purged a deleted bot: remove its files. A missing folder is fine. */
  purge(botId: string): Promise<void>;
  /** Write the bot's files as a tar archive at `path`. False when it has none. */
  exportFiles(botId: string, path: string): Promise<boolean>;
  /** Replace the bot's files with those of an archive written by `exportFiles`. */
  importFiles(botId: string, path: string): Promise<void>;
}

/**
 * Bots' tools run directly on this machine as the user, like a Pi Durable session's, each bot in
 * its own folder `<files>/<botId>`. Nothing is isolated: tools see the user's files and programs
 * and inherit this process's environment.
 */
export class LocalBotEnvironment implements BotEnvironmentAdapter {
  readonly #files: string;

  constructor(files: string) {
    this.#files = files;
  }

  folder(botId: string): string {
    if (!/^[A-Za-z0-9_-]+$/.test(botId)) throw new Error(`invalid channel id: ${botId}`);
    return join(this.#files, botId);
  }

  async #ensure(botId: string): Promise<string> {
    const folder = this.folder(botId);
    await mkdir(this.#files, { recursive: true, mode: 0o700 });
    await mkdir(folder, { recursive: true, mode: 0o700 });
    return folder;
  }

  harnessEnv(botId: string): HarnessEnvFactory {
    return async (target) => new NodeExecutionEnv({ cwd: target.cwd ?? (await this.#ensure(botId)) });
  }

  async dispose(): Promise<void> {}

  async purge(botId: string): Promise<void> {
    await rm(this.folder(botId), { recursive: true, force: true });
  }

  async exportFiles(botId: string, path: string): Promise<boolean> {
    const folder = this.folder(botId);
    const entries = await readdir(folder).catch(() => []);
    if (!entries.length) return false;
    // A Mac's tar would add its own metadata, which a Linux host reads as extra files.
    const mac = process.platform === "darwin" ? ["--no-mac-metadata", "--no-xattrs"] : [];
    await run("tar", ["-cf", path, ...mac, "-C", folder, "."]);
    return true;
  }

  async importFiles(botId: string, path: string): Promise<void> {
    await this.purge(botId);
    const folder = await this.#ensure(botId);
    await run("tar", ["-xpf", path, "-C", folder]);
  }
}
