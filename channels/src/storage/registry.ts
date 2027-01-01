import { randomUUID } from "node:crypto";
import { validateSqliteSchemaPrefix } from "@earendil-works/chord/sqlite";
import type { SqliteDatabase, SqliteExecutor } from "@earendil-works/pi-durable/storage/sqlite";
import type { LimitEntry } from "../limits.ts";
import type { ModelCallUsage } from "../usage.ts";
import type { CarriedLayout } from "../protocol.ts";

/** Shared tables. Channel tables all start with `channel_<32 hex>_`, so these can never collide. */
export const DELIVERIES_TABLE = "channel_deliveries";
/** For claims from before they named their channel. A channel's go with it when it is purged. */
const DELIVERY_RETENTION_MS = 30 * 24 * 60 * 60 * 1000;

export const CHANNELS_TABLE = "channels";
/**
 * Earlier releases kept the sidebar's groups and order here; the library keeps them now
 * (`channels.layout`). Read once to carry them over.
 */
const GROUPS_TABLE = "channel_groups";
const ORDER_TABLE = "channel_order";
export const THREADS_TABLE = "channel_threads";
/**
 * Threads the user deleted. Pi Durable cannot delete a conversation, so its entries stay; this
 * keeps startup reconciliation from adopting the ownerless fork as a thread again, and every push
 * to the library names them (`MirrorChannel.deletedThreads`), so its copies go too.
 */
export const DELETED_THREADS_TABLE = "channel_deleted_threads";
/** Channels the user purged that the library has not been told of yet. */
export const PURGED_TABLE = "channel_purged";
/** Free-text notes, e.g. the user's plans and comfort spend (`account`), which every channel reads. */
export const NOTES_TABLE = "channel_notes";
/** The `channel_notes` records of what channels call the user and of the account notes, as earlier releases kept them. */
export const USER_NAME = "user.name";
export const ACCOUNT_NOTE = "account";
/** The `channel_notes` record naming the person's first channel, which onboarding greets with. */
export const FIRST_CHANNEL_NOTE = "firstChannel";
/** Marked main-model usage limits (`ModelAvailability`), so they outlive a restart. */
export const LIMITS_TABLE = "channel_limits";
/** Each channel's extracted memory (one fact per line) and its extraction checkpoint. */
export const MEMORY_TABLE = "channel_memory";
/**
 * Model calls made outside a conversation's own entries (memory extraction, compaction),
 * one row each, with the conversation they were for. The server
 * counts usage from these and the entries.
 */
export const USAGE_TABLE = "channel_usage";
/** Tries of one usage save before it is given up. */
const USAGE_ATTEMPTS = 3;

/** A channel's memory: facts oldest first, and the newest entry id extraction has read. */
export type ChannelMemory = {
  readonly facts: readonly string[];
  /** Entry ids are per channel session and only grow, so one checkpoint covers every conversation. */
  readonly checkpoint: number;
  readonly updatedAt?: string;
};

export type ChannelRecord = {
  readonly id: string;
  readonly name: string;
  /** Table prefix of this channel's Pi Durable session, `channel_<id without dashes>_`. */
  readonly prefix: string;
  readonly createdAt: string;
  /** The model profile the channel runs (`[profiles.<id>]`); unset: the default profile. */
  readonly profile?: string;
  /** The channel's own folder, its tools' working directory; unset until it is made. */
  readonly folder?: string;
};

/** A soft-deleted channel, as listed in Settings → Channels → Deleted channels. */
export type DeletedChannelRecord = ChannelRecord & { readonly deletedAt: string };

export type ThreadRecord = {
  readonly channelId: string;
  readonly conversationId: number;
  readonly parentConversationId: number;
  /** Entry the thread was forked at; the thread inherits context up to and including it. */
  readonly forkedAt: number;
  /**
   * Generated from the thread's first message (`[models.titles]`); "" until then. Metadata only:
   * thread listing and search use it, the UI never shows it, and nothing renames a thread.
   */
  readonly title: string;
  readonly createdAt: string;
  readonly pinned?: true;
};

