import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { ROOT_CONVERSATION_ID } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { type Channel, ChannelRuleError, NotFoundError } from "../src/channels.ts";
import { exportChannel, importChannel } from "../src/move.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import {
  ChannelRegistry,
  CHANNELS_TABLE,
  channelPrefix,
  FIRST_CHANNEL_NOTE,
  MEMORY_TABLE,
  NOTES_TABLE,
  prefixedObjects,
  THREADS_TABLE,
} from "../src/storage/registry.ts";
import { displayEntry } from "../src/transcript.ts";
import { TitleGenerator } from "../src/titles.ts";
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
    const t = await openTestManager(join(dir.path, "channels.sqlite"));
    try {
      const channel = await t.manager.get((await t.manager.create("Ada")).id);
      await (await channel.send("hello")).submission.wait(ctx);
      const main = await channel.main();
      const [last] = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items;
      if (!last) throw new Error("empty main");
      const model = { provider: "faux", modelId: "replacement" };
      await channel.applyModel(model, "low");
      const thread = await channel.fork({ entryId: Number(last.id) });
      const agent = await (await channel.conversation(thread.conversationId)).agent(ctx);
      expect(agent.model).toEqual(model);
      expect(agent.thinkingLevel).toBe("low");
    } finally {
      await t.close();
    }
  });

  it("creates and lists channels, each with a main-chat conversation", async () => {
    const t = await openTestManager(join(dir.path, "channels.sqlite"));
    try {
      expect(await t.manager.list()).toEqual([]);
      const alpha = await t.manager.create("  Alpha ");
      const beta = await t.manager.create("Beta");
      expect(alpha.name).toBe("Alpha");
      expect((await t.manager.list()).map((channel) => channel.name)).toEqual(["Alpha", "Beta"]);
      expect(beta.id).not.toBe(alpha.id);

      const main = await (await t.manager.get(alpha.id)).main();
      expect(main.id).toBe(ROOT_CONVERSATION_ID);
      // The default agent comes from the default profile's main model.
      expect((await main.agent(ctx)).model).toMatchObject(FAUX_MODEL);
    } finally {
      await t.close();
    }
  });

  it("takes a message named by its request id once, here and on the machine it moves to", async () => {
    const from = await openTestManager(join(dir.path, "channels.sqlite"));
    const out = join(dir.path, "channel.sqlite");
    const there = join(dir.path, "there.sqlite");
    let id = "";
    let first = 0;
    try {
      id = (await from.manager.create("Ada")).id;
      const { submission } = await (await from.manager.get(id)).send("Check the build.", undefined, 0, undefined, { requestId: "timer:1@1" });
      first = submission.id;
      await submission.wait(ctx);
    } finally {
      await from.close();
    }
    await exportChannel(join(dir.path, "channels.sqlite"), id, out);
    await (await openTestManager(there)).close();
    importChannel(there, out);
    const to = await openTestManager(there);
    try {
      const channel = await to.manager.get(id);
      const again = await channel.send("Check the build.", undefined, 0, undefined, { requestId: "timer:1@1", whenBusy: "reject" });
      expect(again.submission.id).toBe(first);
      const sent = (await (await channel.main()).entries({ order: "ascending" }, 50, undefined, ctx)).items.filter((entry) => entry.kind === "channel.input");
      expect(sent.length).toBe(1);
    } finally {
      await to.close();
    }
  });

  it("soft-deletes: closes and evicts the harness, releases the env once, refuses messages", async () => {
    const released: string[] = [];
    const t = await openTestManager(join(dir.path, "channels.sqlite"), {
      onChannelDeleted: async (record) => {
        released.push(record.id);
      },
    });
    try {
      const record = await t.manager.create("Alpha");
      const channel = await t.manager.get(record.id);
      expect(await t.manager.delete(record.id)).toBe(true);
      await expect(channel.harness.closed).resolves.toBeDefined();
      expect(released).toEqual([record.id]);
      await expect(t.manager.get(record.id)).rejects.toThrow(NotFoundError);
      await expect(t.manager.get(record.id)).rejects.toThrow(`channel ${record.id} was deleted`);
      expect(await t.manager.list()).toEqual([]);
      expect(await t.manager.delete(record.id)).toBe(false);
      expect(released).toEqual([record.id]);
      // Unknown channels keep their own error.
      await expect(t.manager.get("00000000-0000-4000-8000-000000000000")).rejects.toThrow(/no channel/);
    } finally {
      await t.close();
    }
  });

  it("restores a soft-deleted channel with its history and threads, ready to message", async () => {
    const path = join(dir.path, "channels.sqlite");
    const t = await openTestManager(path);
    let alphaId: string;
    let threadId: number;
    try {
      const alpha = await t.manager.create("Alpha");
      const beta = await t.manager.create("Beta");
      alphaId = alpha.id;
      const channel = await t.manager.get(alpha.id);
      const hello = await channel.send("hello");
      await expect(hello.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      const main = await channel.main();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      threadId = (await channel.fork({ entryId: last.id as unknown as number })).conversationId;
      const inThread = await channel.send("side note", threadId);
      await inThread.submission.wait(ctx);

      // Live channels are not restorable and never listed as deleted.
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
      // A restored channel comes back in its place: the list is by age.
      expect((await t.manager.list()).map((record) => record.name)).toEqual(["Alpha", "Beta"]);

      const restored = await t.manager.get(alpha.id);
      expect(restored.harness).not.toBe(channel.harness);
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
    // A restored channel loads at startup like any other.
    const reopened = await openTestManager(path);
    try {
      expect((await reopened.manager.list()).map((record) => record.id)).toContain(alphaId);
      const channel = await reopened.manager.get(alphaId);
      expect((await texts(channel)).at(-1)).toBe("echo: welcome back (n2)");
      expect(await texts(channel, threadId)).toHaveLength(4);
    } finally {
      await reopened.close();
    }
  });

  it("keeps the name the person gave a thread while its title was being made", async () => {
    const asked = Promise.withResolvers<void>();
    const made = Promise.withResolvers<string>();
    const t = await openTestManager(join(dir.path, "channels.sqlite"), {
      titles: new TitleGenerator(() => { asked.resolve(); return made.promise; }),
    });
    try {
      const record = await t.manager.create("Alpha");
      const channel = await t.manager.get(record.id);
      const main = await channel.main();
      await (await channel.send("hello")).submission.wait(ctx);
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      const threadId = (await channel.fork({ entryId: last.id as unknown as number })).conversationId;
      await (await channel.send("side note", threadId)).submission.wait(ctx);
      await asked.promise;
      await t.manager.registry.setThreadTitle(record.id, threadId, "My name");
      made.resolve("Generated title");
      await t.manager.titles?.idle();
      expect((await channel.threads()).map((thread) => thread.title)).toEqual(["My name"]);
    } finally {
      await t.close();
    }
  });

  it("deletes a thread at the source: its turn stops and a restart does not bring it back", async () => {
    const path = join(dir.path, "channels.sqlite");
    // 2 tokens/s: the thread's reply is still running when it is deleted.
    const t = await openTestManager(path, { tokensPerSecond: 2 });
    let channelId: string;
    let threadId: number;
    try {
      const record = await t.manager.create("Alpha");
      channelId = record.id;
      const channel = await t.manager.get(record.id);
      const main = await channel.main();
      await channel.send("hello");
      await channel.abort();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      threadId = (await channel.fork({ entryId: last.id as unknown as number })).conversationId;
      const sent = await channel.send("side note", threadId);
      for (let tries = 0; ; tries += 1) {
        const live = await channel.harness.inspect(ctx);
        if (live.tasks.some((task) => task.record.conversationId === threadId)) break;
        if (tries > 200) throw new Error("the thread's turn never started");
        await new Promise((resolve) => setTimeout(resolve, 20));
      }

      await expect(channel.deleteThread(main.id)).rejects.toThrow(ChannelRuleError);
      await (await channel.deleteThread(threadId)).stopped;
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "unanswered" });
      expect(await channel.threads()).toEqual([]);
      await expect(channel.conversation(threadId)).rejects.toThrow(NotFoundError);
      // Asked again, as after a failure, it is still deleted; one that never was is unknown.
      await (await channel.deleteThread(threadId)).stopped;
      await expect(channel.deleteThread(threadId + 1000)).rejects.toThrow(NotFoundError);
    } finally {
      await t.close();
    }
    // Pi Durable still holds the fork; startup reconciliation must not adopt it again.
    const reopened = await openTestManager(path);
    try {
      const channel = await reopened.manager.get(channelId);
      expect(await channel.threads()).toEqual([]);
      await expect(channel.conversation(threadId)).rejects.toThrow(NotFoundError);
    } finally {
      await reopened.close();
    }
  });

  /** A channel with one message answered, and a thread off it. */
  const withThread = async (t: Awaited<ReturnType<typeof openTestManager>>) => {
    const channel = await t.manager.get((await t.manager.create("Alpha")).id);
    await (await channel.send("hello")).submission.wait(ctx);
    const entryId = await channel.latestEntryId();
    return { channel, threadId: (await channel.fork({ entryId })).conversationId };
  };

  it("runs nothing in a deleted thread for a message sent as it is deleted", async () => {
    const t = await openTestManager(join(dir.path, "channels.sqlite"));
    try {
      const { channel, threadId } = await withThread(t);
      // Both orders: the message first, then the deletion first.
      const sent = channel.send("just in time", threadId);
      const deleted = channel.deleteThread(threadId);
      const late = channel.send("too late", threadId);
      const reply = channel.send("a reply", threadId, 0, undefined, { routing: "reply" });
      late.catch(() => {});
      await (await deleted).stopped;
      await expect((await sent).submission.wait(ctx)).resolves.toMatchObject({ status: "unanswered" });
      await expect(late).rejects.toThrow(NotFoundError);
      expect((await reply).conversation.id).toBe((await channel.main()).id);
      await (await reply).submission.wait(ctx);

      const said: string[] = [];
      for await (const entry of channel.ownEntries(threadId)) {
        const shown = displayEntry(entry);
        if (shown?.role === "assistant" && shown.text) said.push(shown.text);
      }
      expect(said).toEqual([]);
      const live = await channel.harness.inspect(ctx);
      expect([...live.tasks, ...live.submissions]).toEqual([]);
    } finally {
      await t.close();
    }
  });

  it("finishes a deletion that stopped after it was recorded, on the next open", async () => {
    const path = join(dir.path, "channels.sqlite");
    const t = await openTestManager(path, { tokensPerSecond: 2 });
    let channelId: string;
    let threadId: number;
    try {
      const record = await t.manager.create("Alpha");
      channelId = record.id;
      const channel = await t.manager.get(channelId);
      await channel.send("hello");
      await channel.abort();
      threadId = (await channel.fork({ entryId: await channel.latestEntryId() })).conversationId;
      await channel.send("side note", threadId);
      // Recorded, and then the runtime went away before the thread's turn was stopped.
      expect(await t.manager.registry.deleteThread(channelId, threadId)).toBe(true);
    } finally {
      await t.close();
    }
    const resumed: number[] = [];
    const reopened = await openTestManager(path, {
      onRecovered: (_channel, report) => resumed.push(...report.resumedConversations),
    });
    try {
      const channel = await reopened.manager.get(channelId);
      expect(resumed).not.toContain(threadId);
      await vi.waitFor(async () => {
        const live = await channel.harness.inspect(ctx);
        expect([...live.tasks, ...live.submissions]).toEqual([]);
      });
      for await (const entry of channel.ownEntries(threadId)) {
        expect(displayEntry(entry)?.text ?? "").not.toContain("echo: side note");
      }
    } finally {
      await reopened.close();
    }
  });

  it("counts a deleted thread's entries where the library copy ends, and not for memory", async () => {
    const t = await openTestManager(join(dir.path, "channels.sqlite"));
    try {
      const { channel, threadId } = await withThread(t);
      await (await channel.send("newest", threadId)).submission.wait(ctx);
      const newest = await channel.latestEntryId();
      await channel.deleteThread(threadId);
      expect(await channel.latestEntryId({ withDeleted: true })).toBeGreaterThanOrEqual(newest);
      expect(await channel.latestEntryId()).toBeLessThan(newest);
    } finally {
      await t.close();
    }
  });

  it("keeps a deleted channel's threads, and what it knows of deleted ones, through a restore", async () => {
    const path = join(dir.path, "channels.sqlite");
    let t = await openTestManager(path);
    try {
      const { channel, threadId } = await withThread(t);
      const kept = (await channel.fork({ entryId: await channel.latestEntryId() })).conversationId;
      await (await channel.deleteThread(threadId)).stopped;
      const deleted = await t.manager.registry.deletedThreads(channel.id);
      expect([...deleted.keys()]).toEqual([threadId]);
      await t.manager.delete(channel.id);
      await t.manager.restore(channel.id);
      const restored = await t.manager.get(channel.id);
      expect((await restored.threads()).map((thread) => thread.conversationId)).toEqual([kept]);
      expect(await t.manager.registry.deletedThreads(channel.id)).toEqual(deleted);
      // A thread begun since is never one deleted before.
      const begun = (await restored.fork({ entryId: await restored.latestEntryId() })).conversationId;
      expect(deleted.has(begun)).toBe(false);

      // A store of an earlier release has no times: they are set once, as it opens.
      await t.db.exec("ALTER TABLE channel_deleted_threads DROP COLUMN deleted_at");
      await t.close();
      const before = Date.now();
      t = await openTestManager(path);
      const filled = await t.manager.registry.deletedThreads(channel.id);
      expect(filled.get(threadId)).toBeGreaterThanOrEqual(before);
      await t.manager.registry.createTables();
      expect(await t.manager.registry.deletedThreads(channel.id)).toEqual(filled);
    } finally {
      await t.close();
    }
  });

  it("purges only a deleted channel: every row and table of it, nothing of the others", async () => {
    const purged: string[] = [];
    const t = await openTestManager(join(dir.path, "channels.sqlite"), {
      onChannelPurged: async (channelId) => {
        purged.push(channelId);
        return { removed: true };
      },
    });
    try {
      const a = await t.manager.create("Alpha");
      const b = await t.manager.create("Beta");
      const alpha = await t.manager.get(a.id);
      const sent = await alpha.send("remember me");
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      const main = await alpha.main();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!last) throw new Error("empty main");
      await alpha.fork({ entryId: last.id as unknown as number });
      const beta = await t.manager.get(b.id);
      await (await beta.send("hi")).submission.wait(ctx);
      await t.db.run(`INSERT INTO ${NOTES_TABLE} (name, text, updated_at) VALUES (?, ?, ?)`, "account", "plans", "");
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

      // Live channels are refused; nothing is touched.
      await expect(t.manager.purge(a.id)).rejects.toThrow(ChannelRuleError);
      expect((await prefixedObjects(t.db, a.prefix)).length).toBeGreaterThan(0);

      await t.manager.delete(a.id);
      await alpha.harness.closed;
      expect(await t.manager.purge(a.id)).toEqual({
        tables: expect.any(Number),
        environment: { removed: true },
      });
      expect(purged).toEqual([a.id]);
      expect(await t.db.all(`SELECT * FROM ${MEMORY_TABLE} WHERE channel_id = ?`, a.id)).toEqual([]);
      expect((await t.manager.registry.memory(b.id)).facts).toEqual(["Beta memory"]);

      // Every table under its prefix, its thread rows and its registry row are gone.
      expect(await prefixedObjects(t.db, a.prefix)).toEqual([]);
      expect(await t.db.all(`SELECT * FROM ${THREADS_TABLE} WHERE channel_id = ?`, a.id)).toEqual([]);
      expect(await t.db.all(`SELECT * FROM ${CHANNELS_TABLE} WHERE id = ?`, a.id)).toEqual([]);
      expect(await t.manager.listDeleted()).toEqual([]);
      await expect(t.manager.get(a.id)).rejects.toThrow(NotFoundError);
      expect(await t.manager.restore(a.id)).toBeUndefined();
      await expect(t.manager.purge(a.id)).rejects.toThrow(NotFoundError);

      // Other channels and shared tables are untouched, and Beta still works.
      expect(await prefixedObjects(t.db, b.prefix)).toEqual(betaObjects);
      expect(await t.manager.registry.listThreads(b.id)).toEqual(betaThreads);
      expect((await t.manager.list()).map((channel) => channel.name)).toEqual(["Beta"]);
      expect(await t.manager.registry.note("account")).toMatchObject({ text: "plans" });
      expect(await t.db.get(`SELECT count(*) AS n FROM ${NOTES_TABLE}`)).toEqual({ n: 1 });
      const again = await beta.send("still here?");
      await expect(again.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
    } finally {
      await t.close();
    }
  });

  it("makes a first channel that greets once, an ordinary channel that never comes back", async () => {
    const path = join(dir.path, "channels.sqlite");
    let t = await openTestManager(path);
    await t.manager.create("Channel", { first: true });
    const first = await t.manager.firstChannel();
    try {
      expect((await t.manager.list()).map((channel) => channel.name)).toEqual(["Channel"]);
      if (!first) throw new Error("no first channel");
      const channel = await t.manager.get(first.id);
      expect(await channel.greet()).toBe(true);
      expect(await channel.greet()).toBe(false);
      // The greeting's input reaches the model, never the chat.
      expect(await channel.firstUserText((await channel.main()).id)).toBeUndefined();

      // Nothing about it is fixed: it is renamed and deleted.
      const helper = await t.manager.create("Helper");
      await t.manager.rename(first.id, "Juniper");
      expect(await t.manager.record(first.id)).toMatchObject({ name: "Juniper" });
      await t.manager.delete(first.id);
      await t.manager.purge(first.id);
      await t.manager.delete(helper.id);
      await t.manager.purge(helper.id);
    } finally {
      await t.close();
    }
    // A restart with no channels left makes none.
    t = await openTestManager(path);
    try {
      expect(await t.manager.list()).toEqual([]);
      expect(await t.manager.firstChannel()).toBeUndefined();
    } finally {
      await t.close();
    }
  });

  it("opens a first channel whose start stopped before it opened, rather than making another", async () => {
    const path = join(dir.path, "channels.sqlite");
    const id = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
    const stopped = await openSharedDatabase(path);
    const registry = new ChannelRegistry(stopped);
    await registry.createTables();
    await registry.insertFirstChannel({
      id,
      name: "Channel",
      prefix: channelPrefix(id),
      createdAt: new Date().toISOString(),
    });
    await stopped.close();
    const t = await openTestManager(path);
    try {
      expect((await t.manager.list()).map((channel) => channel.id)).toEqual([id]);
      expect((await t.manager.firstChannel())?.id).toBe(id);
      expect(await (await t.manager.get(id)).greet()).toBe(true);
    } finally {
      await t.close();
    }
  });

  it("turns an earlier release's Admin Channel into an ordinary first channel", async () => {
    const path = join(dir.path, "channels.sqlite");
    const admin = "0b9e1c2d-3f4a-4b5c-8d6e-7f8091a2b3c4";
    const ada = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
    const earlier = await openSharedDatabase(path);
    await earlier.exec(`
      CREATE TABLE channel_groups (id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL) STRICT;
      CREATE TABLE ${CHANNELS_TABLE} (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, schema_prefix TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL, deleted_at TEXT, kind TEXT NOT NULL DEFAULT 'channel',
        is_manager INTEGER NOT NULL DEFAULT 0, manager_id TEXT, profile TEXT,
        group_id TEXT REFERENCES channel_groups(id) ON DELETE SET NULL,
        is_orchestrator INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE UNIQUE INDEX channels_one_admin ON ${CHANNELS_TABLE}(kind) WHERE kind = 'admin';
    `);
    await earlier.run(
      `INSERT INTO ${CHANNELS_TABLE} (id, name, schema_prefix, created_at, kind) VALUES (?, 'Admin Channel', ?, '2026-11-01T00:00:00.000Z', 'admin'), (?, 'Ada', ?, '2026-11-02T00:00:00.000Z', 'channel')`,
      admin,
      channelPrefix(admin),
      ada,
      channelPrefix(ada),
    );
    await earlier.close();

    const t = await openTestManager(path);
    try {
      expect((await t.manager.list()).map((channel) => [channel.id, channel.name])).toEqual([
        [admin, "Admin Channel"],
        [ada, "Ada"],
      ]);
      expect(await t.manager.registry.note(FIRST_CHANNEL_NOTE)).toMatchObject({ text: admin });
      expect(
        await t.db.all(`SELECT name FROM pragma_table_info('${CHANNELS_TABLE}') WHERE name = 'kind'`),
      ).toEqual([]);
      expect(
        await t.db.all("SELECT name FROM sqlite_master WHERE name = 'channels_one_admin'"),
      ).toEqual([]);
      expect((await t.manager.rename(admin, "Juniper")).name).toBe("Juniper");
    } finally {
      await t.close();
    }
  });
});

async function texts(channel: Channel, conversationId?: number): Promise<string[]> {
  const conversation = await channel.conversation(conversationId);
  const page = await conversation.entries({ order: "ascending" }, 200, undefined, ctx);
  return page.items.flatMap((entry) => {
    const shown = displayEntry(entry);
    return shown ? [shown.text] : [];
  });
}

