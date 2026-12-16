import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { BACKGROUND_CONTEXT as ctx } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText } from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { createChannelHarnessOptions } from "../src/agent.ts";
import { ChannelManager } from "../src/channels.ts";
import { CLAUDE_AGENT_API } from "../src/compaction/native.ts";
import { exportChannel, importChannel } from "../src/move.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import { channelPrefix } from "../src/storage/registry.ts";
import { profileOf, tempDir } from "./helpers.ts";

// A store an earlier release's runtime wrote, as the server converts it to the channels' names
// (`earlier-store-converted.sql`, written by the server's conversion tests from
// `earlier-store.sql`). This runtime must read and go on with it as if it had written it.

const GOLDEN = join(dirname(fileURLToPath(import.meta.url)), "fixtures", "earlier-store-converted.sql");
const ADA = "f5624e80-a82d-40df-b319-53dd986cb176";
const BEA = "e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429";
const CY = "c0c555ce-f41a-45a6-9cc5-8a1127d83d5d";
const SUMMARY = "Summary: the person asked about message_bot and botID.";

type Context = { messages?: readonly { role: string; content: unknown }[] };

function text(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((block) => (block?.type === "text" ? String(block.text) : "")).join("");
}

/** The faux model and the two on the Claude Agent API the store's channels ran on, answering at once. */
function storeModels(without: readonly string[] = []) {
  const requests: { provider: string; context: Context; compact: boolean }[] = [];
  const models = createModels();
  for (const [provider, api, id] of [
    ["faux", undefined, "faux-1"],
    ["claude-subscription", CLAUDE_AGENT_API, "opus"],
    ["claude-slow", CLAUDE_AGENT_API, "slow"],
  ] as const) {
    if (without.includes(provider)) continue;
    const faux = fauxProvider({ provider, ...(api ? { api } : {}), models: [{ id }], tokensPerSecond: 4000 });
    faux.setResponses(
      Array.from({ length: 200 }, () => (context: unknown, options: unknown) => {
        const compact = !!options && typeof options === "object" && "channelCompact" in options;
        requests.push({ provider, context: context as Context, compact });
        if (compact) {
          return Object.assign(fauxAssistantMessage("", { stopReason: "stop" }), {
            channelCompaction: { summary: "A new summary." },
          });
        }
        const last = (context as Context).messages?.filter((message) => message.role === "user").at(-1);
        return fauxAssistantMessage([fauxText(`echo: ${text(last?.content)}`)]);
      }),
    );
    models.setProvider(faux.provider);
  }
  return { models, requests };
}

function convertedStore(dir: string): string {
  const path = join(dir, "channels.sqlite");
  const db = new DatabaseSync(path);
  db.exec(readFileSync(GOLDEN, "utf8"));
  db.close();
  return path;
}

async function openStore(path: string, without: readonly string[] = []) {
  const { models, requests } = storeModels(without);
  const db = await openSharedDatabase(path);
  const manager = await ChannelManager.open({
    db,
    harnessOptions: (channel, self) =>
      createChannelHarnessOptions({
        channel,
        models,
        profile: () => self.profiles?.resolve(self.assignedProfile(channel.id)) ?? profileOf({ provider: "faux", modelId: "faux-1" }),
      }),
  });
  return {
    manager,
    requests,
    close: async () => {
      await manager.close();
      await db.close();
    },
  };
}

/** Each table's columns and each index's columns, by name with `prefix` left out. */
function shape(path: string, prefix: string) {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    const tables = (db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'").all() as { name: string }[])
      .map((row) => row.name)
      .filter((name) => name.startsWith(prefix) || !/^channel_[0-9a-f]{32}_/.test(name));
    const result: Record<string, string[]> = {};
    for (const table of tables) {
      const columns = (db.prepare("SELECT name, type, \"notnull\", pk FROM pragma_table_info(?)").all(table) as Record<string, unknown>[])
        .map((column) => `${column.name} ${column.type} ${column.notnull} ${column.pk}`);
      const keys = (db.prepare("SELECT \"table\", \"from\", \"to\", on_delete FROM pragma_foreign_key_list(?)").all(table) as Record<string, unknown>[])
        .map((key) => `references ${key.table}(${key.to}) from ${key.from} ${key.on_delete}`);
      const indexes = (db.prepare(`
        SELECT il.name AS name, il."unique" AS "unique", group_concat(ii.name) AS columns
        FROM pragma_index_list(?) il, pragma_index_info(il.name) ii WHERE il.origin = 'c' GROUP BY il.name
      `).all(table) as Record<string, unknown>[]).map((index) => `index ${String(index.name).replace(prefix, "")} ${index.unique} ${index.columns}`);
      result[table.replace(prefix, "")] = [...columns, ...keys, ...indexes].sort();
    }
    return result;
  } finally {
    db.close();
  }
}

function indexCount(path: string, prefix: string): number {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    return (db.prepare("SELECT count(*) AS n FROM sqlite_master WHERE type = 'index' AND substr(name, 1, ?) = ?").get(prefix.length, prefix) as { n: number }).n;
  } finally {
    db.close();
  }
}