type ChannelRow = {
  id: string;
  name: string;
  schema_prefix: string;
  created_at: string;
  profile: string | null;
  folder: string | null;
};
/** The columns of `CHANNELS_TABLE` as `b`. */
const CHANNEL_COLUMNS = "b.id, b.name, b.schema_prefix, b.created_at, b.profile, b.folder";
/** Oldest first; the sidebar's order is the library's (`channels.layout`). */
const BY_AGE = "b.created_at, b.id";
type ThreadRow = {
  channel_id: string;
  conversation_id: number;
  parent_conversation_id: number;
  forked_at_entry: number;
  title: string;
  created_at: string;
  is_pinned: number;
};

const CHANNEL_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** Per-channel table prefix, mirroring Woven's `wm_pi_<id>_`. */
export function channelPrefix(channelId: string): string {
  if (!CHANNEL_ID.test(channelId)) throw new Error(`invalid channel id ${JSON.stringify(channelId)}`);
  const prefix = `channel_${channelId.replaceAll("-", "")}_`;
  validateSqliteSchemaPrefix(prefix);
  return prefix;
}

function toChannel(row: ChannelRow): ChannelRecord {
  return {
    id: row.id,
    name: row.name,
    prefix: row.schema_prefix,
    createdAt: row.created_at,
    ...(row.profile ? { profile: row.profile } : {}),
    ...(row.folder ? { folder: row.folder } : {}),
  };
}

function toThread(row: ThreadRow): ThreadRecord {
  return {
    channelId: row.channel_id,
    conversationId: row.conversation_id,
    parentConversationId: row.parent_conversation_id,
    forkedAt: row.forked_at_entry,
    title: row.title,
    createdAt: row.created_at,
    ...(row.is_pinned === 1 ? { pinned: true as const } : {}),
  };
}

/** Names of every schema object owned by one prefix. */
export async function prefixedObjects(
  db: SqliteExecutor,
  prefix: string,
): Promise<{ type: string; name: string }[]> {
  return db.all<{ type: string; name: string }>(
    "SELECT type, name FROM sqlite_master WHERE substr(name, 1, ?) = ? AND name NOT LIKE 'sqlite_%' ORDER BY type, name",
    prefix.length,
    prefix,
  );
}

/** Stored facts are one per line. */
const splitFacts = (text: string) => text.split("\n").filter((fact) => fact.trim());

async function writeMemory(
  db: SqliteExecutor,
  channelId: string,
  facts: readonly string[],
  checkpoint: number,
  at: string,
): Promise<void> {
  await db.run(
    `INSERT INTO ${MEMORY_TABLE} (channel_id, facts, checkpoint, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT(channel_id) DO UPDATE SET facts = excluded.facts, checkpoint = excluded.checkpoint, updated_at = excluded.updated_at`,
    channelId,
    facts.join("\n"),
    checkpoint,
    at,
  );
}

async function insertChannel(db: SqliteExecutor, record: ChannelRecord): Promise<void> {
  await db.run(
    `INSERT INTO ${CHANNELS_TABLE} (id, name, schema_prefix, created_at, profile, folder) VALUES (?, ?, ?, ?, ?, ?)`,
    record.id,
    record.name,
    record.prefix,
    record.createdAt,
    record.profile ?? null,
    record.folder ?? null,
  );
}

/** The channels registry plus thread metadata, in the shared database. */
export class ChannelRegistry {
  readonly #db: SqliteDatabase;

  readonly #usageWrites = new Set<Promise<void>>();

  constructor(db: SqliteDatabase) {
    this.#db = db;
  }

