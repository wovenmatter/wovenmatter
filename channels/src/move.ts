import { rm } from "node:fs/promises";
import { DatabaseSync } from "node:sqlite";
import { channelPrefix, PURGED_TABLE } from "./storage/registry.ts";

/**
 * Moving one channel to another machine's runtime. Its rows are written out to a database of their
 * own (`exportChannel`) and read into the other machine's database (`importChannel`): every
 * schema object under the channel's own prefix (its Pi Durable session) with its rows, and the
 * channel's rows of the shared tables. Its usage rows stay: the machine they were made on counts
 * them. Each step runs on a connection of its own in one transaction, so the runtime's own
 * connection never holds a half-moved channel.
 */

/** The channel's rows of the shared tables, by the table they are kept in while it moves. */
const SHARED = [
  { table: "channels", moved: "move_channel", key: "id", columns: "id, name, schema_prefix, created_at, deleted_at, profile, pause_goals" },
  {
    table: "channel_threads",
    moved: "move_threads",
    key: "channel_id",
    columns: "channel_id, conversation_id, parent_conversation_id, forked_at_entry, title, created_at, is_pinned",
  },
  { table: "channel_deleted_threads", moved: "move_deleted_threads", key: "channel_id", columns: "channel_id, conversation_id, deleted_at" },
  { table: "channel_memory", moved: "move_memory", key: "channel_id", columns: "channel_id, facts, checkpoint, updated_at" },
  { table: "channel_deliveries", moved: "move_deliveries", key: "channel_id", columns: "id, created_at, accepted, channel_id" },
] as const;

const quoted = (name: string) => `"${name.replaceAll('"', '""')}"`;
/** Tables first, so rows can go in before the indexes and triggers that would act on them. */
const ORDER = "CASE type WHEN 'table' THEN 0 WHEN 'index' THEN 1 ELSE 2 END, name";

type SchemaObject = { type: string; name: string; sql: string };

function objects(db: DatabaseSync, schema: string, prefix: string): SchemaObject[] {
  return db
    .prepare(
      `SELECT type, name, sql FROM ${schema}.sqlite_master WHERE substr(name, 1, ?) = ? AND sql IS NOT NULL ORDER BY ${ORDER}`,
    )
    .all(prefix.length, prefix) as SchemaObject[];
}

function hasTable(db: DatabaseSync, schema: string, name: string): boolean {
  return db.prepare(`SELECT 1 FROM ${schema}.sqlite_master WHERE type = 'table' AND name = ?`).get(name) !== undefined;
}

/** Those of `columns` that `table` has: a database an earlier release wrote has fewer. */
function columnsIn(db: DatabaseSync, schema: string, table: string, columns: string): string[] {
  const has = db.prepare("SELECT name FROM pragma_table_info(?, ?)").all(table, schema).map((row) => row.name);
  return columns.split(", ").filter((column) => has.includes(column));
}

/** Creates `from`'s objects of `prefix` in main and copies their rows. */
function copyObjects(db: DatabaseSync, from: string, prefix: string): void {
  const found = objects(db, from, prefix);
  for (const object of found.filter((entry) => entry.type === "table")) {
    db.exec(object.sql);
    db.exec(`INSERT INTO main.${quoted(object.name)} SELECT * FROM ${from}.${quoted(object.name)}`);
  }
  for (const object of found.filter((entry) => entry.type !== "table")) db.exec(object.sql);
  // AUTOINCREMENT tables go on from where they were, not from their largest row.
  if (hasTable(db, from, "sqlite_sequence") && hasTable(db, "main", "sqlite_sequence")) {
    db.prepare("DELETE FROM main.sqlite_sequence WHERE substr(name, 1, ?) = ?").run(prefix.length, prefix);
    db.prepare(
      `INSERT INTO main.sqlite_sequence (name, seq) SELECT name, seq FROM ${from}.sqlite_sequence WHERE substr(name, 1, ?) = ?`,
    ).run(prefix.length, prefix);
  }
}

