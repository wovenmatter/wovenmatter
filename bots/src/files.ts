import { mkdir, readdir, rm } from "node:fs/promises";
import { join } from "node:path";
import type { RuntimeConfig } from "./config.ts";
import { LocalBotEnvironment } from "./env.ts";
import { openSharedDatabase } from "./storage/database.ts";
import { BotRegistry } from "./storage/registry.ts";

export type FilesAction = "export" | "import" | "remove";

/**
 * Each bot's files, for a transfer, while the runtime is stopped: `export` writes every bot's
 * folder as `<dir>/<botId>.tar` (a bot with no files gets none); `import` reads those archives
 * back into the bots' folders; `remove` deletes every bot's files. Bots come from the bots
 * folder's database.
 */
export async function botFiles(
  config: RuntimeConfig,
  action: FilesAction,
  dir: string | undefined,
  log: (message: string) => void = (message) => console.error(message),
): Promise<void> {
  if (action === "remove") {
    await rm(config.paths.files, { recursive: true, force: true });
    return;
  }
  if (!dir) throw new Error(`files ${action} needs --dir <folder>`);
  const env = new LocalBotEnvironment(config.paths.files);
  const db = await openSharedDatabase(config.paths.database);
  try {
    const registry = new BotRegistry(db);
    await registry.createTables();
    const ids = [...(await registry.list()), ...(await registry.listDeleted())].map((bot) => bot.id);
    if (action === "export") {
      await mkdir(dir, { recursive: true, mode: 0o700 });
      for (const id of ids) {
        if (await env.exportFiles(id, join(dir, `${id}.tar`))) log(`channel ${id}: files written`);
      }
      return;
    }
    const known = new Set(ids);
    for (const name of await readdir(dir)) {
      const id = name.replace(/\.tar$/, "");
      if (!name.endsWith(".tar") || !known.has(id)) continue;
      await env.importFiles(id, join(dir, name));
      log(`channel ${id}: files read in`);
    }
  } finally {
    await db.close();
  }
}