  /** Creates the shared tables and their indexes when they are missing. */
  async createTables(): Promise<void> {
    await this.#db.exec(`
      CREATE TABLE IF NOT EXISTS ${DELIVERIES_TABLE} (
        id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, accepted INTEGER NOT NULL DEFAULT 0, channel_id TEXT
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${CHANNELS_TABLE} (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        schema_prefix TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL,
        deleted_at TEXT,
        profile TEXT,
        folder TEXT,
        pause_goals INTEGER
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${THREADS_TABLE} (
        channel_id TEXT NOT NULL REFERENCES ${CHANNELS_TABLE}(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL,
        parent_conversation_id INTEGER NOT NULL,
        forked_at_entry INTEGER NOT NULL,
        title TEXT NOT NULL,
        created_at TEXT NOT NULL,
        is_pinned INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (channel_id, conversation_id)
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${DELETED_THREADS_TABLE} (
        channel_id TEXT NOT NULL REFERENCES ${CHANNELS_TABLE}(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL,
        deleted_at INTEGER,
        PRIMARY KEY (channel_id, conversation_id)
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${PURGED_TABLE} (id TEXT PRIMARY KEY) STRICT;
      CREATE TABLE IF NOT EXISTS ${NOTES_TABLE} (
        name TEXT PRIMARY KEY,
        text TEXT NOT NULL,
        updated_at TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${LIMITS_TABLE} (
        key TEXT PRIMARY KEY,
        entry TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${MEMORY_TABLE} (
        channel_id TEXT PRIMARY KEY,
        facts TEXT NOT NULL,
        checkpoint INTEGER NOT NULL,
        updated_at TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${USAGE_TABLE} (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        call_id TEXT NOT NULL UNIQUE,
        channel_id TEXT NOT NULL,
        conversation_id INTEGER NOT NULL,
        purpose TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        input INTEGER NOT NULL,
        output INTEGER NOT NULL,
        cache_read INTEGER NOT NULL,
        cache_write INTEGER NOT NULL,
        cost REAL NOT NULL,
        response_id TEXT
      ) STRICT;
    `);
    await this.#convertAdminChannel();
    // Earlier releases' channels had no folder of their own; each gets one when it next opens.
    await this.#addColumn(CHANNELS_TABLE, "folder", "TEXT");
    await this.#addColumn(CHANNELS_TABLE, "pause_goals", "INTEGER");
    await this.#addColumn(DELIVERIES_TABLE, "channel_id", "TEXT");
    // Nor did they keep when a thread was deleted: now is the latest it can have been.
    await this.#addColumn(DELETED_THREADS_TABLE, "deleted_at", "INTEGER");
    await this.#db.run(`UPDATE ${DELETED_THREADS_TABLE} SET deleted_at = ? WHERE deleted_at IS NULL`, Date.now());
  }

  async #addColumn(table: string, name: string, type: string): Promise<void> {
    if (await this.#db.get(`SELECT 1 FROM pragma_table_info('${table}') WHERE name = ?`, name)) return;
    await this.#db.exec(`ALTER TABLE ${table} ADD COLUMN ${name} ${type}`);
  }

  /** Records the folder made for a channel. */
  async setFolder(id: string, folder: string): Promise<void> {
    await this.#db.run(`UPDATE ${CHANNELS_TABLE} SET folder = ? WHERE id = ?`, folder, id);
  }

  /** The folder of a channel, live or deleted. */
  async folder(id: string): Promise<string | undefined> {
    const row = await this.#db.get<{ folder: string | null }>(`SELECT folder FROM ${CHANNELS_TABLE} WHERE id = ?`, id);
    return row?.folder ?? undefined;
  }

  /**
   * Earlier releases kept a fixed Admin Channel, told apart by a `kind` column. It becomes an ordinary
   * channel with its name and history: it is noted as the first channel, and the column and its index go,
   * in one transaction.
   */
  async #convertAdminChannel(): Promise<void> {
    await this.#db.transaction(async (tx) => {
      const column = await tx.get<{ name: string }>(
        `SELECT name FROM pragma_table_info('${CHANNELS_TABLE}') WHERE name = 'kind'`,
      );
      if (!column) return;
      const admin = await tx.get<{ id: string }>(`SELECT id FROM ${CHANNELS_TABLE} WHERE kind = 'admin'`);
      if (admin) {
        await tx.run(
          `INSERT OR IGNORE INTO ${NOTES_TABLE} (name, text, updated_at) VALUES (?, ?, ?)`,
          FIRST_CHANNEL_NOTE,
          admin.id,
          new Date().toISOString(),
        );
      }
      await tx.exec(`DROP INDEX IF EXISTS channels_one_admin; ALTER TABLE ${CHANNELS_TABLE} DROP COLUMN kind;`);
    });
  }

  /**
   * Saves one model call made outside a conversation's entries, for `conversationId` of `channelId`,
   * under its own identifier, so a retried save keeps one row. A failed
   * save is tried again a few times. A call that used nothing is not saved.
   */
  recordUsage(channelId: string, conversationId: number, purpose: string, usage: ModelCallUsage): Promise<void> {
    if (!(usage.input || usage.output || usage.cacheRead || usage.cacheWrite || usage.cost)) return Promise.resolve();
    const callId = randomUUID();
    const work = (async () => {
      for (let attempt = 1; ; attempt += 1) {
        try {
          return await this.#insertUsage(callId, channelId, conversationId, purpose, usage);
        } catch (error) {
          if (attempt >= USAGE_ATTEMPTS) throw error;
          await new Promise((resolve) => setTimeout(resolve, 100 * attempt));
        }
      }
    })();
    this.#usageWrites.add(work);
    void work.catch(() => {}).finally(() => this.#usageWrites.delete(work));
    return work;
  }

  /** Resolves once every usage save begun has ended, before the database closes. */
  async usageSaved(): Promise<void> {
    while (this.#usageWrites.size) await Promise.allSettled([...this.#usageWrites]);
  }

  async #insertUsage(callId: string, channelId: string, conversationId: number, purpose: string, usage: ModelCallUsage) {
    await this.#db.run(
      `INSERT OR IGNORE INTO ${USAGE_TABLE} (call_id, channel_id, conversation_id, purpose, created_at, provider, model, input,
        output, cache_read, cache_write, cost, response_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      callId,
      channelId,
      conversationId,
      purpose,
      usage.at,
      usage.provider,
      usage.model,
      usage.input,
      usage.output,
      usage.cacheRead,
      usage.cacheWrite,
      usage.cost,
      usage.responseId ?? null,
    );
  }

  /**
   * False once a delivery id has been accepted. A crash before `acceptDelivery` lets the server's
   * retry through: repeating a message is better than losing it. The claim stays with its channel,
   * also as it moves: a report of long ago can come again after a move.
   */
  async claimDelivery(id: string, channelId: string): Promise<boolean> {
    const now = Date.now();
    await this.#db.run(
      `DELETE FROM ${DELIVERIES_TABLE} WHERE channel_id IS NULL AND created_at < ?`,
      now - DELIVERY_RETENTION_MS,
    );
    const seen = await this.#db.get<{ accepted: number }>(
      `SELECT accepted FROM ${DELIVERIES_TABLE} WHERE id = ?`,
      id,
    );
    if (seen?.accepted === 1) return false;
    await this.#db.run(
      `INSERT OR IGNORE INTO ${DELIVERIES_TABLE} (id, created_at, channel_id) VALUES (?, ?, ?)`,
      id,
      now,
      channelId,
    );
    return true;
  }

  async acceptDelivery(id: string): Promise<void> {
    await this.#db.run(`UPDATE ${DELIVERIES_TABLE} SET accepted = 1 WHERE id = ?`, id);
  }

  async releaseDelivery(id: string): Promise<void> {
    await this.#db.run(`DELETE FROM ${DELIVERIES_TABLE} WHERE id = ?`, id);
  }

  /**
   * The sidebar's groups and order as earlier releases kept them here, to carry over to the
   * library; undefined when there is nothing to carry. A former team member is in its manager's
   * group, as it was shown.
   */
  async carriedLayout(): Promise<CarriedLayout | undefined> {
    const has = async (table: string) =>
      (await this.#db.get(`SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?`, table)) !== undefined;
    if (!(await has(GROUPS_TABLE)) || !(await has(ORDER_TABLE))) return undefined;
    const column = async (name: string) =>
      (await this.#db.get(`SELECT 1 FROM pragma_table_info('${CHANNELS_TABLE}') WHERE name = ?`, name)) !== undefined;
    const groups = await this.#db.all<{ id: string; name: string }>(
      `SELECT id, name FROM ${GROUPS_TABLE} ORDER BY position, id`,
    );
    const order = await this.#db.all<{ channel_id: string }>(`SELECT channel_id FROM ${ORDER_TABLE} ORDER BY position, channel_id`);
    if (!groups.length && !order.length) return undefined;
    const groupOf: Record<string, string> = {};
    if (await column("group_id")) {
      const member = (await column("manager_id"))
        ? `COALESCE((SELECT m.group_id FROM ${CHANNELS_TABLE} m WHERE m.id = b.manager_id), b.group_id)`
        : "b.group_id";
      for (const row of await this.#db.all<{ id: string; group_id: string | null }>(
        `SELECT b.id, ${member} AS group_id FROM ${CHANNELS_TABLE} b`,
      )) {
        if (row.group_id) groupOf[row.id] = row.group_id;
      }
    }
    return { groups, order: order.map((row) => row.channel_id), groupOf };
  }

  /** The library has the layout: the earlier copy here goes. */
  async clearCarriedLayout(): Promise<void> {
    await this.#db.transaction(async (tx) => {
      await tx.run(`DELETE FROM ${ORDER_TABLE}`);
      await tx.run(`DELETE FROM ${GROUPS_TABLE}`);
    });
  }

  /** The first channel's id (live or not), or undefined before it is created. */
  async firstChannel(): Promise<string | undefined> {
    return (await this.note(FIRST_CHANNEL_NOTE))?.text;
  }

  /**
   * Add the person's first channel and note it as the first, in one transaction. One made after
   * every channel was deleted is the first again.
   */
  async insertFirstChannel(record: ChannelRecord): Promise<void> {
    await this.#db.transaction(async (tx) => {
      await insertChannel(tx, record);
      await tx.run(
        `INSERT OR REPLACE INTO ${NOTES_TABLE} (name, text, updated_at) VALUES (?, ?, ?)`,
        FIRST_CHANNEL_NOTE,
        record.id,
        record.createdAt,
      );
    });
  }

  /** Rename a live channel (no rule checks: see `ChannelManager`). */
  async rename(id: string, name: string): Promise<void> {
    await this.#db.run(
      `UPDATE ${CHANNELS_TABLE} SET name = ? WHERE id = ? AND deleted_at IS NULL`,
      name,
      id,
    );
  }

  /**
   * Soft delete: stamp `deleted_at`. The channel's prefixed Pi Durable tables, its thread rows and all its data stay in the
   * database, so `restore()` can bring it back. Only the user's explicit `purge()` removes them. The same update
   * marks its goals to be paused when it next opens (`goalsToPause`): the deletion waits for nothing of the channel.
   * Returns false for an unknown or already deleted channel.
   */
  async deleteChannel(id: string, at = new Date().toISOString()): Promise<boolean> {
    const row = await this.#db.get<{ id: string }>(
      `UPDATE ${CHANNELS_TABLE} SET deleted_at = ?, pause_goals = 1 WHERE id = ? AND deleted_at IS NULL RETURNING id`,
      at,
      id,
    );
    return row !== undefined;
  }