describe("a store an earlier release wrote, converted", () => {
  let dir: { path: string; cleanup: () => Promise<void> };
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  it("opens with its channels, threads, notes and memory", async () => {
    const store = await openStore(convertedStore(dir.path));
    try {
      expect((await store.manager.list()).map((channel) => channel.name).sort()).toEqual(["Ada", "Bea"]);
      expect((await store.manager.registry.listDeleted()).map((channel) => channel.id)).toEqual([CY]);
      expect((await store.manager.firstChannel())?.id).toBe(ADA);
      const ada = await store.manager.get(ADA);
      expect((await ada.conversations()).map((chat) => chat.conversationId)).toContain(35);
      expect((await store.manager.registry.memory(ADA))?.facts).toEqual(["Prefers short answers."]);
    } finally {
      await store.close();
    }
  });

  it("has the tables, columns and indexes of a store this release makes", async () => {
    const path = convertedStore(dir.path);
    const store = await openStore(path);
    await store.close();
    const fresh = join(dir.path, "fresh.sqlite");
    const made = await openStore(fresh);
    const record = await made.manager.create("New");
    await made.close();
    const converted = shape(path, channelPrefix(ADA));
    const expected = shape(fresh, channelPrefix(record.id));
    for (const table of Object.keys(expected)) expect(converted[table], table).toEqual(expected[table]);
    expect(indexCount(path, channelPrefix(ADA))).toBe(indexCount(fresh, channelPrefix(record.id)));
  });

  it("goes on from a native compaction on the same route, without compacting again", async () => {
    // Bea last ran on another model, whose route would compact again; with it gone, the
    // answer it was writing ends, and Bea goes back to the model it compacted on.
    const store = await openStore(convertedStore(dir.path), ["claude-slow"]);
    try {
      const bea = await store.manager.get(BEA);
      await (await bea.main()).waitForIdle(ctx);
      await bea.applyModel({ provider: "claude-subscription", modelId: "opus" }, "low");
      store.requests.length = 0;
      await (await bea.send("After the conversion.")).submission.wait(ctx);
      const asked = store.requests.filter((request) => !request.compact && request.provider === "claude-subscription");
      expect(asked.length).toBeGreaterThan(0);
      expect(asked.every((request) => request.context.messages?.some((message) => text(message.content).includes(SUMMARY)))).toBe(true);
      expect(store.requests.some((request) => request.compact)).toBe(false);
    } finally {
      await store.close();
    }
  });

  it("delivers the queued message with the channel it came from, and answers each to its chat", async () => {
    const store = await openStore(convertedStore(dir.path));
    try {
      const ada = await store.manager.get(ADA);
      const bea = await store.manager.get(BEA);
      const main = await bea.main();
      await main.waitForIdle(ctx);
      const entries = (await main.entries({ order: "ascending" }, 500, undefined, ctx)).items;
      const queued = entries.find((entry) => entry.model?.some((message) => text(message.content) === "Queued while it answers."));
      expect(queued?.kind).toBe("channel.input");
      expect((queued?.data as { fromChannel?: unknown } | undefined)?.fromChannel).toEqual({ channelId: ADA, conversationId: 1 });
      expect(await bea.replyTo(main.id, ADA)).toBe(1);
      expect(await ada.replyTo((await ada.main()).id, BEA)).toBe(1);
      expect(await ada.round((await ada.main()).id)).toBe(0);
    } finally {
      await store.close();
    }
  });

  it("keeps the extensions a subagent was refused refused", async () => {
    const path = convertedStore(dir.path);
    const db = new DatabaseSync(path, { readOnly: true });
    const prefix = channelPrefix(ADA);
    const refused = (db.prepare(`
      SELECT json_extract(r.content, '$.extensions.remove') AS removed FROM ${prefix}document_revisions r
      JOIN ${prefix}documents d ON d.id = r.document_id WHERE d.kind = 'pi.agent' AND r.content LIKE '%extensions%'
    `).all() as { removed: string }[]).flatMap((row) => JSON.parse(row.removed) as string[]);
    db.close();
    const store = await openStore(path);
    try {
      const options = createChannelHarnessOptions({
        channel: (await store.manager.get(ADA)).record,
        models: createModels(),
        profile: () => profileOf({ provider: "faux", modelId: "faux-1" }),
      });
      const settings = typeof options.settings === "function" ? options.settings() : options.settings;
      const installed = (settings?.extensions ?? []).map((extension) => extension.name);
      expect(refused).toEqual(["channel-subagent", "channel-preamble"]);
      for (const name of refused) expect(installed).toContain(name);
    } finally {
      await store.close();
    }
  });

  it("moves and purges a channel with all its indexes", async () => {
    const path = convertedStore(dir.path);
    const out = join(dir.path, "channel.sqlite");
    await exportChannel(path, ADA, out);
    expect(indexCount(out, channelPrefix(ADA))).toBe(16);
    const target = join(dir.path, "target.sqlite");
    const made = await openStore(target);
    await made.close();
    expect(importChannel(target, out)).toBe(ADA);
    expect(indexCount(target, channelPrefix(ADA))).toBe(16);

    const store = await openStore(path);
    try {
      await store.manager.purge(CY);
      const db = new DatabaseSync(path, { readOnly: true });
      const left = db.prepare("SELECT name FROM sqlite_master WHERE substr(name, 1, ?) = ?").all(channelPrefix(CY).length, channelPrefix(CY));
      db.close();
      expect(left).toEqual([]);
    } finally {
      await store.close();
    }
  });
});
