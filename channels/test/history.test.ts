import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import { expect, it } from "vitest";
import type { ConversationHistory, ConversationSnapshot } from "../src/protocol.ts";
import { tempDir } from "./helpers.ts";
import { startTestRuntime } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

it("pages a reopened channel through hidden entries back to the first message", async () => {
  const dir = await tempDir();
  const app = await startTestRuntime(dir.path, { models: createModels() });
  const server = await FakeServer.open(app.socket);
  try {
    const channel = await app.manager.get((await app.manager.create("Ada")).id);
    const main = await channel.main();
    const target = { channelId: channel.record.id, conversationId: main.id };
    await main.commit(async (tx) => {
      for (let i = 0; i < 603; i++) {
        await tx.appendEntry(main.id, i >= 202 && i < 600 ? { kind: "hidden" } : {
          kind: "channel.input", model: [{ role: "user", content: String(i), timestamp: i }],
        });
      }
    }, BACKGROUND_CONTEXT);
    await server.request("conversation.open", target);
    await server.request("conversation.close", target);
    const snapshot = await server.request<ConversationSnapshot>("conversation.open", target);
    expect(snapshot.entries.map((entry) => entry.text)).toEqual(["600", "601", "602"]);
    // A new live entry between reads must not shift the page boundary.
    await main.commit((tx) => tx.appendEntry(main.id, {
      kind: "channel.input", model: [{ role: "user", content: "live", timestamp: 700 }],
    }), BACKGROUND_CONTEXT);
    let before = snapshot.beforeEntryId;
    let entries = snapshot.entries;
    while (before !== undefined) {
      const beforeEntryId = before;
      const page = await server.request<ConversationHistory>("conversation.history", { ...target, beforeEntryId });
      expect(page.entries.every((entry) => entry.id < beforeEntryId)).toBe(true);
      expect(page.beforeEntryId ?? -1).toBeLessThan(before);
      before = page.beforeEntryId;
      entries = [...page.entries, ...entries];
    }
    expect(entries.map((entry) => entry.text)).toEqual([
      ...Array.from({ length: 202 }, (_, i) => String(i)), "600", "601", "602",
    ]);

    // An export reads from the end, and the main chat without its id.
    const newest = await server.request<ConversationHistory>("conversation.history", {
      channelId: target.channelId, beforeEntryId: Number.MAX_SAFE_INTEGER,
    });
    expect(newest.entries.at(-1)?.text).toBe("live");

    // More than one request's scan budget of invisible bookkeeping.
    // A cursor must survive both an empty snapshot and an empty reply.
    await main.commit(async (tx) => {
      for (let i = 0; i < 1_001; i++) await tx.appendEntry(main.id, { kind: "hidden" });
    }, BACKGROUND_CONTEXT);
    const hidden = await server.request<ConversationSnapshot>("conversation.open", target);
    expect(hidden.entries).toEqual([]);
    const empty = await server.request<ConversationHistory>("conversation.history", {
      ...target, beforeEntryId: hidden.beforeEntryId,
    });
    expect(empty.entries).toEqual([]);
    const older = await server.request<ConversationHistory>("conversation.history", {
      ...target, beforeEntryId: empty.beforeEntryId,
    });
    expect(older.entries.at(-1)?.text).toBe("live");

    // A thread starts with the message it was forked from. Older parent
    // entries supply context to the model but must not appear in the thread.
    const origin = entries.at(-1)!;
    const thread = await channel.fork({ entryId: origin.id });
    const child = await channel.conversation(thread.conversationId);
    await child.commit(async (tx) => {
      for (let i = 0; i < 201; i++) {
        await tx.appendEntry(child.id, { kind: "channel.input", model: [{ role: "user", content: String(i), timestamp: i }] });
      }
    }, BACKGROUND_CONTEXT);
    const fork = { channelId: target.channelId, conversationId: child.id };
    const opened = await server.request<ConversationSnapshot>("conversation.open", fork);
    expect(opened.threadOrigin).toEqual(origin);
    expect(opened.entries).toHaveLength(200);
    const first = await server.request<ConversationHistory>("conversation.history", { ...fork, beforeEntryId: opened.beforeEntryId });
    expect(first.entries.map((entry) => entry.text)).toEqual(["0"]);
    expect(first.beforeEntryId).toBeUndefined();
  } finally {
    await server.close();
    await app.close();
    await dir.cleanup();
  }
});
