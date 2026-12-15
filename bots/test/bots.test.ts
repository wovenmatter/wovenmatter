import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { ROOT_CONVERSATION_ID } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { type Bot, BotRuleError, FIRST_BOT_NAME, NotFoundError } from "../src/bots.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import { FORUM_BOTS_TABLE } from "../src/storage/forum.ts";
import {
  BotRegistry,
  BOTS_TABLE,
  botPrefix,
  FIRST_BOT_NOTE,
  MEMORY_TABLE,
  NOTES_TABLE,
  ORDER_TABLE,
  prefixedObjects,
  THREADS_TABLE,
} from "../src/storage/registry.ts";
import { displayEntry } from "../src/transcript.ts";
import { FAUX_MODEL, openTestManager, tempDir } from "./helpers.ts";

const ctx = BACKGROUND_CONTEXT;

describe("channel lifecycle", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  it("forks old messages with the channel's current model and reasoning", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const bot = await t.manager.get((await t.manager.create("Ada")).id);
      await (await bot.send("hello")).submission.wait(ctx);
      const main = await bot.main();
      const [last] = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items;
      if (!last) throw new Error("empty main");
      const model = { provider: "faux", modelId: "replacement" };
      await bot.applyModel(model, "low");
      const thread = await bot.fork({ entryId: Number(last.id) });
      const agent = await (await bot.conversation(thread.conversationId)).agent(ctx);
      expect(agent.model).toEqual(model);
      expect(agent.thinkingLevel).toBe("low");
    } finally {
      await t.close();
    }
  });

  it("creates and lists channels, each with a main-chat conversation", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      expect(await t.manager.list()).toEqual([]);
      const alpha = await t.manager.create("  Alpha ");
      const beta = await t.manager.create("Beta");
      expect(alpha.name).toBe("Alpha");
      expect((await t.manager.list()).map((bot) => bot.name)).toEqual(["Alpha", "Beta"]);
      expect(beta.id).not.toBe(alpha.id);

      const main = await (await t.manager.get(alpha.id)).main();
      expect(main.id).toBe(ROOT_CONVERSATION_ID);
      // The default agent comes from the default profile's main model.
      expect((await main.agent(ctx)).model).toMatchObject(FAUX_MODEL);
    } finally {
      await t.close();
    }
  });

  it("soft-deletes: closes and evicts the harness, releases the env once, refuses messages", async () => {
    const released: string[] = [];
    const t = await openTestManager(join(dir.path, "bots.sqlite"), {
      onBotDeleted: async (record) => {
        released.push(record.id);
      },
    });
    try {
      const record = await t.manager.create("Alpha");
      const bot = await t.manager.get(record.id);
      expect(await t.manager.delete(record.id)).toBe(true);
      await expect(bot.harness.closed).resolves.toBeDefined();
      expect(released).toEqual([record.id]);
      await expect(t.manager.get(record.id)).rejects.toThrow(NotFoundError);
      await expect(t.manager.get(record.id)).rejects.toThrow(`channel ${record.id} was deleted`);
      expect(await t.manager.list()).toEqual([]);
      expect(await t.manager.delete(record.id)).toBe(false);
      expect(released).toEqual([record.id]);
      // Unknown bots keep their own error.
      await expect(t.manager.get("00000000-0000-4000-8000-000000000000")).rejects.toThrow(/no channel/);
    } finally {
      await t.close();
    }
  });

  it("restores a soft-deleted channel with its history and threads, ready to message", async () => {
    const path = join(dir.path, "bots.sqlite");
    const t = await openTestManager(path);
    let alphaId: string;
    let threadId: number;
    try {
      const alpha = await t.manager.create("Alpha");
      const beta = await t.manager.create("Beta");
      alphaId = alpha.id;
      const bot = await t.manager.get(alpha.id);
      const hello = await bot.send("hello");
      await expect(hello.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      const main = await bot.main();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      threadId = (await bot.fork({ entryId: last.id as unknown as number })).conversationId;
      const inThread = await bot.send("side note", threadId);
      await inThread.submission.wait(ctx);

      // Live bots are not restorable and never listed as deleted.
      expect(await t.manager.listDeleted()).toEqual([]);
      expect(await t.manager.restore(beta.id)).toBeUndefined();
      expect(await t.manager.restore("00000000-0000-4000-8000-000000000000")).toBeUndefined();

      expect(await t.manager.delete(alpha.id)).toBe(true);
      const deleted = await t.manager.listDeleted();
      expect(deleted).toEqual([expect.objectContaining({ id: alpha.id, name: "Alpha" })]);
      expect(deleted[0]?.deletedAt).toMatch(/^\d{4}-/);

      expect(await t.manager.restore(alpha.id)).toMatchObject({ id: alpha.id, name: "Alpha" });
      expect(await t.manager.restore(alpha.id)).toBeUndefined();
      expect(await t.manager.listDeleted()).toEqual([]);
      // A restored bot comes back last in the list.
      expect((await t.manager.list()).map((record) => record.name)).toEqual(["Beta", "Alpha"]);

      const restored = await t.manager.get(alpha.id);
      expect(restored.harness).not.toBe(bot.harness);
      expect(await texts(restored)).toEqual(["hello", "echo: hello (n1)"]);
      expect((await restored.threads()).map((thread) => thread.conversationId)).toEqual([threadId]);
      expect(await texts(restored, threadId)).toEqual([
        "hello",
        "echo: hello (n1)",
        "side note",
        "echo: side note (n2)",
      ]);
      const again = await restored.send("welcome back");
      await expect(again.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      expect((await texts(restored)).at(-1)).toBe("echo: welcome back (n2)");
    } finally {
      await t.close();
    }
    // A restored bot loads at startup like any other.
    const reopened = await openTestManager(path);
    try {
      expect((await reopened.manager.list()).map((record) => record.id)).toContain(alphaId);
      const bot = await reopened.manager.get(alphaId);
      expect((await texts(bot)).at(-1)).toBe("echo: welcome back (n2)");
      expect(await texts(bot, threadId)).toHaveLength(4);
    } finally {
      await reopened.close();
    }
  });

  it("deletes a thread at the source: its turn stops and a restart does not bring it back", async () => {
    const path = join(dir.path, "bots.sqlite");
    // 2 tokens/s: the thread's reply is still running when it is deleted.
    const t = await openTestManager(path, { tokensPerSecond: 2 });
    let botId: string;
    let threadId: number;
    try {
      const record = await t.manager.create("Alpha");
      botId = record.id;
      const bot = await t.manager.get(record.id);
      const main = await bot.main();
      await bot.send("hello");
      await bot.abort();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      threadId = (await bot.fork({ entryId: last.id as unknown as number })).conversationId;
      const sent = await bot.send("side note", threadId);
      for (let tries = 0; ; tries += 1) {
        const live = await bot.harness.inspect(ctx);
        if (live.tasks.some((task) => task.record.conversationId === threadId)) break;
        if (tries > 200) throw new Error("the thread's turn never started");
        await new Promise((resolve) => setTimeout(resolve, 20));
      }

      await expect(bot.deleteThread(main.id)).rejects.toThrow(BotRuleError);
      await bot.deleteThread(threadId);
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "unanswered" });
      expect(await bot.threads()).toEqual([]);
      await expect(bot.conversation(threadId)).rejects.toThrow(NotFoundError);
      await expect(bot.deleteThread(threadId)).rejects.toThrow(NotFoundError);
    } finally {
      await t.close();
    }
    // Pi Durable still holds the fork; startup reconciliation must not adopt it again.
    const reopened = await openTestManager(path);
    try {
      const bot = await reopened.manager.get(botId);
      expect(await bot.threads()).toEqual([]);
      await expect(bot.conversation(threadId)).rejects.toThrow(NotFoundError);
    } finally {
      await reopened.close();
    }
  });

  it("purges only a deleted bot: every row and table of it, nothing of the others", async () => {
    const purged: string[] = [];
    const t = await openTestManager(join(dir.path, "bots.sqlite"), {
      createFirstBot: true,
      onBotPurged: async (botId) => {
        purged.push(botId);
        return { removed: true };
      },
    });
    try {
      const a = await t.manager.create("Alpha");
      const b = await t.manager.create("Beta");
      await t.manager.setTeam(b.id, a.id);
      const alpha = await t.manager.get(a.id);
      const sent = await alpha.send("remember me");
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      const main = await alpha.main();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      await alpha.fork({ entryId: last.id as unknown as number });
      const beta = await t.manager.get(b.id);
      await (await beta.send("hi")).submission.wait(ctx);
      await t.manager.registry.setNote("account", "plans");
      await t.manager.registry.updateMemory(a.id, () => ({
        facts: ["Alpha memory"],
        checkpoint: 1,
      }));
      await t.manager.registry.updateMemory(b.id, () => ({
        facts: ["Beta memory"],
        checkpoint: 2,
      }));
      const betaObjects = await prefixedObjects(t.db, b.prefix);
      const betaThreads = await t.manager.registry.listThreads(b.id);

      // Live bots are refused; nothing is touched.
      await expect(t.manager.purge(a.id)).rejects.toThrow(BotRuleError);
      expect((await prefixedObjects(t.db, a.prefix)).length).toBeGreaterThan(0);

      await t.manager.delete(a.id);
      await alpha.harness.closed;
      expect(await t.manager.purge(a.id)).toEqual({
        tables: expect.any(Number),
        environment: { removed: true },
      });
      expect(purged).toEqual([a.id]);
      expect(await t.db.all(`SELECT * FROM ${MEMORY_TABLE} WHERE bot_id = ?`, a.id)).toEqual([]);
      expect((await t.manager.registry.memory(b.id)).facts).toEqual(["Beta memory"]);

      // Every table under its prefix, its thread rows and its registry row are gone.
      expect(await prefixedObjects(t.db, a.prefix)).toEqual([]);
      expect(await t.db.all(`SELECT * FROM ${THREADS_TABLE} WHERE bot_id = ?`, a.id)).toEqual([]);
      expect(await t.db.all(`SELECT * FROM ${ORDER_TABLE} WHERE bot_id = ?`, a.id)).toEqual([]);
      expect(await t.db.all(`SELECT * FROM ${BOTS_TABLE} WHERE id = ?`, a.id)).toEqual([]);
      expect(await t.db.all(`SELECT id FROM ${BOTS_TABLE} WHERE manager_id = ?`, a.id)).toEqual([]);
      expect(await t.manager.listDeleted()).toEqual([]);
      await expect(t.manager.get(a.id)).rejects.toThrow(NotFoundError);
      expect(await t.manager.restore(a.id)).toBeUndefined();
      await expect(t.manager.purge(a.id)).rejects.toThrow(NotFoundError);

      // Other bots and shared tables are untouched, and Beta still works.
      expect(await prefixedObjects(t.db, b.prefix)).toEqual(betaObjects);
      expect(await t.manager.registry.listThreads(b.id)).toEqual(betaThreads);
      expect((await t.manager.list()).map((bot) => bot.name)).toEqual([FIRST_BOT_NAME, "Beta"]);
      expect(await t.manager.registry.note("account")).toMatchObject({ text: "plans" });
      expect(await t.db.get(`SELECT count(*) AS n FROM ${NOTES_TABLE}`)).toEqual({ n: 2 });
      const again = await beta.send("still here?");
      await expect(again.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
    } finally {
      await t.close();
    }
  });

  it("makes one first channel on the first start, an ordinary channel that greets once and never comes back", async () => {
    const path = join(dir.path, "bots.sqlite");
    let t = await openTestManager(path, { createFirstBot: true });
    const first = await t.manager.firstBot();
    try {
      expect((await t.manager.list()).map((bot) => bot.name)).toEqual([FIRST_BOT_NAME]);
      if (!first) throw new Error("no first channel");
      const bot = await t.manager.get(first.id);
      expect(await bot.greet()).toBe(true);
      expect(await bot.greet()).toBe(false);
      // The greeting's input reaches the model, never the chat.
      expect(await bot.firstUserText((await bot.main()).id)).toBeUndefined();

      // Nothing about it is fixed: it is renamed, leads a team, orchestrates, and is deleted.
      const helper = await t.manager.create("Helper");
      await t.manager.rename(first.id, "Juniper");
      await t.manager.setTeam(helper.id, first.id);
      await t.manager.setOrchestrator(first.id);
      expect(await t.manager.record(first.id)).toMatchObject({
        name: "Juniper",
        manager: true,
        orchestrator: true,
      });
      await t.manager.delete(first.id);
      await t.manager.purge(first.id);
      await t.manager.delete(helper.id);
      await t.manager.purge(helper.id);
    } finally {
      await t.close();
    }
    // A restart with no bots left makes none.
    t = await openTestManager(path, { createFirstBot: true });
    try {
      expect(await t.manager.list()).toEqual([]);
      expect(await t.manager.firstBot()).toBeUndefined();
    } finally {
      await t.close();
    }
  });

  it("opens a first channel whose start stopped before it opened, rather than making another", async () => {
    const path = join(dir.path, "bots.sqlite");
    const id = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
    const stopped = await openSharedDatabase(path);
    const registry = new BotRegistry(stopped);
    await registry.createTables();
    await registry.insertFirstBot({
      id,
      name: FIRST_BOT_NAME,
      prefix: botPrefix(id),
      createdAt: new Date().toISOString(),
      manager: false,
      orchestrator: false,
    });
    await stopped.close();
    const t = await openTestManager(path, { createFirstBot: true });
    try {
      expect((await t.manager.list()).map((bot) => bot.id)).toEqual([id]);
      expect((await t.manager.firstBot())?.id).toBe(id);
      expect(await (await t.manager.get(id)).greet()).toBe(true);
    } finally {
      await t.close();
    }
  });

  it("turns an earlier release's Admin Bot into an ordinary first channel, out of the Forum as it was", async () => {
    const path = join(dir.path, "bots.sqlite");
    const admin = "0b9e1c2d-3f4a-4b5c-8d6e-7f8091a2b3c4";
    const ada = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
    const earlier = await openSharedDatabase(path);
    await earlier.exec(`
      CREATE TABLE bot_groups (id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL) STRICT;
      CREATE TABLE ${BOTS_TABLE} (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, schema_prefix TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL, deleted_at TEXT, kind TEXT NOT NULL DEFAULT 'bot',
        is_manager INTEGER NOT NULL DEFAULT 0, manager_id TEXT, profile TEXT,
        group_id TEXT REFERENCES bot_groups(id) ON DELETE SET NULL,
        is_orchestrator INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE UNIQUE INDEX bot_bots_one_admin ON ${BOTS_TABLE}(kind) WHERE kind = 'admin';
    `);
    await earlier.run(
      `INSERT INTO ${BOTS_TABLE} (id, name, schema_prefix, created_at, kind) VALUES (?, 'Admin Bot', ?, '2026-11-01T00:00:00.000Z', 'admin'), (?, 'Ada', ?, '2026-11-02T00:00:00.000Z', 'bot')`,
      admin,
      botPrefix(admin),
      ada,
      botPrefix(ada),
    );
    await earlier.close();

    const t = await openTestManager(path, { createFirstBot: true });
    try {
      expect((await t.manager.list()).map((bot) => [bot.id, bot.name])).toEqual([
        [admin, "Admin Bot"],
        [ada, "Ada"],
      ]);
      expect(await t.manager.registry.note(FIRST_BOT_NOTE)).toMatchObject({ text: admin });
      expect(await t.db.all(`SELECT bot_id, active FROM ${FORUM_BOTS_TABLE}`)).toEqual([
        { bot_id: admin, active: 0 },
      ]);
      expect(
        await t.db.all(`SELECT name FROM pragma_table_info('${BOTS_TABLE}') WHERE name = 'kind'`),
      ).toEqual([]);
      expect(
        await t.db.all("SELECT name FROM sqlite_master WHERE name = 'bot_bots_one_admin'"),
      ).toEqual([]);
      expect((await t.manager.rename(admin, "Juniper")).name).toBe("Juniper");
    } finally {
      await t.close();
    }
  });
});