  /** Whether the channel was deleted since its goals were last paused for that. */
  async goalsToPause(id: string): Promise<boolean> {
    return (await this.#db.get(`SELECT 1 FROM ${CHANNELS_TABLE} WHERE id = ? AND pause_goals = 1`, id)) !== undefined;
  }

  /** The goals of a channel deleted before are paused. */
  async goalsPaused(id: string): Promise<void> {
    await this.#db.run(`UPDATE ${CHANNELS_TABLE} SET pause_goals = NULL WHERE id = ?`, id);
  }

  /** Assign a profile (undefined: the default). */
  async setProfile(id: string, profile: string | undefined): Promise<void> {
    await this.#db.run(`UPDATE ${CHANNELS_TABLE} SET profile = ? WHERE id = ?`, profile ?? null, id);
  }

  /** Every channel (live or deleted) on `profile` goes back to the default profile. */
  async clearProfile(profile: string): Promise<string[]> {
    const rows = await this.#db.all<{ id: string }>(
      `UPDATE ${CHANNELS_TABLE} SET profile = NULL WHERE profile = ? RETURNING id`,
      profile,
    );
    return rows.map((row) => row.id);
  }

  async note(name: string): Promise<{ text: string; updatedAt: string } | undefined> {
    const row = await this.#db.get<{ text: string; updated_at: string }>(
      `SELECT text, updated_at FROM ${NOTES_TABLE} WHERE name = ?`,
      name,
    );
    return row ? { text: row.text, updatedAt: row.updated_at } : undefined;
  }

  /** A channel's memory; empty with checkpoint 0 before its first extraction. */
  async memory(channelId: string): Promise<ChannelMemory> {
    const row = await this.#db.get<{ facts: string; checkpoint: number; updated_at: string }>(
      `SELECT facts, checkpoint, updated_at FROM ${MEMORY_TABLE} WHERE channel_id = ?`,
      channelId,
    );
    if (!row) return { facts: [], checkpoint: 0 };
    return {
      facts: splitFacts(row.facts),
      checkpoint: row.checkpoint,
      updatedAt: row.updated_at,
    };
  }

  /**
   * Read, change and save a channel's memory in one transaction, so extraction and the user's edits
   * never overwrite each other. `update` returns the new facts and checkpoint (or throws to leave
   * it unchanged); the saved memory is returned.
   */
  async updateMemory(
    channelId: string,
    update: (memory: ChannelMemory) => { facts: readonly string[]; checkpoint: number },
  ): Promise<ChannelMemory> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ facts: string; checkpoint: number; updated_at: string }>(
        `SELECT facts, checkpoint, updated_at FROM ${MEMORY_TABLE} WHERE channel_id = ?`,
        channelId,
      );
      const current: ChannelMemory = row
        ? { facts: splitFacts(row.facts), checkpoint: row.checkpoint, updatedAt: row.updated_at }
        : { facts: [], checkpoint: 0 };
      const next = update(current);
      const at = new Date().toISOString();
      await writeMemory(tx, channelId, next.facts, next.checkpoint, at);
      return { facts: [...next.facts], checkpoint: next.checkpoint, updatedAt: at };
    });
  }

  /** Stored usage limits; `entry` is whatever was saved (`ModelAvailability.load` checks it). */
  async limits(): Promise<{ key: string; entry: unknown }[]> {
    const rows = await this.#db.all<{ key: string; entry: string }>(
      `SELECT key, entry FROM ${LIMITS_TABLE} ORDER BY key`,
    );
    return rows.map((row) => {
      try {
        return { key: row.key, entry: JSON.parse(row.entry) as unknown };
      } catch {
        return { key: row.key, entry: undefined };
      }
    });
  }

  async saveLimit(key: string, entry: LimitEntry): Promise<void> {
    await this.#db.run(
      `INSERT INTO ${LIMITS_TABLE} (key, entry) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET entry = excluded.entry`,
      key,
      JSON.stringify(entry),
    );
  }

  async deleteLimit(key: string): Promise<void> {
    await this.#db.run(`DELETE FROM ${LIMITS_TABLE} WHERE key = ?`, key);
  }

  /** Live channels only; soft-deleted channels are hidden. */
  async list(): Promise<ChannelRecord[]> {
    const rows = await this.#db.all<ChannelRow>(
      `SELECT ${CHANNEL_COLUMNS} FROM ${CHANNELS_TABLE} b WHERE b.deleted_at IS NULL ORDER BY ${BY_AGE}`,
    );
    return rows.map(toChannel);
  }

  /** A live channel; undefined for an unknown or soft-deleted one. */
  async get(id: string): Promise<ChannelRecord | undefined> {
    const row = await this.#db.get<ChannelRow>(
      `SELECT ${CHANNEL_COLUMNS} FROM ${CHANNELS_TABLE} b WHERE b.id = ? AND b.deleted_at IS NULL`,
      id,
    );
    return row ? toChannel(row) : undefined;
  }

  /** When the channel was soft-deleted, or undefined if it is live or unknown. */
  async deletedAt(id: string): Promise<string | undefined> {
    const row = await this.#db.get<{ deleted_at: string | null }>(
      `SELECT deleted_at FROM ${CHANNELS_TABLE} WHERE id = ?`,
      id,
    );
    return row?.deleted_at ?? undefined;
  }

  async insert(record: ChannelRecord): Promise<void> {
    await insertChannel(this.#db, record);
  }

  /** Soft-deleted channels, most recently deleted first. */
  async listDeleted(): Promise<DeletedChannelRecord[]> {
    const rows = await this.#db.all<ChannelRow & { deleted_at: string }>(
      `SELECT ${CHANNEL_COLUMNS}, b.deleted_at FROM ${CHANNELS_TABLE} b WHERE b.deleted_at IS NOT NULL ORDER BY b.deleted_at DESC, b.id`,
    );
    return rows.map((row) => ({ ...toChannel(row), deletedAt: row.deleted_at }));
  }

  /**
   * Undo a soft delete by clearing `deleted_at`; the channel's tables and threads were never touched.
   * Returns false for an unknown or live channel. Channel names are not unique, so nothing can collide.
   */
  async restore(id: string): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ id: string }>(
        `UPDATE ${CHANNELS_TABLE} SET deleted_at = NULL WHERE id = ? AND deleted_at IS NOT NULL RETURNING id`,
        id,
      );
      return row !== undefined;
    });
  }

  /**
   * What a purge must find as it was when the library was told: when the channel was deleted, and how
   * many of its threads were (their records only ever grow in number).
   */
  async deletions(id: string, db: SqliteExecutor = this.#db): Promise<string> {
    return JSON.stringify(await db.get(
      `SELECT deleted_at, (SELECT count(*) FROM ${DELETED_THREADS_TABLE} WHERE channel_id = b.id) AS threads FROM ${CHANNELS_TABLE} b WHERE b.id = ?`,
      id,
    ) ?? null);
  }

  /**
   * Permanently remove a soft-deleted channel (the user's purge), in one transaction: every schema
   * object under its own prefix (its Pi Durable session: conversations, threads' entries, tasks,
   * documents, schema version), its thread rows and its registry row (profile assignment). The same transaction
   * notes it for the library (`purged`). Returns the dropped tables, or undefined (nothing touched) for an unknown or live channel. Throws, touching nothing,
   * when its `deletions` are not those told.
   */
  async purge(id: string, told: string): Promise<string[] | undefined> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ schema_prefix: string }>(
        `SELECT schema_prefix FROM ${CHANNELS_TABLE} WHERE id = ? AND deleted_at IS NOT NULL`,
        id,
      );
      if (!row) return undefined;
      if ((await this.deletions(id, tx)) !== told) throw new Error("The channel changed before it was purged. Try again.");
      // Only ever the channel's own `channel_<32 hex>_` prefix, never another channel's or a shared table.
      if (row.schema_prefix !== channelPrefix(id)) {
        throw new Error(`channel ${id} has an unexpected table prefix; not purged`);
      }
      const objects = await prefixedObjects(tx, row.schema_prefix);
      const quoted = (name: string) => `"${name.replaceAll('"', '""')}"`;
      // Views and triggers first; indexes go with their tables.
      for (const object of objects) {
        if (object.type === "view" || object.type === "trigger") {
          await tx.exec(`DROP ${object.type.toUpperCase()} IF EXISTS ${quoted(object.name)}`);
        }
      }
      const tables = objects.filter((object) => object.type === "table").map((t) => t.name);
      for (const table of tables) await tx.exec(`DROP TABLE IF EXISTS ${quoted(table)}`);
      await tx.run(`DELETE FROM ${THREADS_TABLE} WHERE channel_id = ?`, id);
      await tx.run(`DELETE FROM ${DELETED_THREADS_TABLE} WHERE channel_id = ?`, id);
      await tx.run(`DELETE FROM ${MEMORY_TABLE} WHERE channel_id = ?`, id);
      await tx.run(`DELETE FROM ${DELIVERIES_TABLE} WHERE channel_id = ?`, id);
      await tx.run(`DELETE FROM ${CHANNELS_TABLE} WHERE id = ?`, id);
      await tx.run(`INSERT OR IGNORE INTO ${PURGED_TABLE} (id) VALUES (?)`, id);
      return tables;
    });
  }

  /** The channels purged here that the library may still hold. A channel that is only missing is never one. */
  async purged(): Promise<string[]> {
    return (await this.#db.all<{ id: string }>(`SELECT id FROM ${PURGED_TABLE} ORDER BY id`)).map((row) => row.id);
  }

  /** The library was told of the channel's purge. */
  async purgeTold(id: string): Promise<void> {
    await this.#db.run(`DELETE FROM ${PURGED_TABLE} WHERE id = ?`, id);
  }

  async addThread(thread: ThreadRecord): Promise<void> {
    await this.#db.run(
      `INSERT INTO ${THREADS_TABLE} (channel_id, conversation_id, parent_conversation_id, forked_at_entry, title, created_at) VALUES (?, ?, ?, ?, ?, ?)`,
      thread.channelId,
      thread.conversationId,
      thread.parentConversationId,
      thread.forkedAt,
      thread.title,
      thread.createdAt,
    );
  }

  async listThreads(channelId: string): Promise<ThreadRecord[]> {
    const rows = await this.#db.all<ThreadRow>(
      `SELECT * FROM ${THREADS_TABLE} WHERE channel_id = ? ORDER BY is_pinned DESC, created_at DESC, conversation_id DESC`,
      channelId,
    );
    return rows.map(toThread);
  }

  async setThreadTitle(channelId: string, conversationId: number, title: string): Promise<ThreadRecord> {
    const row = await this.#db.get<ThreadRow>(
      `UPDATE ${THREADS_TABLE} SET title = ? WHERE channel_id = ? AND conversation_id = ? RETURNING *`,
      title.trim(),
      channelId,
      conversationId,
    );
    if (!row) throw new Error("Thread not found");
    return toThread(row);
  }

  async setThreadPinned(
    channelId: string,
    conversationId: number,
    pinned: boolean,
  ): Promise<ThreadRecord> {
    const row = await this.#db.get<ThreadRow>(
      `UPDATE ${THREADS_TABLE} SET is_pinned = ? WHERE channel_id = ? AND conversation_id = ? RETURNING *`,
      pinned ? 1 : 0,
      channelId,
      conversationId,
    );
    if (!row) throw new Error("Thread not found");
    return toThread(row);
  }

  /**
   * Remove a thread's row and remember it was deleted, in one transaction. Threads forked from it
   * keep their own rows. True for one deleted before too; false for an unknown thread.
   */
  async deleteThread(channelId: string, conversationId: number): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ conversation_id: number }>(
        `DELETE FROM ${THREADS_TABLE} WHERE channel_id = ? AND conversation_id = ? RETURNING conversation_id`,
        channelId,
        conversationId,
      );
      if (!row) {
        const deleted = await tx.get(
          `SELECT 1 FROM ${DELETED_THREADS_TABLE} WHERE channel_id = ? AND conversation_id = ?`,
          channelId,
          conversationId,
        );
        return deleted !== undefined;
      }
      await tx.run(
        `INSERT OR IGNORE INTO ${DELETED_THREADS_TABLE} (channel_id, conversation_id, deleted_at) VALUES (?, ?, ?)`,
        channelId,
        conversationId,
        Date.now(),
      );
      return true;
    });
  }

  /** The conversations of a channel's deleted threads, in order, and when each was deleted. */
  async deletedThreads(channelId: string): Promise<Map<number, number>> {
    const rows = await this.#db.all<{ conversation_id: number; deleted_at: number }>(
      `SELECT conversation_id, deleted_at FROM ${DELETED_THREADS_TABLE} WHERE channel_id = ? ORDER BY conversation_id`,
      channelId,
    );
    return new Map(rows.map((row) => [row.conversation_id, row.deleted_at]));
  }

  /** Woven's `updateConversationTitleIfCurrent`: set the title only while it is still empty. */
  async setThreadTitleIfUntitled(
    channelId: string,
    conversationId: number,
    title: string,
  ): Promise<boolean> {
    const clean = title.trim();
    if (!clean) return false;
    const updated = await this.#db.get<{ conversation_id: number }>(
      `UPDATE ${THREADS_TABLE} SET title = ? WHERE channel_id = ? AND conversation_id = ? AND title = '' RETURNING conversation_id`,
      clean,
      channelId,
      conversationId,
    );
    return updated !== undefined;
  }

  /** Threads whose title contains every whitespace-separated term (case-insensitive). */
  async searchThreads(channelId: string, query: string): Promise<ThreadRecord[]> {
    const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    if (terms.length === 0) return this.listThreads(channelId);
    const likeEscape = (term: string) => term.replace(/[\\%_]/g, (c) => `\\${c}`);
    const rows = await this.#db.all<ThreadRow>(
      `SELECT * FROM ${THREADS_TABLE} WHERE channel_id = ? ${terms
        .map(() => "AND lower(title) LIKE ? ESCAPE '\\'")
        .join(" ")} ORDER BY is_pinned DESC, created_at DESC, conversation_id DESC`,
      channelId,
      ...terms.map((term) => `%${likeEscape(term)}%`),
    );
    return rows.map(toThread);
  }

  async getThread(channelId: string, conversationId: number): Promise<ThreadRecord | undefined> {
    const row = await this.#db.get<ThreadRow>(
      `SELECT * FROM ${THREADS_TABLE} WHERE channel_id = ? AND conversation_id = ?`,
      channelId,
      conversationId,
    );
    return row ? toThread(row) : undefined;
  }
}
