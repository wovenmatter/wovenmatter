import { randomUUID } from "node:crypto";
import { validateSqliteSchemaPrefix } from "@earendil-works/chord/sqlite";
import type { SqliteDatabase, SqliteExecutor } from "@earendil-works/pi-durable/storage/sqlite";
import type { LimitEntry } from "../limits.ts";
import type { ModelCallUsage } from "../usage.ts";
import { FORUM_BOTS_TABLE, FORUM_BOTS_TABLE_SQL } from "./forum.ts";

import type { SidebarGroup } from "../protocol.ts";

export type { SidebarGroup };
/** Shared tables. Bot tables all start with `bot_<32 hex>_`, so these can never collide. */
export const GROUPS_TABLE = "bot_groups";
export const DELIVERIES_TABLE = "bot_deliveries";
/** The server retries within minutes; a month is far past any retry and bounds the table. */
const DELIVERY_RETENTION_MS = 30 * 24 * 60 * 60 * 1000;

export const BOTS_TABLE = "bot_bots";
/** Where each bot sits in the user's list: the sidebar and Settings → Bots show this order. */
export const ORDER_TABLE = "bot_order";
export const THREADS_TABLE = "bot_threads";
/**
 * Threads the user deleted. Pi Durable cannot delete a conversation, so its entries stay; this
 * keeps startup reconciliation from adopting the ownerless fork as a thread again.
 */
export const DELETED_THREADS_TABLE = "bot_deleted_threads";
/** Free-text notes, e.g. the user's plans and comfort spend (`account`), which every bot reads. */
export const NOTES_TABLE = "bot_notes";
/** The `bot_notes` record naming the bot made at first start, which onboarding greets with. */
export const FIRST_BOT_NOTE = "firstBot";
/** Marked main-model usage limits (`ModelAvailability`), so they outlive a restart. */
export const LIMITS_TABLE = "bot_limits";
/** Each bot's extracted memory (one fact per line) and its extraction checkpoint. */
export const MEMORY_TABLE = "bot_memory";
/**
 * Model calls made outside a conversation's own entries (titles, memory extraction, compaction),
 * one row each, with the conversation they were for (a Forum room's, with no bot). The server
 * counts usage from these and the entries.
 */
export const USAGE_TABLE = "bot_usage";
/** Tries of one usage save before it is given up. */
const USAGE_ATTEMPTS = 3;

/** A bot's memory: facts oldest first, and the newest entry id extraction has read. */
export type BotMemory = {
  readonly facts: readonly string[];
  /** Entry ids are per bot session and only grow, so one checkpoint covers every conversation. */
  readonly checkpoint: number;
  readonly updatedAt?: string;
};

export type BotRecord = {
  readonly id: string;
  readonly name: string;
  /** Table prefix of this bot's Pi Durable session, `bot_<id without dashes>_`. */
  readonly prefix: string;
  readonly createdAt: string;
  /**
   * Manages a team: at least one live bot is on its team. Never stored; a bot stops managing once
   * its last member leaves. One level: a manager has no manager.
   */
  readonly manager: boolean;
  /** The bot's team manager, if it is on a team. */
  readonly managerId?: string;
  /**
   * The optional orchestrator: at most one, above every team (never on one, but it may manage its
   * own).
   */
  readonly orchestrator: boolean;
  /** Sidebar placement. Team members are in their manager's group. */
  readonly groupId?: string;
  /** The model profile the bot runs (`[profiles.<id>]`); unset: the default profile. */
  readonly profile?: string;
};

/** A soft-deleted bot, as listed in Settings → Bots → Deleted bots. */
export type DeletedBotRecord = BotRecord & { readonly deletedAt: string };

