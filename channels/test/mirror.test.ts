import type { EntryRecord } from "@earendil-works/pi-durable";
import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText, fauxThinking, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { mirrorItems } from "../src/mirror.ts";
import { type DisplayEntry, displayEntry } from "../src/transcript.ts";
import { channelFile } from "../src/woven-tools.ts";
import type { ChannelSummary, ConversationSnapshot, MirrorChannel, ThreadSummary } from "../src/protocol.ts";
import { echoModels, tempDir } from "./helpers.ts";
import { startTestRuntime, type TestRuntime } from "./runtime.ts";
import { FakeServer, type HostHandlers } from "./ws-client.ts";

/** The server's side of the library copy: what it stored, and its checkpoints. */
class Library {
  readonly channels = new Map<string, MirrorChannel[]>();
  readonly purged: string[] = [];
  checkpoints: { channels: Record<string, number> } = { channels: {} };
  failPurge = false;
  failPush = false;
  /** A push of a deleted channel failed. */
  refusedDeleted = false;
  /** Runs once, while the next push is being saved. */
  whileSaving: (() => Promise<unknown>) | undefined;

  handlers(): HostHandlers {
    return {
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => structuredClone(this.checkpoints),
      "mirror.channel": (push) => {
        if (this.failPush) {
          if (push.channel.deleted) this.refusedDeleted = true;
          throw new Error("library busy");
        }
        const save = () => {
          this.channels.set(push.channel.id, [...(this.channels.get(push.channel.id) ?? []), push]);
          this.checkpoints.channels[push.channel.id] = push.upTo;
          return {};
        };
        const meanwhile = this.whileSaving;
        this.whileSaving = undefined;
        return meanwhile ? meanwhile().then(save) : save();
      },
      "mirror.purge": ({ channelId }) => {
        if (this.failPurge) throw new Error("library busy");
        this.purged.push(channelId);
        delete this.checkpoints.channels[channelId];
        return {};
      },
    };
  }

  /** Every item pushed for a channel, in push order. */
  items(channelId: string) {
    return (this.channels.get(channelId) ?? []).flatMap((push) => push.items);
  }
}

