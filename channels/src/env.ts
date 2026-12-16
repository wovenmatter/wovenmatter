import { execFile } from "node:child_process";
import { mkdir, readdir, rm } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { promisify } from "node:util";
import type { HarnessOptions } from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";

const run = promisify(execFile);

export type HarnessEnvFactory = NonNullable<HarnessOptions["env"]>;

/**
 * Where a channel's tools run. With one the channel gets Pi Durable's coding tools (bash, read,
 * write, edit), all executing in its folder.
 */
export interface ChannelEnvironmentAdapter {
  /** Makes a new, empty folder for a channel named `name` and returns its path. */
  make(name: string): Promise<string>;
  /** The `HarnessOptions.env` callback for a channel whose folder is `folder`. */
  harnessEnv(folder: string): HarnessEnvFactory;
  /** Removes a channel's folder; false when it is not one `make` made here. A missing folder is fine. */
  remove(folder: string): Promise<boolean>;
  /** Writes the folder's files as a tar archive at `path`. False when it has none. */
  exportFiles(folder: string, path: string): Promise<boolean>;
  /** Puts the files of an archive written by `exportFiles` in the folder. */
  importFiles(folder: string, path: string): Promise<void>;
}

/** A channel's name as a folder name: no "/" or ":", and short enough for any file system. */
function folderName(name: string): string {
  let base = name.replaceAll("/", "-").replaceAll(":", "-");
  // 200 bytes leaves room for " 1000" within the usual 255.
  while (Buffer.byteLength(base) > 200) base = [...base].slice(0, -1).join("");
  return base;
}

/**
 * Channels' tools run directly on this machine as the user, like a Pi Durable session's, each
 * channel in a folder of its own in `root`: `Channels` in the place Woven Matter makes new
 * projects' folders.
 * Nothing is isolated: tools see the user's files and programs and inherit this process's
 * environment.
 */
export class LocalChannelEnvironment implements ChannelEnvironmentAdapter {
  readonly #root: string;

  constructor(root: string) {
    this.#root = resolve(root);
  }

  /** `<root>/<name>`, with a number added when that name is taken, like a new project's folder. */
  async make(name: string): Promise<string> {
    const base = folderName(name);
    await mkdir(this.#root, { recursive: true });
    for (let attempt = 1; attempt <= 1000; attempt++) {
      const folder = join(this.#root, attempt === 1 ? base : `${base} ${attempt}`);
      try {
        await mkdir(folder);
        return folder;
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
      }
    }
    throw new Error(`could not make a folder for ${name} in ${this.#root}`);
  }

  harnessEnv(folder: string): HarnessEnvFactory {
    return async (target) => {
      await mkdir(folder, { recursive: true });
      return new NodeExecutionEnv({ cwd: target.cwd ?? folder });
    };
  }

  /** Only a folder directly in the root, where `make` puts them, is ever removed. */
  async remove(folder: string): Promise<boolean> {
    if (dirname(resolve(folder)) !== this.#root) return false;
    await rm(folder, { recursive: true, force: true });
    return true;
  }

  async exportFiles(folder: string, path: string): Promise<boolean> {
    // A folder that is gone has nothing to move; one that cannot be read fails the move.
    const entries = await readdir(folder).catch((error: NodeJS.ErrnoException) => {
      if (error.code === "ENOENT") return [];
      throw error;
    });
    if (!entries.length) return false;
    // A Mac's tar would add its own metadata, which a Linux host reads as extra files.
    const mac = process.platform === "darwin" ? ["--no-mac-metadata", "--no-xattrs"] : [];
    await run("tar", ["-cf", path, ...mac, "-C", folder, "."]);
    return true;
  }

  async importFiles(folder: string, path: string): Promise<void> {
    await mkdir(folder, { recursive: true });
    await run("tar", ["-xpf", path, "-C", folder]);
  }
}