/** Drops everything of the channel in main: its own objects and its shared rows. */
function dropChannel(db: DatabaseSync, channelId: string, prefix: string): void {
  const found = objects(db, "main", prefix);
  for (const object of found.filter((entry) => entry.type === "view" || entry.type === "trigger")) {
    db.exec(`DROP ${object.type.toUpperCase()} IF EXISTS ${quoted(object.name)}`);
  }
  for (const object of found.filter((entry) => entry.type === "table")) {
    db.exec(`DROP TABLE IF EXISTS ${quoted(object.name)}`);
  }
  for (const { table, key } of [...SHARED].reverse()) {
    if (hasTable(db, "main", table)) db.prepare(`DELETE FROM ${table} WHERE ${key} = ?`).run(channelId);
  }
}

function open(path: string): DatabaseSync {
  const db = new DatabaseSync(path, { timeout: 30_000 });
  db.exec("PRAGMA foreign_keys = ON;");
  return db;
}

function inTransaction(db: DatabaseSync, body: () => void): void {
  db.exec("BEGIN IMMEDIATE");
  try {
    body();
    db.exec("COMMIT");
  } catch (error) {
    db.exec("ROLLBACK");
    throw error;
  }
}

/** Writes the channel `channelId` of the runtime database `database` to a new database at `out`. */
export async function exportChannel(database: string, channelId: string, out: string): Promise<void> {
  const prefix = channelPrefix(channelId);
  await rm(out, { force: true });
  const db = open(out);
  try {
    db.prepare("ATTACH DATABASE ? AS src").run(database);
    inTransaction(db, () => {
      if (!db.prepare("SELECT 1 FROM src.channels WHERE id = ?").get(channelId)) throw new Error(`no channel ${channelId}`);
      copyObjects(db, "src", prefix);
      for (const { table, moved, key, columns } of SHARED) {
        const present = columnsIn(db, "src", table, columns);
        if (!present.includes(key)) continue;
        // The id is a checked UUID, so it is safe as a literal here.
        db.exec(`CREATE TABLE ${moved} AS SELECT ${present.join(", ")} FROM src.${table} WHERE ${key} = '${channelId}'`);
      }
    });
    db.exec("DETACH DATABASE src");
  } finally {
    db.close();
  }
}

/**
 * Reads a channel written by `exportChannel` into the runtime database `database`, replacing any
 * copy of it already there. Returns the channel's id. Refused for a channel purged here that the library
 * has not been told of: its chats would go with that.
 */
export function importChannel(database: string, file: string): string {
  const db = open(database);
  try {
    db.prepare("ATTACH DATABASE ? AS move").run(file);
    let channelId = "";
    inTransaction(db, () => {
      const row = db.prepare("SELECT id, schema_prefix FROM move.move_channel").get() as
        | { id: string; schema_prefix: string }
        | undefined;
      if (!row) throw new Error("the moved channel is missing");
      channelId = row.id;
      const prefix = channelPrefix(channelId);
      if (row.schema_prefix !== prefix) throw new Error(`channel ${channelId} has an unexpected table prefix`);
      if (hasTable(db, "main", PURGED_TABLE) && db.prepare(`SELECT 1 FROM main.${PURGED_TABLE} WHERE id = ?`).get(channelId)) {
        throw new Error(`channel ${channelId} was deleted for good`);
      }
      dropChannel(db, channelId, prefix);
      copyObjects(db, "move", prefix);
      for (const { table, moved, columns } of SHARED) {
        const shared = columnsIn(db, "move", moved, columns).join(", ");
        if (shared) db.exec(`INSERT OR REPLACE INTO main.${table} (${shared}) SELECT ${shared} FROM move.${moved}`);
      }
      db.prepare("UPDATE channel_deleted_threads SET deleted_at = ? WHERE deleted_at IS NULL").run(Date.now());
    });
    db.exec("DETACH DATABASE move");
    return channelId;
  } finally {
    db.close();
  }
}

/** Removes the channel `channelId` from the runtime database `database` for good: it moved away. */
export function removeChannel(database: string, channelId: string): void {
  const prefix = channelPrefix(channelId);
  const db = open(database);
  try {
    inTransaction(db, () => dropChannel(db, channelId, prefix));
  } finally {
    db.close();
  }
}