describe("the library copy", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: TestRuntime;
  let library: Library;
  let server: FakeServer;
  beforeEach(async () => {
    dir = await tempDir();
    library = new Library();
    app = await startTestRuntime(dir.path, {
      models: echoModels().models,
      mirror: { debounceMs: 10, sweepMs: 60_000 },
    });
    server = await FakeServer.open(app.socket, library.handlers());
  });
  afterEach(async () => {
    await server.close();
    await app.close();
    await dir.cleanup();
  });

  const say = async (channelId: string, text: string, answer: string) => {
    await server.request("message.send", { channelId, text });
    await server.until(() => library.items(channelId).some((item) => item.text === answer));
  };

  it("pushes a channel's finished items once, above the server's checkpoint, and resends the same keys", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    await say(channel.id, "hello", "echo: hello (n1)");
    await say(channel.id, "again", "echo: again (n2)");
    const items = library.items(channel.id);
    expect(items.map((item) => [item.kind, item.text])).toEqual([
      ["user", "hello"],
      ["assistant", "echo: hello (n1)"],
      ["user", "again"],
      ["assistant", "echo: again (n2)"],
    ]);
    expect(new Set(items.map((item) => item.key)).size).toBe(4);
    const last = library.channels.get(channel.id)?.at(-1);
    expect(last).toMatchObject({
      channel: { id: channel.id, name: "Ada", deleted: false },
      conversations: [{ conversationId: 1, kind: "main" }],
    });

    // A new connection asks for the checkpoints again: nothing above them, nothing sent.
    await server.close();
    server = await FakeServer.open(app.socket, library.handlers());
    await server.until(() => server.calls("mirror.checkpoints").length > 0);
    await app.mirror.sweep();
    expect(library.items(channel.id)).toHaveLength(4);

    // A server that lost its copy gets everything again, under the same keys.
    library.checkpoints.channels = {};
    await server.close();
    server = await FakeServer.open(app.socket, library.handlers());
    await server.until(() => library.items(channel.id).length === 8);
    expect(library.items(channel.id).slice(4).map((item) => item.key)).toEqual(items.map((item) => item.key));
  });

  it("tells the library of a thread's new name and its deletion at once, and of the deletion on every connection", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    await say(channel.id, "hello", "echo: hello (n1)");
    const entryId = Number(library.items(channel.id).at(-1)?.key);
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", { channelId: channel.id, entryId });
    const last = () => library.channels.get(channel.id)?.at(-1);
    const copy = () => last()?.conversations.find((chat) => chat.conversationId === thread.conversationId);
    await server.until(() => copy() !== undefined);
    // The sweep is a minute away: only the change itself brings these.
    await server.request("thread.setTitle", { channelId: channel.id, conversationId: thread.conversationId, title: "Menu" });
    await server.until(() => copy()?.title === "Menu");
    await server.request("thread.delete", { channelId: channel.id, conversationId: thread.conversationId });
    await server.until(() => last()?.deletedThreads?.some((gone) => gone.conversationId === thread.conversationId) === true);
    expect(copy()).toBeUndefined();
    // Told once: later pushes on this connection leave the list out.
    await say(channel.id, "again", "echo: again (n2)");
    expect(last()?.deletedThreads).toBeUndefined();

    // A server that did not save that push hears it again.
    library.channels.clear();
    await server.close();
    server = await FakeServer.open(app.socket, library.handlers());
    await server.until(() => last()?.deletedThreads?.some((gone) => gone.conversationId === thread.conversationId) === true);
  });

  it("drops a purged channel's copy, again on the next connection when the server could not", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Gone" });
    await say(channel.id, "hello", "echo: hello (n1)");
    await server.request("channels.delete", { channelId: channel.id });
    await server.until(() => library.channels.get(channel.id)?.at(-1)?.channel.deleted === true);

    library.failPurge = true;
    await server.request("channels.purge", { channelId: channel.id });
    expect(library.purged).toEqual([]);
    library.failPurge = false;
    await server.close();
    server = await FakeServer.open(app.socket, library.handlers());
    await server.until(() => library.purged.length === 1);
    expect(library.purged).toEqual([channel.id]);
  });

  it("still tells the library of a purge after a restart, from its own note alone", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Gone" });
    await say(channel.id, "hello", "echo: hello (n1)");
    await server.request("channels.delete", { channelId: channel.id });
    library.failPurge = true;
    await server.request("channels.purge", { channelId: channel.id });
    await server.close();
    await app.close();
    library.failPurge = false;
    // Nothing the library says points to it.
    library.checkpoints.channels = {};
    app = await startTestRuntime(dir.path, { models: echoModels().models, mirror: { debounceMs: 10, sweepMs: 60_000 } });
    server = await FakeServer.open(app.socket, library.handlers());
    await server.until(() => library.purged.length === 1);
    expect(library.purged).toEqual([channel.id]);
    // Told: not again.
    await expect.poll(() => app.manager.registry.purged()).toEqual([]);
    await app.mirror.sweep();
    expect(library.purged).toEqual([channel.id]);
  });

  it("tells the library of a purge it could not take at the next sweep, on the same connection", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Gone" });
    await say(channel.id, "hello", "echo: hello (n1)");
    await server.request("channels.delete", { channelId: channel.id });
    library.failPurge = true;
    await server.request("channels.purge", { channelId: channel.id });
    await app.mirror.sweep();
    expect(library.purged).toEqual([]);
    library.failPurge = false;
    await app.mirror.sweep();
    expect(library.purged).toEqual([channel.id]);
  });

  it("does not take in a moved channel that was purged here", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Gone" });
    await say(channel.id, "hello", "echo: hello (n1)");
    const out = join(dir.path, "out");
    await mkdir(out);
    await server.request("channels.suspend", { channelId: channel.id });
    await server.request("channels.export", { channelId: channel.id, dir: out });
    await server.request("channels.resume", { channelId: channel.id });
    await server.request("channels.delete", { channelId: channel.id });
    library.failPurge = true;
    await server.request("channels.purge", { channelId: channel.id });
    await expect(server.request("channels.import", { dir: out })).rejects.toThrow("deleted for good");
    const { registry } = app.manager;
    const nowhere = async () => [...(await registry.list()), ...(await registry.listDeleted())].map(({ id }) => id);
    expect(await nowhere()).toEqual([]);
    // What the server does with a move it gives back: nothing is left, and the purge is still to be told.
    await server.request("channels.remove", { channelId: channel.id });
    expect(await nowhere()).toEqual([]);
    library.failPurge = false;
    await app.mirror.sweep();
    expect(library.purged).toEqual([channel.id]);
  });

  it("never takes a channel for purged that is restored meanwhile, or that it does not have", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Back" });
    await say(channel.id, "hello", "echo: hello (n1)");
    await server.request("channels.delete", { channelId: channel.id });
    await server.until(() => library.channels.get(channel.id)?.at(-1)?.channel.deleted === true);
    await server.close();

    // The person restores it just after the look for a live one.
    const { registry } = app.manager;
    const get = registry.get.bind(registry);
    vi.spyOn(registry, "get").mockImplementation(async (id) => {
      const found = await get(id);
      if (id === channel.id && !found) await registry.restore(id);
      return found;
    });
    // As after a lost or empty database, or one an import has not filled yet.
    library.checkpoints.channels["0190a000-0000-4000-8000-000000000001"] = 7;
    server = await FakeServer.open(app.socket, library.handlers());
    await server.until(() => server.calls("mirror.checkpoints").length > 0);
    await app.mirror.sweep();
    await registry.restore(channel.id);
    await app.mirror.sweep();
    expect(await get(channel.id)).toBeDefined();
    expect(library.purged).toEqual([]);
  });

  it("purges a channel only once the library has the threads deleted just before", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Gone" });
    await say(channel.id, "hello", "echo: hello (n1)");
    const entryId = Number(library.items(channel.id).at(-1)?.key);
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", { channelId: channel.id, entryId });
    library.failPush = true;
    await server.request("thread.delete", { channelId: channel.id, conversationId: thread.conversationId });
    await server.request("channels.delete", { channelId: channel.id });
    await expect(server.request("channels.purge", { channelId: channel.id })).rejects.toThrow("Try again");
    expect(library.purged).toEqual([]);

    library.failPush = false;
    library.channels.clear();
    await server.request("channels.purge", { channelId: channel.id });
    expect(library.purged).toEqual([channel.id]);
    expect(library.channels.get(channel.id)?.flatMap((push) => push.deletedThreads ?? [])).toMatchObject([
      { conversationId: thread.conversationId },
    ]);
  });

  it("refuses a purge when the channel was restored and lost a thread while the library was told", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Gone" });
    await say(channel.id, "hello", "echo: hello (n1)");
    const entryId = Number(library.items(channel.id).at(-1)?.key);
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", { channelId: channel.id, entryId });
    // The library has yet to hear of the deletion, so the purge has something to save.
    library.failPush = true;
    await server.request("channels.delete", { channelId: channel.id });
    await server.until(() => library.refusedDeleted);
    library.failPush = false;
    library.whileSaving = async () => {
      await server.request("channels.restore", { channelId: channel.id });
      await server.request("thread.delete", { channelId: channel.id, conversationId: thread.conversationId });
      await server.request("channels.delete", { channelId: channel.id });
    };
    await expect(server.request("channels.purge", { channelId: channel.id })).rejects.toThrow("Try again");
    expect(library.whileSaving).toBeUndefined();
    expect(library.purged).toEqual([]);

    await server.request("channels.purge", { channelId: channel.id });
    expect(library.purged).toEqual([channel.id]);
    expect(library.channels.get(channel.id)?.flatMap((push) => push.deletedThreads ?? [])).toMatchObject([
      { conversationId: thread.conversationId },
    ]);
  });
});