export type ThreadRecord = {
  readonly botId: string;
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

type BotRow = {
  id: string;
  name: string;
  schema_prefix: string;
  created_at: string;
  is_manager: number;
  manager_id: string | null;
  is_orchestrator: number;
  profile: string | null;
  group_id: string | null;
};
/** A team member is always in its manager's group; anyone else in its own. */
const MEMBER_GROUP = `CASE WHEN b.manager_id IS NULL THEN b.group_id
  ELSE (SELECT l.group_id FROM ${BOTS_TABLE} l WHERE l.id = b.manager_id) END`;
/**
 * The columns of `BOTS_TABLE` as `b`, with whether the bot manages a team worked out from its
 * members, and its group from its manager's.
 */
const BOT_COLUMNS = `b.id, b.name, b.schema_prefix, b.created_at, b.manager_id, b.is_orchestrator, b.profile,
  EXISTS (SELECT 1 FROM ${BOTS_TABLE} m WHERE m.manager_id = b.id AND m.deleted_at IS NULL) AS is_manager,
  ${MEMBER_GROUP} AS group_id`;
/** Bots that were never placed (none since the order was kept) come first, oldest first. */
const BOT_ORDER = `LEFT JOIN ${ORDER_TABLE} o ON o.bot_id = b.id`;
const BY_ORDER = "o.position IS NOT NULL, o.position, b.created_at, b.id";
const NEXT_POSITION = `(SELECT COALESCE(MAX(position), -1) + 1 FROM ${ORDER_TABLE})`;
type ThreadRow = {
  bot_id: string;
  conversation_id: number;
  parent_conversation_id: number;
  forked_at_entry: number;
  title: string;
  created_at: string;
  is_pinned: number;
};

const BOT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** Per-bot table prefix, mirroring Woven's `wm_pi_<id>_`. */
export function botPrefix(botId: string): string {
  if (!BOT_ID.test(botId)) throw new Error(`invalid bot id ${JSON.stringify(botId)}`);
  const prefix = `bot_${botId.replaceAll("-", "")}_`;
  validateSqliteSchemaPrefix(prefix);
  return prefix;
}

function toBot(row: BotRow): BotRecord {
  return {
    id: row.id,
    name: row.name,
    prefix: row.schema_prefix,
    createdAt: row.created_at,
    manager: row.is_manager === 1,
    ...(row.manager_id ? { managerId: row.manager_id } : {}),
    orchestrator: row.is_orchestrator === 1,
    ...(row.group_id ? { groupId: row.group_id } : {}),
    ...(row.profile ? { profile: row.profile } : {}),
  };
}

function toThread(row: ThreadRow): ThreadRecord {
  return {
    botId: row.bot_id,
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
  botId: string,
  facts: readonly string[],
  checkpoint: number,
  at: string,
): Promise<void> {
  await db.run(
    `INSERT INTO ${MEMORY_TABLE} (bot_id, facts, checkpoint, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT(bot_id) DO UPDATE SET facts = excluded.facts, checkpoint = excluded.checkpoint, updated_at = excluded.updated_at`,
    botId,
    facts.join("\n"),
    checkpoint,
    at,
  );
}

/** A new bot goes last in the list. */
/** Every bot in `ids`, in that order. */
async function writeOrder(db: SqliteExecutor, ids: readonly string[]): Promise<void> {
  for (const [position, id] of ids.entries()) {
    await db.run(
      `INSERT INTO ${ORDER_TABLE} (bot_id, position) VALUES (?, ?)
        ON CONFLICT(bot_id) DO UPDATE SET position = excluded.position`,
      id,
      position,
    );
  }
}

/**
 * Take the bots whose `column` is `value` off their team. Each keeps the group it is shown in,
 * its manager's, which until now it only took from the manager.
 */
async function leaveTeam(db: SqliteExecutor, column: "id" | "manager_id", value: string): Promise<void> {
  await db.run(
    `UPDATE ${BOTS_TABLE} AS b SET group_id = (SELECT l.group_id FROM ${BOTS_TABLE} l WHERE l.id = b.manager_id),
      manager_id = NULL WHERE b.${column} = ? AND b.manager_id IS NOT NULL`,
    value,
  );
}

async function insertBot(db: SqliteExecutor, record: BotRecord): Promise<void> {
  await db.run(
    `INSERT INTO ${BOTS_TABLE} (id, name, schema_prefix, created_at, manager_id, profile) VALUES (?, ?, ?, ?, ?, ?)`,
    record.id,
    record.name,
    record.prefix,
    record.createdAt,
    record.managerId ?? null,
    record.profile ?? null,
  );
  await db.run(
    `INSERT OR REPLACE INTO ${ORDER_TABLE} (bot_id, position) VALUES (?, ${NEXT_POSITION})`,
    record.id,
  );
}

/** The bots registry plus thread metadata, in the shared database. */
export class BotRegistry {
  readonly #db: SqliteDatabase;

  readonly #usageWrites = new Set<Promise<void>>();

  constructor(db: SqliteDatabase) {
    this.#db = db;
  }

  /** Creates the shared tables and their indexes when they are missing. */
  async createTables(): Promise<void> {
    await this.#db.exec(`
      CREATE TABLE IF NOT EXISTS ${GROUPS_TABLE} (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${DELIVERIES_TABLE} (
        id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, accepted INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${BOTS_TABLE} (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        schema_prefix TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL,
        deleted_at TEXT,
        manager_id TEXT,
        profile TEXT,
        group_id TEXT REFERENCES ${GROUPS_TABLE}(id) ON DELETE SET NULL,
        is_orchestrator INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${ORDER_TABLE} (
        bot_id TEXT PRIMARY KEY REFERENCES ${BOTS_TABLE}(id) ON DELETE CASCADE,
        position INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${THREADS_TABLE} (
        bot_id TEXT NOT NULL REFERENCES ${BOTS_TABLE}(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL,
        parent_conversation_id INTEGER NOT NULL,
        forked_at_entry INTEGER NOT NULL,
        title TEXT NOT NULL,
        created_at TEXT NOT NULL,
        is_pinned INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (bot_id, conversation_id)
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${DELETED_THREADS_TABLE} (
        bot_id TEXT NOT NULL REFERENCES ${BOTS_TABLE}(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL,
        PRIMARY KEY (bot_id, conversation_id)
      ) STRICT;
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
        bot_id TEXT PRIMARY KEY,
        facts TEXT NOT NULL,
        checkpoint INTEGER NOT NULL,
        updated_at TEXT NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS ${USAGE_TABLE} (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        call_id TEXT NOT NULL UNIQUE,
        bot_id TEXT NOT NULL,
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
      -- At most one orchestrator.
      CREATE UNIQUE INDEX IF NOT EXISTS bot_bots_one_orchestrator ON ${BOTS_TABLE}(is_orchestrator) WHERE is_orchestrator = 1;
    `);
    await this.#convertAdminBot();
  }

  /**
   * Earlier releases kept a fixed Admin Bot, told apart by a `kind` column. It becomes an ordinary
   * bot with its name and history: it is noted as the first bot, it stays out of the Forum unless
   * the user had switched it in, and the column and its index go, in one transaction.
   */
  async #convertAdminBot(): Promise<void> {
    await this.#db.transaction(async (tx) => {
      const column = await tx.get<{ name: string }>(
        `SELECT name FROM pragma_table_info('${BOTS_TABLE}') WHERE name = 'kind'`,
      );
      if (!column) return;
      const admin = await tx.get<{ id: string }>(`SELECT id FROM ${BOTS_TABLE} WHERE kind = 'admin'`);
      if (admin) {
        await tx.exec(FORUM_BOTS_TABLE_SQL);
        await tx.run(
          `INSERT OR IGNORE INTO ${FORUM_BOTS_TABLE} (bot_id, active) VALUES (?, 0)`,
          admin.id,
        );
        await tx.run(
          `INSERT OR IGNORE INTO ${NOTES_TABLE} (name, text, updated_at) VALUES (?, ?, ?)`,
          FIRST_BOT_NOTE,
          admin.id,
          new Date().toISOString(),
        );
      }
      await tx.exec(`DROP INDEX IF EXISTS bot_bots_one_admin; ALTER TABLE ${BOTS_TABLE} DROP COLUMN kind;`);
    });
  }

  /**
   * Saves one model call made outside a conversation's entries, for `conversationId` of `botId`
   * (`""` for a Forum room), under its own identifier, so a retried save keeps one row. A failed
   * save is tried again a few times. A call that used nothing is not saved.
   */
  recordUsage(botId: string, conversationId: number, purpose: string, usage: ModelCallUsage): Promise<void> {
    if (!(usage.input || usage.output || usage.cacheRead || usage.cacheWrite || usage.cost)) return Promise.resolve();
    const callId = randomUUID();
    const work = (async () => {
      for (let attempt = 1; ; attempt += 1) {
        try {
          return await this.#insertUsage(callId, botId, conversationId, purpose, usage);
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

  async #insertUsage(callId: string, botId: string, conversationId: number, purpose: string, usage: ModelCallUsage) {
    await this.#db.run(
      `INSERT OR IGNORE INTO ${USAGE_TABLE} (call_id, bot_id, conversation_id, purpose, created_at, provider, model, input,
        output, cache_read, cache_write, cost, response_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      callId,
      botId,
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

  /** This runtime's own identifier (container and volume labels); it moves with the bots folder. */
  async installationId(): Promise<string> {
    await this.#db.run(
      `INSERT OR IGNORE INTO ${NOTES_TABLE} (name, text, updated_at) VALUES ('installationId', ?, ?)`,
      randomUUID(),
      new Date().toISOString(),
    );
    const stored = await this.note("installationId");
    if (!stored) throw new Error("installation identity was not persisted");
    return stored.text;
  }

  /**
   * False once a delivery id has been accepted. A crash before `acceptDelivery` lets the server's
   * retry through: repeating a message is better than losing it.
   */
  async claimDelivery(id: string): Promise<boolean> {
    const now = Date.now();
    await this.#db.run(
      `DELETE FROM ${DELIVERIES_TABLE} WHERE created_at < ?`,
      now - DELIVERY_RETENTION_MS,
    );
    const seen = await this.#db.get<{ accepted: number }>(
      `SELECT accepted FROM ${DELIVERIES_TABLE} WHERE id = ?`,
      id,
    );
    if (seen?.accepted === 1) return false;
    await this.#db.run(
      `INSERT OR IGNORE INTO ${DELIVERIES_TABLE} (id, created_at) VALUES (?, ?)`,
      id,
      now,
    );
    return true;
  }

  async acceptDelivery(id: string): Promise<void> {
    await this.#db.run(`UPDATE ${DELIVERIES_TABLE} SET accepted = 1 WHERE id = ?`, id);
  }

  async releaseDelivery(id: string): Promise<void> {
    await this.#db.run(`DELETE FROM ${DELIVERIES_TABLE} WHERE id = ?`, id);
  }

  async listGroups(): Promise<SidebarGroup[]> {
    return this.#db.all<SidebarGroup>(
      `SELECT id, name, position FROM ${GROUPS_TABLE} ORDER BY position, id`,
    );
  }

  async createGroup(name: string): Promise<SidebarGroup> {
    const id = randomUUID();
    await this.#db.run(
      `INSERT INTO ${GROUPS_TABLE} (id, name, position) VALUES (?, ?, (SELECT COALESCE(MAX(position), -1) + 1 FROM ${GROUPS_TABLE}))`,
      id,
      name,
    );
    const group = (await this.listGroups()).find((group) => group.id === id);
    if (!group) throw new Error("group was not persisted");
    return group;
  }

  async renameGroup(id: string, name: string): Promise<SidebarGroup> {
    const row = await this.#db.get<SidebarGroup>(
      `UPDATE ${GROUPS_TABLE} SET name = ? WHERE id = ? RETURNING id, name, position`,
      name,
      id,
    );
    if (!row) throw new Error("no such group");
    return row;
  }

  async deleteGroup(id: string): Promise<void> {
    await this.#db.transaction(async (tx) => {
      await tx.run(`UPDATE ${BOTS_TABLE} SET group_id = NULL WHERE group_id = ?`, id);
      await tx.run(`DELETE FROM ${GROUPS_TABLE} WHERE id = ?`, id);
    });
  }

  async reorderGroups(ids: readonly string[]): Promise<SidebarGroup[]> {
    await this.#db.transaction(async (tx) => {
      const rows = await tx.all<{ id: string }>(`SELECT id FROM ${GROUPS_TABLE}`);
      if (
        new Set(ids).size !== ids.length ||
        rows.length !== ids.length ||
        rows.some((row) => !ids.includes(row.id))
      )
        throw new Error("groupIds must contain every group exactly once");
      for (const [position, id] of ids.entries())
        await tx.run(`UPDATE ${GROUPS_TABLE} SET position = ? WHERE id = ?`, position, id);
    });
    return this.listGroups();
  }

  /** Move a bot, and with it its team, to a group (no rule checks: see `BotManager`). */
  async setGroup(botId: string, groupId: string | null): Promise<void> {
    await this.#db.run(`UPDATE ${BOTS_TABLE} SET group_id = ? WHERE id = ?`, groupId, botId);
  }

  /**
   * Put every live bot in the order of `ids`, which must name each of them exactly once. Deleted
   * bots keep their place until restored.
   */
  async reorder(ids: readonly string[]): Promise<void> {
    await this.#db.transaction(async (tx) => {
      const rows = await tx.all<{ id: string }>(
        `SELECT id FROM ${BOTS_TABLE} WHERE deleted_at IS NULL`,
      );
      const live = new Set(rows.map((row) => row.id));
      const given = new Set(ids);
      if (given.size !== ids.length || given.size !== live.size || ids.some((id) => !live.has(id))) {
        throw new Error("botIds must contain every bot exactly once");
      }
      await writeOrder(tx, ids);
    });
  }

  /** The first bot's id (live or not), or undefined before it is created. */
  async firstBot(): Promise<string | undefined> {
    return (await this.note(FIRST_BOT_NOTE))?.text;
  }

  /** Add the first bot and note it as the first, in one transaction. */
  async insertFirstBot(record: BotRecord): Promise<void> {
    await this.#db.transaction(async (tx) => {
      await insertBot(tx, record);
      await tx.run(
        `INSERT INTO ${NOTES_TABLE} (name, text, updated_at) VALUES (?, ?, ?)`,
        FIRST_BOT_NOTE,
        record.id,
        record.createdAt,
      );
    });
  }

  /** Rename a live bot (no rule checks: see `BotManager`). */
  async rename(id: string, name: string): Promise<void> {
    await this.#db.run(
      `UPDATE ${BOTS_TABLE} SET name = ? WHERE id = ? AND deleted_at IS NULL`,
      name,
      id,
    );
  }

  /**
   * Put a bot on `managerId`'s team, which puts it in that manager's group, or off any team with
   * `undefined`: it stays in the group it was in. No rule checks: see `BotManager`.
   */
  async setTeam(id: string, managerId: string | undefined): Promise<void> {
    if (managerId === undefined) {
      await leaveTeam(this.#db, "id", id);
      return;
    }
    await this.#db.run(`UPDATE ${BOTS_TABLE} SET manager_id = ? WHERE id = ?`, managerId, id);
  }

  /**
   * Hand `oldId`'s team to `newId` in one transaction: the new manager leaves any team it was on,
   * takes the old manager's group and place in the list, and takes over every member. The old
   * manager joins the new team unless `keepOld` is false (the orchestrator is never on a team).
   */
  async replaceManager(oldId: string, newId: string, keepOld: boolean): Promise<void> {
    await this.#db.transaction(async (tx) => {
      // Read before the new manager leaves its team: the old manager's own group.
      await tx.run(
        `UPDATE ${BOTS_TABLE} SET manager_id = NULL, group_id = (SELECT group_id FROM ${BOTS_TABLE} WHERE id = ?) WHERE id = ?`,
        oldId,
        newId,
      );
      await tx.run(
        `UPDATE ${BOTS_TABLE} SET manager_id = ? WHERE manager_id = ? AND id != ?`,
        newId,
        oldId,
        newId,
      );
      if (keepOld) {
        await tx.run(`UPDATE ${BOTS_TABLE} SET manager_id = ? WHERE id = ?`, newId, oldId);
      }
      // The team keeps its place: the two swap places in the list as it is shown.
      const ids = (
        await tx.all<{ id: string }>(
          `SELECT b.id FROM ${BOTS_TABLE} b ${BOT_ORDER} WHERE b.deleted_at IS NULL ORDER BY ${BY_ORDER}`,
        )
      ).map((row) => row.id);
      const a = ids.indexOf(oldId);
      const z = ids.indexOf(newId);
      if (a >= 0 && z >= 0) [ids[a], ids[z]] = [newId, oldId];
      await writeOrder(tx, ids);
    });
  }

  /**
   * Make `id` the orchestrator, taking it off any team it was on, or clear the orchestrator with
   * `undefined`. The previous orchestrator becomes a normal bot (no rule checks: see `BotManager`).
   */
  async setOrchestrator(id: string | undefined): Promise<void> {
    await this.#db.run(
      `UPDATE ${BOTS_TABLE} SET is_orchestrator = 0 WHERE is_orchestrator = 1 AND id != ?`,
      id ?? "",
    );
    if (id !== undefined) {
      await this.#db.run(
        `UPDATE ${BOTS_TABLE} SET is_orchestrator = 1, manager_id = NULL WHERE id = ?`,
        id,
      );
    }
  }

  /**
   * Soft delete: stamp `deleted_at` and, in the same transaction, break up its team (members stay
   * in its group), take it off any team (it comes back on none) and clear the orchestrator slot if
   * it held it. The bot's prefixed Pi Durable tables, its thread rows and all its data stay in the
   * database, so `restore()` can bring it back. Only the user's explicit `purge()` removes them.
   * Returns false for an unknown or already deleted bot.
   */
  async deleteBot(id: string, at = new Date().toISOString()): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ id: string }>(
        `UPDATE ${BOTS_TABLE} SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL RETURNING id`,
        at,
        id,
      );
      if (!row) return false;
      await leaveTeam(tx, "manager_id", id);
      await leaveTeam(tx, "id", id);
      await tx.run(`UPDATE ${BOTS_TABLE} SET is_orchestrator = 0 WHERE id = ?`, id);
      return true;
    });
  }

  /** Assign a profile (undefined: the default). */
  async setProfile(id: string, profile: string | undefined): Promise<void> {
    await this.#db.run(`UPDATE ${BOTS_TABLE} SET profile = ? WHERE id = ?`, profile ?? null, id);
  }

  /** Every bot (live or deleted) on `profile` goes back to the default profile. */
  async clearProfile(profile: string): Promise<string[]> {
    const rows = await this.#db.all<{ id: string }>(
      `UPDATE ${BOTS_TABLE} SET profile = NULL WHERE profile = ? RETURNING id`,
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

  async setNote(name: string, text: string, at = new Date().toISOString()): Promise<void> {
    await this.#db.run(
      `INSERT INTO ${NOTES_TABLE} (name, text, updated_at) VALUES (?, ?, ?) ON CONFLICT(name) DO UPDATE SET text = excluded.text, updated_at = excluded.updated_at`,
      name,
      text,
      at,
    );
  }

  /** A bot's memory; empty with checkpoint 0 before its first extraction. */
  async memory(botId: string): Promise<BotMemory> {
    const row = await this.#db.get<{ facts: string; checkpoint: number; updated_at: string }>(
      `SELECT facts, checkpoint, updated_at FROM ${MEMORY_TABLE} WHERE bot_id = ?`,
      botId,
    );
    if (!row) return { facts: [], checkpoint: 0 };
    return {
      facts: splitFacts(row.facts),
      checkpoint: row.checkpoint,
      updatedAt: row.updated_at,
    };
  }

  async saveMemory(
    botId: string,
    facts: readonly string[],
    checkpoint: number,
    at = new Date().toISOString(),
  ): Promise<void> {
    await writeMemory(this.#db, botId, facts, checkpoint, at);
  }

  /**
   * Read, change and save a bot's memory in one transaction, so extraction and the user's edits
   * never overwrite each other. `update` returns the new facts and checkpoint (or throws to leave
   * it unchanged); the saved memory is returned.
   */
  async updateMemory(
    botId: string,
    update: (memory: BotMemory) => { facts: readonly string[]; checkpoint: number },
  ): Promise<BotMemory> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ facts: string; checkpoint: number; updated_at: string }>(
        `SELECT facts, checkpoint, updated_at FROM ${MEMORY_TABLE} WHERE bot_id = ?`,
        botId,
      );
      const current: BotMemory = row
        ? { facts: splitFacts(row.facts), checkpoint: row.checkpoint, updatedAt: row.updated_at }
        : { facts: [], checkpoint: 0 };
      const next = update(current);
      const at = new Date().toISOString();
      await writeMemory(tx, botId, next.facts, next.checkpoint, at);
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

  /** Live bots only; soft-deleted bots are hidden. */
  async list(): Promise<BotRecord[]> {
    const rows = await this.#db.all<BotRow>(
      `SELECT ${BOT_COLUMNS} FROM ${BOTS_TABLE} b ${BOT_ORDER} WHERE b.deleted_at IS NULL ORDER BY ${BY_ORDER}`,
    );
    return rows.map(toBot);
  }

  /** A live bot; undefined for an unknown or soft-deleted one. */
  async get(id: string): Promise<BotRecord | undefined> {
    const row = await this.#db.get<BotRow>(
      `SELECT ${BOT_COLUMNS} FROM ${BOTS_TABLE} b WHERE b.id = ? AND b.deleted_at IS NULL`,
      id,
    );
    return row ? toBot(row) : undefined;
  }

  /** When the bot was soft-deleted, or undefined if it is live or unknown. */
  async deletedAt(id: string): Promise<string | undefined> {
    const row = await this.#db.get<{ deleted_at: string | null }>(
      `SELECT deleted_at FROM ${BOTS_TABLE} WHERE id = ?`,
      id,
    );
    return row?.deleted_at ?? undefined;
  }

  async insert(record: BotRecord): Promise<void> {
    await insertBot(this.#db, record);
  }

  /** Soft-deleted bots, most recently deleted first. */
  async listDeleted(): Promise<DeletedBotRecord[]> {
    const rows = await this.#db.all<BotRow & { deleted_at: string }>(
      `SELECT ${BOT_COLUMNS}, b.deleted_at FROM ${BOTS_TABLE} b WHERE b.deleted_at IS NOT NULL ORDER BY b.deleted_at DESC, b.id`,
    );
    return rows.map((row) => ({ ...toBot(row), deletedAt: row.deleted_at }));
  }

  /**
   * Undo a soft delete by clearing `deleted_at`; the bot's tables and threads were never touched.
   * Returns false for an unknown or live bot. Bot names are not unique, so nothing can collide.
   */
  async restore(id: string): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ id: string }>(
        `UPDATE ${BOTS_TABLE} SET deleted_at = NULL WHERE id = ? AND deleted_at IS NOT NULL RETURNING id`,
        id,
      );
      if (!row) return false;
      // It comes back last in the list, as a new bot would.
      await tx.run(
        `INSERT OR REPLACE INTO ${ORDER_TABLE} (bot_id, position) VALUES (?, ${NEXT_POSITION})`,
        id,
      );
      return true;
    });
  }

  /**
   * Permanently remove a soft-deleted bot (the user's purge), in one transaction: every schema
   * object under its own prefix (its Pi Durable session: conversations, threads' entries, tasks,
   * documents, schema version), its thread rows and its registry row (profile assignment, team
   * and orchestrator flags). Team links other rows hold to it are cleared. Returns the dropped
   * tables, or undefined (nothing touched) for an unknown or live bot.
   */
  async purge(id: string): Promise<string[] | undefined> {
    return this.#db.transaction(async (tx) => {
      const row = await tx.get<{ schema_prefix: string }>(
        `SELECT schema_prefix FROM ${BOTS_TABLE} WHERE id = ? AND deleted_at IS NOT NULL`,
        id,
      );
      if (!row) return undefined;
      // Only ever the bot's own `bot_<32 hex>_` prefix, never another bot's or a shared table.
      if (row.schema_prefix !== botPrefix(id)) {
        throw new Error(`bot ${id} has an unexpected table prefix; not purged`);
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
      await tx.run(`DELETE FROM ${THREADS_TABLE} WHERE bot_id = ?`, id);
      await tx.run(`DELETE FROM ${DELETED_THREADS_TABLE} WHERE bot_id = ?`, id);
      await tx.run(`DELETE FROM ${MEMORY_TABLE} WHERE bot_id = ?`, id);
      await tx.run(`DELETE FROM ${ORDER_TABLE} WHERE bot_id = ?`, id);
      await tx.run(`UPDATE ${BOTS_TABLE} SET manager_id = NULL WHERE manager_id = ?`, id);
      await tx.run(`DELETE FROM ${BOTS_TABLE} WHERE id = ?`, id);
      return tables;
    });
  }

  async addThread(thread: ThreadRecord): Promise<void> {
    await this.#db.run(
      `INSERT INTO ${THREADS_TABLE} (bot_id, conversation_id, parent_conversation_id, forked_at_entry, title, created_at) VALUES (?, ?, ?, ?, ?, ?)`,
      thread.botId,
      thread.conversationId,
      thread.parentConversationId,
      thread.forkedAt,
      thread.title,
      thread.createdAt,
    );
  }

  async listThreads(botId: string): Promise<ThreadRecord[]> {
    const rows = await this.#db.all<ThreadRow>(
      `SELECT * FROM ${THREADS_TABLE} WHERE bot_id = ? ORDER BY is_pinned DESC, created_at DESC, conversation_id DESC`,
      botId,
    );
    return rows.map(toThread);
  }

  async setThreadTitle(botId: string, conversationId: number, title: string): Promise<ThreadRecord> {
    const row = await this.#db.get<ThreadRow>(
      `UPDATE ${THREADS_TABLE} SET title = ? WHERE bot_id = ? AND conversation_id = ? RETURNING *`,
      title.trim(),
      botId,
      conversationId,
    );
    if (!row) throw new Error("Thread not found");
    return toThread(row);
  }

  async setThreadPinned(
    botId: string,
    conversationId: number,
    pinned: boolean,
  ): Promise<ThreadRecord> {
    const row = await this.#db.get<ThreadRow>(
      `UPDATE ${THREADS_TABLE} SET is_pinned = ? WHERE bot_id = ? AND conversation_id = ? RETURNING *`,
      pinned ? 1 : 0,
      botId,
      conversationId,
    );
    if (!row) throw new Error("Thread not found");
    return toThread(row);
  }

  /**
   * Remove a thread's row and remember it was deleted, in one transaction. Threads forked from it
   * keep their own rows. Throws for an unknown thread.
   */
  async deleteThread(botId: string, conversationId: number): Promise<void> {
    await this.#db.transaction(async (tx) => {
      const row = await tx.get<{ conversation_id: number }>(
        `DELETE FROM ${THREADS_TABLE} WHERE bot_id = ? AND conversation_id = ? RETURNING conversation_id`,
        botId,
        conversationId,
      );
      if (!row) throw new Error("Thread not found");
      await tx.run(
        `INSERT OR IGNORE INTO ${DELETED_THREADS_TABLE} (bot_id, conversation_id) VALUES (?, ?)`,
        botId,
        conversationId,
      );
    });
  }

  /** The conversations of a bot's deleted threads. */
  async deletedThreads(botId: string): Promise<Set<number>> {
    const rows = await this.#db.all<{ conversation_id: number }>(
      `SELECT conversation_id FROM ${DELETED_THREADS_TABLE} WHERE bot_id = ?`,
      botId,
    );
    return new Set(rows.map((row) => row.conversation_id));
  }

  /** Woven's `updateConversationTitleIfCurrent`: set the title only while it is still empty. */
  async setThreadTitleIfUntitled(
    botId: string,
    conversationId: number,
    title: string,
  ): Promise<boolean> {
    const clean = title.trim();
    if (!clean) return false;
    const updated = await this.#db.get<{ conversation_id: number }>(
      `UPDATE ${THREADS_TABLE} SET title = ? WHERE bot_id = ? AND conversation_id = ? AND title = '' RETURNING conversation_id`,
      clean,
      botId,
      conversationId,
    );
    return updated !== undefined;
  }

  /** Threads whose title contains every whitespace-separated term (case-insensitive). */
  async searchThreads(botId: string, query: string): Promise<ThreadRecord[]> {
    const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
    if (terms.length === 0) return this.listThreads(botId);
    const likeEscape = (term: string) => term.replace(/[\\%_]/g, (c) => `\\${c}`);
    const rows = await this.#db.all<ThreadRow>(
      `SELECT * FROM ${THREADS_TABLE} WHERE bot_id = ? ${terms
        .map(() => "AND lower(title) LIKE ? ESCAPE '\\'")
        .join(" ")} ORDER BY is_pinned DESC, created_at DESC, conversation_id DESC`,
      botId,
      ...terms.map((term) => `%${likeEscape(term)}%`),
    );
    return rows.map(toThread);
  }

  async getThread(botId: string, conversationId: number): Promise<ThreadRecord | undefined> {
    const row = await this.#db.get<ThreadRow>(
      `SELECT * FROM ${THREADS_TABLE} WHERE bot_id = ? AND conversation_id = ?`,
      botId,
      conversationId,
    );
    return row ? toThread(row) : undefined;
  }
}