async function texts(bot: Bot, conversationId?: number): Promise<string[]> {
  const conversation = await bot.conversation(conversationId);
  const page = await conversation.entries({ order: "ascending" }, 200, undefined, ctx);
  return page.items.flatMap((entry) => {
    const shown = displayEntry(entry);
    return shown ? [shown.text] : [];
  });
}

describe("teams, groups and order", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  const names = async (t: Awaited<ReturnType<typeof openTestManager>>) =>
    (await t.manager.list()).map((bot) => bot.name);

  it("makes a channel a manager exactly while someone is on its team", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const lead = await t.manager.create("Lead");
      const a = await t.manager.create("A");
      const b = await t.manager.create("B");
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: false });

      await t.manager.setTeam(a.id, lead.id);
      await t.manager.setTeam(b.id, lead.id);
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: true });
      expect(await t.manager.record(a.id)).toMatchObject({ manager: false, managerId: lead.id });

      await t.manager.setTeam(a.id, undefined);
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: true });
      // The last member leaving ends the team.
      await t.manager.setTeam(b.id, undefined);
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: false });

      // A member that is deleted no longer counts; restoring brings it back on no team.
      await t.manager.setTeam(a.id, lead.id);
      await t.manager.delete(a.id);
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: false });
      const restored = await t.manager.restore(a.id);
      expect(restored?.managerId).toBeUndefined();
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: false });

      // A bot created by a team member joins that team; one created by a bot on no team does not.
      await t.manager.setTeam(b.id, lead.id);
      const byMember = await t.manager.create("By member", { createdBy: b.id });
      expect(byMember.managerId).toBe(lead.id);
      const byLoner = await t.manager.create("By loner", { createdBy: a.id });
      expect(byLoner.managerId).toBeUndefined();
    } finally {
      await t.close();
    }
  });

  it("keeps teams one level deep", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const lead = await t.manager.create("Lead");
      const member = await t.manager.create("Member");
      const other = await t.manager.create("Other");
      const orchestrator = await t.manager.create("Orchestrator");
      await t.manager.setTeam(member.id, lead.id);

      // Nobody joins a member's team, and a manager joins nobody's.
      await expect(t.manager.setTeam(other.id, member.id)).rejects.toThrow(BotRuleError);
      await expect(t.manager.create("Deep", { managerId: member.id })).rejects.toThrow(BotRuleError);
      await expect(t.manager.setTeam(lead.id, other.id)).rejects.toThrow(BotRuleError);
      await expect(t.manager.setTeam(other.id, other.id)).rejects.toThrow(BotRuleError);

      // The orchestrator is never on a team, but may lead one.
      await t.manager.setOrchestrator(orchestrator.id);
      await expect(t.manager.setTeam(orchestrator.id, lead.id)).rejects.toThrow(BotRuleError);
      await t.manager.setTeam(other.id, orchestrator.id);
      expect(await t.manager.record(orchestrator.id)).toMatchObject({ manager: true });

      // Moving a member to another team, then off any team.
      await t.manager.setTeam(member.id, orchestrator.id);
      expect(await t.manager.record(member.id)).toMatchObject({ managerId: orchestrator.id });
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: false });
      await t.manager.setTeam(member.id, undefined);
      expect((await t.manager.record(member.id)).managerId).toBeUndefined();
      // Once its team is empty, a former manager can join a team.
      await t.manager.setTeam(lead.id, orchestrator.id);
      expect(await t.manager.record(lead.id)).toMatchObject({ managerId: orchestrator.id });
    } finally {
      await t.close();
    }
  });

  it("keeps a team in its manager's group: members move only with their manager", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const work = await t.manager.createGroup("Work");
      const home = await t.manager.createGroup("Home");
      const lead = await t.manager.create("Lead");
      const member = await t.manager.create("Member");
      await t.manager.setGroup(lead.id, work.id);
      await t.manager.setGroup(member.id, home.id);

      // Joining puts the bot in its manager's group.
      await t.manager.setTeam(member.id, lead.id);
      expect(await t.manager.record(member.id)).toMatchObject({ groupId: work.id });
      const created = await t.manager.create("Created", { managerId: lead.id });
      expect(created.groupId).toBe(work.id);
      expect((await t.manager.record(created.id)).groupId).toBe(work.id);

      // A member is not moved on its own; moving its manager takes the whole team.
      await expect(t.manager.setGroup(member.id, home.id)).rejects.toThrow(BotRuleError);
      await t.manager.setGroup(lead.id, home.id);
      for (const id of [lead.id, member.id, created.id]) {
        expect((await t.manager.record(id)).groupId).toBe(home.id);
      }
      await t.manager.setGroup(lead.id, null);
      expect((await t.manager.record(member.id)).groupId).toBeUndefined();

      // Leaving the team keeps the bot where it is.
      await t.manager.setGroup(lead.id, work.id);
      await t.manager.setTeam(member.id, undefined);
      expect(await t.manager.record(member.id)).toMatchObject({ groupId: work.id });
      await t.manager.setGroup(member.id, home.id);
      expect(await t.manager.record(member.id)).toMatchObject({ groupId: home.id });
    } finally {
      await t.close();
    }
  });

  it("never builds a team two levels deep, even from changes made at once", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const a = await t.manager.create("A");
      const m = await t.manager.create("M");
      const x = await t.manager.create("X");
      const results = await Promise.allSettled([
        t.manager.setTeam(a.id, m.id),
        t.manager.setTeam(m.id, x.id),
      ]);
      expect(results.map((result) => result.status).sort()).toEqual(["fulfilled", "rejected"]);
      const bots = await t.manager.list();
      for (const bot of bots) {
        const lead = bots.find((other) => other.id === bot.managerId);
        expect(lead?.managerId).toBeUndefined();
      }
    } finally {
      await t.close();
    }
  });

  it("shows a member in its manager's group whatever group it was stored in", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const work = await t.manager.createGroup("Work");
      const home = await t.manager.createGroup("Home");
      const lead = await t.manager.create("Lead");
      const member = await t.manager.create("Member");
      await t.manager.setGroup(lead.id, work.id);
      await t.manager.setTeam(member.id, lead.id);
      // As an earlier release could leave it: the member stored in another group.
      await t.db.run(`UPDATE ${BOTS_TABLE} SET group_id = ? WHERE id = ?`, home.id, member.id);
      expect(await t.manager.record(member.id)).toMatchObject({ groupId: work.id });
      await t.manager.setTeam(member.id, undefined);
      expect(await t.manager.record(member.id)).toMatchObject({ groupId: work.id });
    } finally {
      await t.close();
    }
  });

  it("deletes a manager and its team links in one go", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const work = await t.manager.createGroup("Work");
      const lead = await t.manager.create("Lead");
      const member = await t.manager.create("Member");
      await t.manager.setGroup(lead.id, work.id);
      await t.manager.setTeam(member.id, lead.id);
      await t.manager.setOrchestrator(lead.id);
      await t.manager.delete(lead.id);
      expect(await t.manager.record(member.id)).toMatchObject({ groupId: work.id });
      expect((await t.manager.record(member.id)).managerId).toBeUndefined();
      const restored = await t.manager.restore(lead.id);
      expect(restored).toMatchObject({ orchestrator: false, manager: false });
      expect(restored?.managerId).toBeUndefined();
    } finally {
      await t.close();
    }
  });

  it("hands a team to a new manager, which takes the team's group and place", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const work = await t.manager.createGroup("Work");
      const lead = await t.manager.create("Lead");
      const a = await t.manager.create("A");
      const b = await t.manager.create("B");
      const outsider = await t.manager.create("Outsider");
      await t.manager.setGroup(lead.id, work.id);
      await t.manager.setTeam(a.id, lead.id);
      await t.manager.setTeam(b.id, lead.id);

      await t.manager.replaceManager(lead.id, b.id);
      expect(await t.manager.record(b.id)).toMatchObject({ manager: true, groupId: work.id });
      expect(await t.manager.record(lead.id)).toMatchObject({ manager: false, managerId: b.id });
      expect(await t.manager.record(a.id)).toMatchObject({ managerId: b.id });
      expect((await t.manager.record(b.id)).managerId).toBeUndefined();
      expect(await names(t)).toEqual(["B", "A", "Lead", "Outsider"]);

      await expect(t.manager.replaceManager(outsider.id, a.id)).rejects.toThrow(BotRuleError);

      // Bots kept before the order existed swap places as shown too.
      await t.db.run(`DELETE FROM ${ORDER_TABLE}`);
      await t.manager.replaceManager(b.id, a.id);
      expect(await names(t)).toEqual(["Lead", "B", "A", "Outsider"]);

      // The orchestrator never joins the team it hands over, so it must keep someone on it.
      const orchestrator = await t.manager.create("Orchestrator");
      const only = await t.manager.create("Only");
      await t.manager.setTeam(only.id, orchestrator.id);
      await t.manager.setOrchestrator(orchestrator.id);
      await expect(t.manager.replaceManager(orchestrator.id, only.id)).rejects.toThrow(BotRuleError);
    } finally {
      await t.close();
    }
  });

  it("lists channels kept before the order existed by age, ahead of channels made since", async () => {
    const t = await openTestManager(join(dir.path, "bots.sqlite"));
    try {
      const a = await t.manager.create("A");
      await t.manager.create("B");
      await t.db.run(`DELETE FROM ${ORDER_TABLE}`);
      await t.manager.create("C");
      expect(await names(t)).toEqual(["A", "B", "C"]);
      await t.manager.setTeam(a.id, (await t.manager.list())[2]?.id);
      expect(await names(t)).toEqual(["A", "B", "C"]);
    } finally {
      await t.close();
    }
  });

  it("keeps one order for every channel: new and restored channels go last", async () => {
    const path = join(dir.path, "bots.sqlite");
    let t = await openTestManager(path);
    const ids: string[] = [];
    try {
      for (const name of ["A", "B", "C"]) ids.push((await t.manager.create(name)).id);
      const [a, b, c] = ids as [string, string, string];
      expect(await names(t)).toEqual(["A", "B", "C"]);
      expect((await t.manager.reorder([c, a, b])).map((bot) => bot.name)).toEqual(["C", "A", "B"]);

      // Every live bot exactly once.
      await expect(t.manager.reorder([c, a])).rejects.toThrow();
      await expect(t.manager.reorder([c, a, a])).rejects.toThrow();
      await expect(t.manager.reorder([c, a, b, botPrefix(a)])).rejects.toThrow();
      expect(await names(t)).toEqual(["C", "A", "B"]);

      await t.manager.create("D");
      expect(await names(t)).toEqual(["C", "A", "B", "D"]);
      await t.manager.delete(c);
      const live = (await t.manager.list()).map((bot) => bot.id);
      await t.manager.reorder([...live].reverse());
      expect(await names(t)).toEqual(["D", "B", "A"]);
      await t.manager.restore(c);
      expect(await names(t)).toEqual(["D", "B", "A", "C"]);
    } finally {
      await t.close();
    }
    t = await openTestManager(path);
    try {
      expect(await names(t)).toEqual(["D", "B", "A", "C"]);
    } finally {
      await t.close();
    }
  });
});