describe("a channel's turns in the library", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: TestRuntime;
  let server: FakeServer;
  let library: Library;
  // Woven's tools answer with a value, given also as its JSON text.
  const places = { machines: [{ id: "studio", name: "Studio", runtimes: ["piDurable"] }] };
  const placesText = JSON.stringify(places);
  afterEach(async () => {
    await server.close();
    await app.close();
    await dir.cleanup();
  });

  /**
   * A channel that looks something up with a Woven tool (thinking first), then answers. The server's
   * Woven tools answer from here.
   */
  const start = async (debounceMs = 10) => {
    dir = await tempDir();
    const faux = fauxProvider({ tokensPerSecond: 5000 });
    type Context = { messages?: { role: string; content: unknown; toolName?: string }[] };
    const step = (context: unknown) => {
      const messages = (context as Context).messages ?? [];
      const last = messages.at(-1);
      if (last?.role === "toolResult") return fauxAssistantMessage([fauxText("Here it is.")]);
      if (last?.role === "user" && JSON.stringify(last.content).includes("look it up")) {
        return fauxAssistantMessage([fauxThinking("Ask Woven first."), fauxText("Checking."), fauxToolCall("woven_list_places", {})], { stopReason: "toolUse" });
      }
      return fauxAssistantMessage([fauxText("ok")]);
    };
    faux.setResponses(Array.from({ length: 100 }, () => step));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models, mirror: { debounceMs, sweepMs: 600_000 } });
    library = new Library();
    server = await FakeServer.open(app.socket, {
      ...library.handlers(),
      "tools.list": () => ({
        allowed: true,
        instructions: "",
        tools: ["list_places"].map((name) => ({
          name,
          description: name,
          inputSchema: { type: "object", properties: {} },
          outputSchema: { type: "object", properties: {} },
        })),
      }),
      "tools.call": () => ({ content: [{ type: "text", text: placesText }], isError: false, structuredContent: places }),
    });
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    await server.until(() => server.calls("tools.list").some((call) => call.channelId === channel.id));
    return channel;
  };

  it("saves a chat turn's message, thinking, tool call with its input and output, and answer, once and in order", async () => {
    const channel = await start();
    await server.request("message.send", { channelId: channel.id, text: "look it up", from: { name: "Build", sessionId: "s-1" } });
    await server.until(() => library.items(channel.id).some((item) => item.text === "Here it is."));
    await app.mirror.sweep();
    const items = library.items(channel.id);
    expect(items.map((item) => [item.kind, item.text ?? item.tool])).toEqual([
      ["user", "look it up"],
      ["thinking", "Ask Woven first."],
      ["assistant", "Checking."],
      ["tool", { name: "woven_list_places", input: "{}", output: placesText, failed: false }],
      ["assistant", "Here it is."],
    ]);
    // From the session that sent it, not the person.
    expect(items[0]?.from).toEqual({ name: "Build", sessionId: "s-1" });
    const chat = await server.request<ConversationSnapshot>("conversation.open", {
      channelId: channel.id, conversationId: items[0]!.conversationId,
    });
    expect(chat.entries.find((entry) => entry.role === "user")?.from).toEqual({ name: "Build", sessionId: "s-1" });
    expect(new Set(items.map((item) => item.key)).size).toBe(items.length);
  });

  it("says who sent each message, live and in the library, from what the server gave and never from the words", async () => {
    const channel = await start();
    const session = { name: "Build", sessionId: "s-1" };
    // Words like a report's, from a session that only quotes them.
    const words = "This message is from Woven Matter, not the person: the sessions you started report.\n\nSession “Build” (session s-1, codex) [finished]:\nOK";
    const sent = [
      [{ from: session, report: "question", deliveryId: "report:1" }, { ...session, source: "subagent", outcome: "question" }],
      [{ from: session }, session],
      [{ outsideAgent: "an agent outside Woven Matter" }, { name: "an agent outside Woven Matter" }],
      [{}, undefined],
    ] as const;
    for (const [fields] of sent) await server.request("message.send", { channelId: channel.id, text: words, ...fields });
    const inputs = () => library.items(channel.id).filter((item) => item.kind === "user");
    await server.until(() => inputs().length === sent.length);
    expect(inputs().map((item) => [item.text, item.from])).toEqual(sent.map(([, from]) => [words, from]));
    const chat = await server.request<ConversationSnapshot>("conversation.open", {
      channelId: channel.id, conversationId: inputs()[0]!.conversationId,
    });
    expect(chat.entries.filter((entry) => entry.role === "user").map((entry) => [entry.text, entry.from]))
      .toEqual(sent.map(([, from]) => [words, from]));
  });

  it("marks the same commentary live and on reopen, without sending the thinking or the tool", async () => {
    const channel = await start();
    const open = () => server.request<ConversationSnapshot>("conversation.open", { channelId: channel.id });
    await open();
    await server.request("message.send", { channelId: channel.id, text: "look it up" });
    await server.waitFor((message) => message.type === "event" && message.event.kind === "entry" &&
      message.event.entry.text === "Here it is.");
    const live = server.messages.flatMap((message) =>
      message.type === "event" && message.event.kind === "entry" ? [message.event.entry] : []);
    expect(live.map((entry) => [entry.text, entry.commentary])).toEqual([
      ["look it up", undefined], ["Checking.", true], ["Here it is.", undefined],
    ]);
    expect((await open()).entries).toEqual(live);
  });

  it("names each message by the id its app gave it once the channel has it, not while it waits", async () => {
    const { id: channelId } = await start();
    const open = () => server.request<ConversationSnapshot>("conversation.open", { channelId });
    const names = (entries: readonly DisplayEntry[]) =>
      entries.filter((entry) => entry.role === "user").map((entry) => [entry.text, entry.clientId]);
    const tool = server.handlers["tools.call"]!;
    const gate = Promise.withResolvers<void>();
    server.handlers["tools.call"] = async (params) => {
      await gate.promise;
      return tool(params);
    };
    await open();
    try {
      await server.request("message.send", { channelId, text: "look it up", clientId: "a" });
      await server.until(() => server.calls("tools.call").length > 0);
      // The same words twice, waiting for the running tool, and the same again from an agent.
      await server.request("message.send", { channelId, text: "again", clientId: "b" });
      await server.request("message.send", { channelId, text: "again", clientId: "c" });
      await server.request("message.send", { channelId, text: "again", outsideAgent: "an agent" });
      expect(names((await open()).entries)).toEqual([["look it up", "a"]]);
    } finally {
      gate.resolve();
    }
    await server.until(() => library.items(channelId).some((item) => item.text === "ok"));
    const { entries } = await open();
    expect(names(entries)).toEqual([["look it up", "a"], ["again", "b"], ["again", "c"], ["again", undefined]]);
    const live = new Map(server.messages.flatMap((message) =>
      message.type === "event" && message.event.kind === "entry" ? [[message.event.entry.id, message.event.entry] as const] : []));
    expect(names([...live.values()])).toEqual(names(entries));
  });

  it("adds a message its app sends again once, and again when a stop withdrew it", async () => {
    const { id: channelId } = await start();
    const open = () => server.request<ConversationSnapshot>("conversation.open", { channelId });
    const send = (text: string, clientId: string) => server.request("message.send", { channelId, text, clientId });
    const tool = server.handlers["tools.call"]!;
    const gate = Promise.withResolvers<void>();
    server.handlers["tools.call"] = async (params) => {
      await gate.promise;
      return tool(params);
    };
    const waiting = () => server.messages.flatMap((message) =>
      message.type === "event" && message.event.kind === "waiting" ? [message.event.waiting] : []);
    const revision = () => server.messages.reduce((newest, message) =>
      message.type === "event" && message.event.kind === "waiting" ? message.event.revision : newest, 0);
    const before = (await open()).revision;
    try {
      const straight = await send("look it up", "a") as { revision: number };
      await server.until(() => server.calls("tools.call").length > 0);
      // It never waited, which a list as new as it says.
      await server.until(() => revision() >= straight.revision);
      expect(waiting()).toEqual([[]]);
      // Already said, and then one that waits for the running tool: each answer says which.
      const said = await send("look it up", "a");
      const { entries: [entry] } = await open();
      expect(said).toMatchObject({ duplicate: true, entry: entry?.id });
      const first = await send("again", "b");
      expect(first).toMatchObject({ revision: expect.any(Number) });
      const queued = await send("again", "b");
      expect(queued).toMatchObject({ duplicate: true });
      expect(queued).not.toHaveProperty("entry");
      // The same words on purpose.
      await send("again", "c");
      await server.until(() => waiting().at(-1)?.length === 2);
      expect(waiting().at(-1)).toEqual(["b", "c"]);
      // A list as new as the answer names the message, and one from before it says so.
      const { revision: taken } = first as { revision: number };
      expect(before).toBeLessThan(taken);
      expect(revision()).toBeGreaterThanOrEqual(taken);
      const again = await open();
      expect(again.waiting).toEqual(["b", "c"]);
      expect(again.revision).toBeGreaterThanOrEqual(taken);
      // Another device stops the reply: neither will come, and everyone who has the chat open hears of it.
      const stopped = server.request("conversation.abort", { channelId });
      await server.until(() => waiting().at(-1)?.length === 0);
      gate.resolve();
      await stopped;
    } finally {
      gate.resolve();
    }
    // Sent again after all, it is there once.
    await send("again", "b");
    expect(await send("again", "b")).toMatchObject({ duplicate: true });
    await server.until(() => library.items(channelId).some((item) => item.text === "ok"));
    const { entries, waiting: left } = await open();
    expect(entries.filter((entry) => entry.role === "user").map((entry) => [entry.text, entry.clientId]))
      .toEqual([["look it up", "a"], ["again", "b"]]);
    expect(left).toEqual([]);
  });

  it.each([true, false])("distinguishes a steer from a fresh request after a tool (stop first: %s)", async (stop) => {
    const { id: channelId } = await start();
    const channel = await app.manager.get(channelId);
    const open = () => server.request<ConversationSnapshot>("conversation.open", { channelId });
    const send = (text: string) => server.request("message.send", { channelId, text });
    const tool = server.handlers["tools.call"]!;
    const gate = Promise.withResolvers<void>();
    server.handlers["tools.call"] = async (params) => {
      await gate.promise;
      return tool(params);
    };
    await open();
    await send("look it up");
    await server.until(() => server.calls("tools.call").length > 0);
    try {
      if (stop) {
        // Hold the tool until the abort is committed, not for a guessed time.
        const aborted = server.request("conversation.abort", { channelId });
        await expect.poll(async () => (await channel.harness.inspect(BACKGROUND_CONTEXT)).tasks
          .some((task) => task.record.abortRequested)).toBe(true);
        gate.resolve();
        await aborted;
      }
      await send("another request");
    } finally {
      gate.resolve();
    }
    await server.until(() => library.items(channelId).some((item) => item.text === "ok"));
    await server.waitFor((message) => message.type === "event" && message.event.kind === "entry" && message.event.entry.text === "ok");
    const live = server.messages.flatMap((message) =>
      message.type === "event" && message.event.kind === "entry" ? [message.event.entry] : []);
    expect(live.map((entry) => entry.text)).toEqual(["look it up", "Checking.", "another request", "ok"]);
    expect(live[2]?.steering).toBe(stop ? undefined : true);
    expect((await open()).entries).toEqual(live);
    expect(library.items(channelId).filter((item) => item.kind === "user").map((item) => item.steering))
      .toEqual([undefined, stop ? undefined : true]);
    if (stop) {
      const events = server.messages.flatMap((message) => message.type === "event" ? [message.event] : []);
      const start = events.findLastIndex((event) => event.kind === "run" && event.state === "start");
      expect(events[start - 1]).toMatchObject({ kind: "entry", entry: { text: "another request" } });
    }
  });

  it.each(["before the call", "as the call is prepared", "as the call goes out"])("refuses a tool call of a thread deleted %s", async (when) => {
    const { id: channelId } = await start();
    const channel = await app.manager.get(channelId);
    // Until the channel has the tools the server listed.
    await expect.poll(async () => {
      await (await channel.send("look it up")).submission.wait(BACKGROUND_CONTEXT);
      return server.calls("tools.call").map((call) => call.conversation);
    }).toEqual([{ id: 1 }]);
    const { conversationId } = await channel.fork({ entryId: await channel.latestEntryId() });
    // The call asks which chat it is from before it starts, and again as it goes to the server.
    let asks = when === "before the call" ? 1 : when === "as the call goes out" ? 2 : 0;
    const chat = channel.chat.bind(channel);
    vi.spyOn(channel, "chat").mockImplementation(async (id) => {
      // Its work goes on: stopping it takes a while, or failed.
      if (--asks === 0) await app.manager.registry.deleteThread(channelId, conversationId);
      return chat(id);
    });
    if (when === "as the call is prepared") {
      const sendingMachine = channel.sendingMachine.bind(channel);
      vi.spyOn(channel, "sendingMachine").mockImplementation((id) => {
        void app.manager.registry.deleteThread(channelId, conversationId);
        return sendingMachine(id);
      });
    }
    await (await channel.send("look it up", conversationId)).submission.wait(BACKGROUND_CONTEXT);
    expect(asks).toBeLessThanOrEqual(0);
    expect(server.calls("tools.call")).toHaveLength(1);
    const said: string[] = [];
    for await (const entry of channel.ownEntries(conversationId)) said.push(JSON.stringify(entry.model ?? ""));
    expect(said.join()).toContain("this thread was deleted");
  });

  it("names the machine the person sent from with each Woven tool call, and none for an agent's message", async () => {
    const channel = await start();
    const answers = () => library.items(channel.id).filter((item) => item.text === "Here it is.").length;
    await server.request("message.send", { channelId: channel.id, text: "look it up", fromMachine: "mac-a" });
    await server.until(() => answers() === 1);
    await server.request("message.send", { channelId: channel.id, text: "look it up", from: { name: "Build", sessionId: "s-1" } });
    await server.until(() => answers() === 2);
    expect(server.calls("tools.call").map((call) => [call.name, call.fromMachine])).toEqual([
      ["list_places", "mac-a"],
      ["list_places", undefined],
    ]);
  });

});

describe("library items", () => {
  const usage = { input: 10, output: 5, cacheRead: 2, cacheWrite: 1, totalTokens: 18, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0.25 } };
  const assistant = (content: unknown[], extra: Record<string, unknown> = {}) => ({
    role: "assistant",
    content,
    api: "faux",
    provider: "openai",
    model: "gpt-test",
    usage,
    stopReason: "toolUse",
    timestamp: 2000,
    ...extra,
  });
  const entry = (id: number, model: unknown[]): EntryRecord =>
    ({ id, conversationId: 1, kind: "pi.message", model }) as unknown as EntryRecord;

  it("marks only words in a real tool round, not the answer, a partial reply or the tool itself", () => {
    const text = { type: "text", text: "Checking." };
    const tool = { type: "toolCall", id: "c1", name: "read", arguments: { path: "private" } };
    const note = entry(2, [assistant([text, tool])]);
    expect(displayEntry(note)).toEqual({ id: 2, conversationId: 1, role: "assistant", text: "Checking.", createdAt: 2000, commentary: true });
    expect(displayEntry(entry(3, [assistant([tool])]))).toBeUndefined();
    expect(displayEntry(entry(4, [assistant([text])]))?.commentary).toBeUndefined();
    for (const stopReason of ["stop", "length", "aborted", "error"]) {
      expect(displayEntry(entry(5, [assistant([text, tool], { stopReason })]))?.commentary).toBeUndefined();
    }
    expect(displayEntry(entry(6, [assistant([], { stopReason: "aborted" })]))?.stopped).toBe(true);
    const empty = entry(6, [assistant([], { stopReason: "stop", durationMs: 500 })]);
    expect(displayEntry(empty)).toMatchObject({ role: "assistant", text: "", createdAt: 2500 });
    expect(mirrorItems([empty]).items[0]?.item).toMatchObject({ kind: "ended", createdAt: 2500 });
    const answer = entry(7, [assistant([text], { stopReason: "stop", durationMs: 1420 })]);
    expect(displayEntry(answer)?.createdAt).toBe(3420);
    expect(mirrorItems([answer]).items[0]?.item.createdAt).toBe(3420);
  });

  it("gives each tool call its result and holds a call until its result", () => {
    const user = entry(1, [{ role: "user", content: "list files", timestamp: 1000 }]);
    const call = entry(2, [
      assistant([
        { type: "text", text: "Looking." },
        { type: "toolCall", id: "c1", name: "bash", arguments: { command: "ls" } },
      ]),
    ]);
    const result = entry(3, [
      { role: "toolResult", toolCallId: "c1", toolName: "bash", content: [{ type: "text", text: "a.txt" }], isError: false, timestamp: 2500 },
    ]);
    const failed = entry(4, [assistant([], { stopReason: "error", errorMessage: "overloaded" })]);
    const stopped = entry(5, [assistant([{ type: "text", text: "Partial" }], { stopReason: "aborted", usage: { ...usage, input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } })]);

    expect(displayEntry(user)?.createdAt).toBe(1000);
    expect(displayEntry(call)?.createdAt).toBe(2000);
    expect(mirrorItems([user, call]).heldAt).toBe(2);
    expect(mirrorItems([user, call]).items.map((built) => built.item.key)).toEqual(["1"]);

    const { items, heldAt } = mirrorItems([user, call, result, failed, stopped]);
    expect(heldAt).toBeUndefined();
    expect(items.map((built) => built.item)).toEqual([
      { key: "1", conversationId: 1, createdAt: 1000, kind: "user", text: "list files" },
      {
        key: "2",
        conversationId: 1,
        createdAt: 2000,
        kind: "assistant",
        text: "Looking."
      },
      {
        key: "2.1",
        conversationId: 1,
        createdAt: 2000,
        kind: "tool",
        tool: { name: "bash", input: '{"command":"ls"}', output: "a.txt", failed: false },
      },
      {
        key: "4",
        conversationId: 1,
        createdAt: 2000,
        kind: "error",
        text: "overloaded"
      },
      { key: "5", conversationId: 1, createdAt: 2000, kind: "assistant", text: "Partial" },
      { key: "5.1", conversationId: 1, createdAt: 2000, kind: "stopped" },
    ]);

    // A call the conversation moved on from without a result is a failed call.
    const next = entry(6, [{ role: "user", content: "never mind", timestamp: 3000 }]);
    const orphan = mirrorItems([call, next]).items.find((built) => built.item.kind === "tool");
    expect(orphan?.item.tool).toEqual({ name: "bash", input: '{"command":"ls"}', failed: true });
  });

  it("shows a published visual reply in place of its render_html call, in the copy and in the chat", () => {
    const visualReply = { title: "Sales", height: 320, digest: "a".repeat(64), size: 1200 };
    const call = entry(2, [
      assistant([
        { type: "text", text: "Here it is." },
        { type: "toolCall", id: "p1", name: "woven_render_html", arguments: { html: "<h1>Sales</h1>", title: "Sales", height: 320 } },
      ]),
    ]);
    const result = entry(3, [
      { role: "toolResult", toolCallId: "p1", toolName: "woven_render_html", content: [{ type: "text", text: "Shown." }], details: { wovenVisualReply: visualReply }, isError: false, timestamp: 2500 },
    ]);
    expect(mirrorItems([call, result]).items.map((built) => built.item.kind)).toEqual(["assistant", "visualReply"]);
    expect(mirrorItems([call, result]).items[1]?.item.visualReply).toEqual(visualReply);
    expect(displayEntry(result)).toEqual({ id: 3, conversationId: 1, role: "assistant", text: "", createdAt: 2500, visualReplies: [visualReply] });
  });

  it("shows a session start_session started after the call, in the copy and in the chat, without the call in the chat", () => {
    const session = { kind: "subagentStarted", text: "Started “Tests”.", subagents: [{ sessionID: "s-1", started: { runtime: "codex" } }] };
    const call = entry(2, [
      assistant([
        { type: "text", text: "I'll have it tested." },
        { type: "toolCall", id: "s1", name: "woven_start_session", arguments: { runtime: "codex", title: "Tests", message: "Run them." } },
      ]),
    ]);
    const result = entry(3, [
      { role: "toolResult", toolCallId: "s1", toolName: "woven_start_session", content: [{ type: "text", text: "{}" }], details: { wovenSession: session }, isError: false, timestamp: 2500 },
    ]);
    const items = mirrorItems([call, result]).items.map((built) => built.item);
    expect(items.map((item) => [item.key, item.kind, item.session])).toEqual([
      ["2", "assistant", undefined], ["2.1", "tool", undefined], ["2.2", "session", session],
    ]);
    expect(displayEntry(result)).toEqual({ id: 3, conversationId: 1, role: "assistant", text: "", createdAt: 2500, sessions: [session] });
    // A call that started nothing shows nothing.
    const failed = entry(3, [{ ...(result.model?.[0] as object), isError: true }]);
    expect(mirrorItems([call, failed]).items.map((built) => built.item.kind)).toEqual(["assistant", "tool"]);
    expect(displayEntry(failed)).toBeUndefined();
  });

  it("saves a file send_file handed back as the channel's message with it, after the call, in the copy and in the chat", () => {
    const attachment = { name: "sales.pdf", mimeType: "application/pdf", digest: "c".repeat(64), size: 2048 };
    const call = entry(2, [
      assistant([{ type: "toolCall", id: "f1", name: "woven_send_file", arguments: { path: "/home/sam/files/sales.pdf" } }]),
    ]);
    const result = entry(3, [
      { role: "toolResult", toolCallId: "f1", toolName: "woven_send_file", content: [{ type: "text", text: "Sent." }], details: { wovenAttachment: attachment, wovenCaption: "Q3" }, isError: false, timestamp: 2500 },
    ]);
    const items = mirrorItems([call, result]).items.map((built) => built.item);
    expect(items.map((item) => [item.kind, item.text, item.attachments])).toEqual([
      ["tool", undefined, undefined],
      ["assistant", "Q3", [attachment]],
    ]);
    expect(displayEntry(result)).toEqual({ id: 3, conversationId: 1, role: "assistant", text: "Q3", createdAt: 2500, attachments: [attachment] });
    // A failed call hands nothing back.
    const failed = entry(3, [{ ...(result.model?.[0] as object), isError: true }]);
    expect(mirrorItems([call, failed]).items.map((built) => built.item.kind)).toEqual(["tool"]);
  });
});

describe("a channel's send_file", () => {
  it("reads only a file in the channel's files, of at most 25 MB, through its environment", async () => {
    const dir = await tempDir();
    try {
      const env = new NodeExecutionEnv({ cwd: dir.path });
      const path = join(dir.path, "out.csv");
      await writeFile(path, "a,b\n");
      expect(await channelFile(env, path, BACKGROUND_CONTEXT)).toEqual({ path, data: Buffer.from("a,b\n").toString("base64") });
      await expect(channelFile(env, dir.path, BACKGROUND_CONTEXT)).rejects.toThrow(/is a folder/);
      await expect(channelFile(env, join(dir.path, "gone"), BACKGROUND_CONTEXT)).rejects.toThrow(/no file/);
      await expect(channelFile(undefined, path, BACKGROUND_CONTEXT)).rejects.toThrow(/no files/);
      const large = join(dir.path, "large.bin");
      await writeFile(large, Buffer.alloc(25 * 1024 * 1024 + 1));
      await expect(channelFile(env, large, BACKGROUND_CONTEXT)).rejects.toThrow(/at most 25 MB/);
    } finally {
      await dir.cleanup();
    }
  });
});
