import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText } from "@earendil-works/pi-ai/providers/faux";
import type { EntryRecord } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { mirrorItems } from "../src/mirror.ts";
import type {
  ChannelRun,
  ChannelSummary,
  ConversationSnapshot,
  ServerMessage,
  ThreadSummary,
} from "../src/protocol.ts";
import { tempDir } from "./helpers.ts";
import { startTestRuntime, type TestRuntime } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

describe("running chats", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: TestRuntime;
  let server: FakeServer;
  // Every model answer waits for the held turn to be let go.
  let held: Promise<void> = Promise.resolve();
  let letGo = () => {};
  const hold = () => {
    held = new Promise((resolve) => (letGo = resolve));
  };
  const modelsOf = () => {
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(
      Array.from({ length: 20 }, () => async () => {
        await held;
        return fauxAssistantMessage([fauxText("done")]);
      }),
    );
    const models = createModels();
    models.setProvider(faux.provider);
    return models;
  };
  beforeEach(async () => {
    dir = await tempDir();
    app = await startTestRuntime(dir.path, { models: modelsOf() });
    server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
    });
  });
  afterEach(async () => {
    letGo();
    await server.close();
    await app.close();
    await dir.cleanup();
  });

  const pushed = (channelId: string) =>
    server.messages.flatMap((message: ServerMessage) =>
      message.type === "runs.changed" && message.channelId === channelId
        ? [{ channelId, main: message.main, threads: message.threads }]
        : [],
    );
  const listed = async () => (await server.request<{ runs: ChannelRun[] }>("runs.list")).runs;

  it("says when a channel's main chat or one of its threads has a turn running, and when it ends", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const idle = { channelId: channel.id, main: false, threads: [] };

    hold();
    await server.request("message.send", { channelId: channel.id, text: "hello" });
    await server.until(() => pushed(channel.id).length === 1);
    expect(await app.idleForUpdate()).toBe(false);
    expect(pushed(channel.id)).toEqual([{ channelId: channel.id, main: true, threads: [] }]);
    expect(await listed()).toEqual([{ channelId: channel.id, main: true, threads: [] }]);
    letGo();
    await server.until(() => pushed(channel.id).length === 2);
    expect(pushed(channel.id)[1]).toEqual(idle);
    expect(await listed()).toEqual([]);

    const main = await server.request<ConversationSnapshot>("conversation.open", { channelId: channel.id });
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", {
      channelId: channel.id,
      entryId: main.entries.at(-1)?.id ?? 0,
    });
    hold();
    await server.request("message.send", { channelId: channel.id, conversationId: thread.conversationId, text: "aside" });
    await server.until(() => pushed(channel.id).length === 3);
    expect(pushed(channel.id)[2]).toEqual({ channelId: channel.id, main: false, threads: [thread.conversationId] });
    letGo();
    await server.until(() => pushed(channel.id).length === 4);
    expect(pushed(channel.id)[3]).toEqual(idle);
    await expect.poll(() => app.idleForUpdate()).toBe(true);
  });

  it("takes a timer's message once, when the running turn has ended, as from the timer", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const ada = await app.manager.get(channel.id);
    const main = await ada.main();
    const timer = {
      channelId: channel.id, conversationId: main.id, text: "Check the build.", context: "A timer you set has fired.",
      from: { name: "Build check", source: "timer" }, whenBusy: "reject", deliveryId: "timer:t-1@1",
      expiresAt: Date.now() + 60_000,
    };
    hold();
    await server.request("message.send", { channelId: channel.id, text: "hello", fromMachine: "studio" });
    expect(await server.request("message.send", timer)).toEqual({ busy: true });
    // The running turn still answers the person's message, from the machine they sent it on.
    expect(ada.sendingMachine(main.id)).toBe("studio");
    letGo();
    await expect.poll(async () => (await listed()).length).toBe(0);

    // Refused while busy, the same delivery goes through now, and only once.
    // Every reading of the clock differs, so only the time saved with the message can be said twice.
    let time = Date.now();
    vi.spyOn(Date, "now").mockImplementation(() => (time += 5));
    const first = await server.request<{ acceptedAt: number }>("message.send", timer);
    expect(first).toMatchObject({ conversationId: main.id, acceptedAt: expect.any(Number) });
    await expect.poll(async () => (await listed()).length).toBe(0);
    // Sent again, however late, it says when it was accepted, and changes nothing: not where the person's newer
    // message came from either.
    hold();
    await server.request("message.send", { channelId: channel.id, text: "and this?", fromMachine: "laptop" });
    const again = await server.request<{ acceptedAt: number }>("message.send", { ...timer, expiresAt: Date.now() - 1 });
    vi.restoreAllMocks();
    expect(again).toEqual({ duplicate: true, acceptedAt: first.acceptedAt });
    expect(ada.sendingMachine(main.id)).toBe("laptop");
    letGo();
    await expect.poll(async () => (await listed()).length).toBe(0);
    const entries: EntryRecord[] = [];
    for await (const entry of ada.ownEntries(main.id)) entries.push(entry);
    const sent = mirrorItems(entries).items.map(({ item }) => item).filter((item) => item.kind === "user");
    // The chat shows the instruction alone; that a timer sent it is told to the model beside it.
    expect(sent.map((item) => [item.text, item.from])).toEqual([
      ["hello", undefined],
      ["Check the build.", { name: "Build check", source: "timer" }],
      ["and this?", undefined],
    ]);
    expect(JSON.stringify(entries)).toContain("A timer you set has fired.");
  });

  it("never sends a deleted thread's timer to another chat, and stops one it took before", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    await server.request("message.send", { channelId: channel.id, text: "hello" });
    await expect.poll(async () => (await listed()).length).toBe(0);
    const ada = await app.manager.get(channel.id);
    const main = await server.request<ConversationSnapshot>("conversation.open", { channelId: channel.id });
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", {
      channelId: channel.id,
      entryId: main.entries.at(-1)?.id ?? 0,
    });
    const { conversationId } = thread;
    const timer = (time: number) => ({
      channelId: channel.id, conversationId, text: "Check the build.", from: { name: "Build check", source: "timer" },
      whenBusy: "reject", deliveryId: `timer:t-1@${time}`, expiresAt: Date.now() + 60_000,
    });
    hold();
    expect(await server.request("message.send", timer(1))).toMatchObject({ conversationId });
    await server.request("thread.delete", { channelId: channel.id, conversationId });
    await expect.poll(async () => (await listed()).length).toBe(0);
    letGo();
    await expect(server.request("message.send", timer(2))).rejects.toThrow("no thread");
    // It is still known to have come, so its occurrence is done.
    expect(await server.request("message.send", timer(1))).toMatchObject({ duplicate: true });
    const said: string[] = [];
    for await (const entry of ada.ownEntries((await ada.main()).id)) said.push(JSON.stringify(entry));
    expect(said.join()).not.toContain("Check the build.");
  });

  it("refuses a timer's message that waited past its time, and a report's repeat after its record is lost", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const main = await (await app.manager.get(channel.id)).main();
    const timer = {
      channelId: channel.id, conversationId: main.id, text: "Check the build.", from: { name: "Build check", source: "timer" },
      whenBusy: "reject", deliveryId: "timer:t-1@1",
    };
    // The channel's store is held up when it comes, and until after its time.
    const stuck = main.commit(() => new Promise<void>((resolve) => setTimeout(resolve, 1500)), BACKGROUND_CONTEXT);
    const waiting = server.request("message.send", { ...timer, expiresAt: Date.now() + 1000 });
    // Sent again meanwhile, it does not wait as well.
    for (let i = 0; i < 12; i++) {
      expect(await server.request("message.send", { ...timer, expiresAt: Date.now() + 60_000 })).toEqual({ pending: true });
    }
    expect(await waiting).toEqual({ expired: true });
    await stuck;
    const report = { channelId: channel.id, conversationId: main.id, text: "Done.", deliveryId: "report:1" };
    expect(await server.request("message.send", report)).toMatchObject({ conversationId: main.id });
    expect(await server.request("message.send", report)).toEqual({ duplicate: true });
    await app.manager.registry.releaseDelivery(report.deliveryId);
    expect(await server.request("message.send", report)).toMatchObject({ duplicate: true });
    await expect.poll(async () => (await listed()).length).toBe(0);
    const entries: EntryRecord[] = [];
    for await (const entry of (await app.manager.get(channel.id)).ownEntries(main.id)) entries.push(entry);
    expect(mirrorItems(entries).items.map(({ item }) => item).filter((item) => item.kind === "user").map((item) => item.text)).toEqual(["Done."]);
  });

  it("refuses a timer's message with the reason while the channel does not run here, in one step with what stopped it", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const ada = await app.manager.get(channel.id);
    const { harness } = ada;
    const main = await ada.main();
    const timer = (time: number, channelId = channel.id) => ({
      channelId, conversationId: main.id, text: "Check the build.", from: { name: "Build check", source: "timer" },
      whenBusy: "reject", deliveryId: `timer:t-1@${time}`, expiresAt: Date.now() + 60_000,
    });
    expect(await server.request("message.send", timer(1, crypto.randomUUID()))).toEqual({ notRunning: "unknown" });

    // It comes first, and waits; the channel goes to the Trash before it is sent, and is slow to close.
    let goOn = () => {}, closeNow = () => {};
    const closing = new Promise<void>((resolve) => (closeNow = resolve));
    const close = harness.close.bind(harness);
    vi.spyOn(harness, "close").mockImplementation(async (context) => {
      await closing;
      return close(context);
    });
    const stuck = main.commit(() => new Promise<void>((resolve) => (goOn = resolve)), BACKGROUND_CONTEXT);
    const waiting = server.request("message.send", timer(1));
    await new Promise((resolve) => setTimeout(resolve, 100));
    const deleted = server.request("channels.delete", { channelId: channel.id });
    await expect.poll(async () => (await app.manager.list()).length).toBe(0);
    goOn();
    expect(await waiting).toEqual({ notRunning: "deleted" });
    closeNow();
    await stuck.catch(() => {});
    expect(await deleted).toEqual({ deleted: true });
    expect(await server.request("message.send", timer(1))).toEqual({ notRunning: "deleted" });

    await server.request("channels.restore", { channelId: channel.id });
    await server.request("channels.suspend", { channelId: channel.id });
    expect(await server.request("message.send", timer(1))).toEqual({ notRunning: "moving" });
    await server.request("channels.resume", { channelId: channel.id });
    expect(await server.request("message.send", timer(1))).toMatchObject({ conversationId: main.id });
    expect(await server.request("message.send", timer(1))).toMatchObject({ duplicate: true });
    await expect.poll(async () => (await listed()).length).toBe(0);
  });

  it("says a timer's message was accepted when what stops the channel comes just after it", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const main = await (await app.manager.get(channel.id)).main();
    const timer = (time: number, expiresAt = Date.now() + 60_000) => ({
      channelId: channel.id, conversationId: main.id, text: "Check the build.", from: { name: "Build check", source: "timer" },
      whenBusy: "reject", deliveryId: `timer:t-1@${time}`, expiresAt,
    });
    const notRunning = app.manager.notRunning.bind(app.manager);
    /** Runs `then` once the commit that sends the next message has read that the channel runs, and before it adds it. */
    const afterCheck = (then: () => Promise<unknown>) => {
      let reads = 0;
      vi.spyOn(app.manager, "notRunning").mockImplementation(async (id) => {
        const answer = await notRunning(id);
        if (++reads === 2) await then();
        return answer;
      });
    };

    // Its time ends during that.
    const expiresAt = Date.now() + 500;
    afterCheck(() => new Promise((resolve) => setTimeout(resolve, 700)));
    expect(await server.request("message.send", timer(1, expiresAt))).toEqual({ expired: true });

    // The channel goes to the Trash during that.
    let deleted: Promise<unknown> = Promise.resolve();
    afterCheck(async () => {
      deleted = server.request("channels.delete", { channelId: channel.id });
      await expect.poll(async () => (await app.manager.list()).length).toBe(0);
    });
    hold();
    expect(await server.request("message.send", timer(2))).toMatchObject({ duplicate: true });
    vi.restoreAllMocks();
    expect(await deleted).toEqual({ deleted: true });
    // Also when its answer was lost and it is sent again; another is still refused.
    expect(await server.request("message.send", timer(2))).toMatchObject({ duplicate: true });
    expect(await server.request("message.send", timer(3))).toEqual({ notRunning: "deleted" });
    letGo();

    await server.request("channels.restore", { channelId: channel.id });
    await expect.poll(async () => (await listed()).length).toBe(0);
    const again = await server.request<{ acceptedAt: number }>("message.send", timer(2));
    expect(again).toEqual({ duplicate: true, acceptedAt: expect.any(Number) });
    // Stopped between the runtime's first look and opening the channel, it is not an error either.
    for (const [time, answer] of [[2, again], [3, { notRunning: "moving" }]] as const) {
      vi.spyOn(app.manager, "notRunning").mockImplementationOnce(async () => {
        await server.request("channels.suspend", { channelId: channel.id });
        return undefined;
      });
      expect(await server.request("message.send", timer(time))).toEqual(answer);
      await server.request("channels.resume", { channelId: channel.id });
    }
    await server.request("channels.suspend", { channelId: channel.id });
    expect(await server.request("message.send", timer(2))).toEqual(again);
    expect(await server.request("message.send", timer(3))).toEqual({ notRunning: "moving" });
    await server.request("channels.resume", { channelId: channel.id });
    const entries: EntryRecord[] = [];
    for await (const entry of (await app.manager.get(channel.id)).ownEntries(main.id)) entries.push(entry);
    expect(mirrorItems(entries).items.filter(({ item }) => item.kind === "user")).toHaveLength(1);

    // Once it has moved away nothing of it is read, or made again.
    await server.request("channels.remove", { channelId: channel.id });
    expect(await server.request("message.send", timer(2))).toEqual({ notRunning: "unknown" });
    // Nor of one deleted for good while it looks.
    for (let steps = 0; steps < 16; steps++) {
      const { channel: gone } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Bo" });
      await server.request("channels.delete", { channelId: gone.id });
      const { registry } = app.manager, told = await registry.deletions(gone.id);
      const looking = app.manager.accepted(gone.id, main.id, "timer:t-1@1");
      for (let step = 0; step < steps; step++) await Promise.resolve();
      await Promise.all([looking, registry.purge(gone.id, told)]);
    }
    // The server can hold one stopped that is not here.
    vi.spyOn(app.manager, "notRunning").mockResolvedValue("moving");
    expect(await server.request("message.send", timer(2))).toEqual({ notRunning: "moving" });
    vi.restoreAllMocks();
    const db = new DatabaseSync(join(dir.path, "channels", "channels.sqlite"), { readOnly: true });
    const tables = db.prepare("SELECT name FROM sqlite_master WHERE name LIKE 'channel\\_%\\_submissions' ESCAPE '\\'").all();
    db.close();
    expect(tables).toEqual([]);
  });

  it("takes a timer's message once when the runtime is closed while it waits or after it is saved", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const main = await (await app.manager.get(channel.id)).main();
    const timer = (time: number) => ({
      channelId: channel.id, conversationId: main.id, text: "Check the build.", from: { name: "Build check", source: "timer" },
      whenBusy: "reject", deliveryId: `timer:t-1@${time}`, expiresAt: Date.now() + 60_000,
    });
    const restart = async () => {
      await server.close();
      await app.close();
      app = await startTestRuntime(dir.path, { models: modelsOf() });
      server = await FakeServer.open(app.socket, { credentials: () => ({ credential: null }) });
    };
    const saved = await server.request<{ acceptedAt: number }>("message.send", timer(1));
    await expect.poll(async () => (await listed()).length).toBe(0);
    await restart();
    expect(await server.request("message.send", timer(1))).toEqual({ duplicate: true, acceptedAt: saved.acceptedAt });

    // The next waits behind another write as the runtime is closed, in order, so it may still be saved or not.
    const held = await (await app.manager.get(channel.id)).main();
    const stuck = held.commit(() => new Promise<void>((resolve) => setTimeout(resolve, 500)), BACKGROUND_CONTEXT);
    void server.request("message.send", timer(2)).catch(() => {});
    await new Promise((resolve) => setTimeout(resolve, 100));
    await Promise.all([restart(), stuck.catch(() => {})]);
    await server.request("message.send", timer(2));
    expect(await server.request("message.send", timer(2))).toMatchObject({ duplicate: true });
    await expect.poll(async () => (await listed()).length).toBe(0);
    const entries: EntryRecord[] = [];
    for await (const entry of (await app.manager.get(channel.id)).ownEntries(main.id)) entries.push(entry);
    expect(mirrorItems(entries).items.filter(({ item }) => item.kind === "user")).toHaveLength(2);
  });

  it("takes a timer's message again once the time of one that hangs is over, and still only once", async () => {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const ada = await app.manager.get(channel.id);
    const main = await ada.main();
    const timer = {
      channelId: channel.id, conversationId: main.id, text: "Check the build.", from: { name: "Build check", source: "timer" },
      whenBusy: "reject",
    };
    let goOn = () => {};
    const hung = new Promise<typeof ada>((resolve) => (goOn = () => resolve(ada)));
    const get = vi.spyOn(app.manager, "get").mockReturnValue(hung);
    const expiresAt = Date.now() + 1000;
    const first = server.request("message.send", { ...timer, deliveryId: "timer:t-1@1", expiresAt });
    expect(await server.request("message.send", { ...timer, deliveryId: "timer:t-1@1", expiresAt })).toEqual({ pending: true });
    await expect.poll(() => Date.now() > expiresAt, { timeout: 3000 }).toBe(true);

    // Only so many of one timer may hang, of all its times together.
    const late = Array.from({ length: 10 }, (_, time) =>
      server.request("message.send", { ...timer, deliveryId: `timer:t-2@${time}`, expiresAt }));
    expect(await server.request("message.send", { ...timer, deliveryId: "timer:t-2@99", expiresAt })).toEqual({ pending: true });

    get.mockRestore();
    const again = { ...timer, deliveryId: "timer:t-1@1", expiresAt: Date.now() + 60_000 };
    expect(await server.request("message.send", again)).toMatchObject({ conversationId: main.id });
    goOn();
    expect(await first).toMatchObject({ duplicate: true });
    expect(await Promise.all(late)).toEqual(Array.from({ length: 10 }, () => ({ expired: true })));
    await expect.poll(async () => (await listed()).length).toBe(0);
    const entries: EntryRecord[] = [];
    for await (const entry of ada.ownEntries(main.id)) entries.push(entry);
    expect(mirrorItems(entries).items.filter(({ item }) => item.kind === "user")).toHaveLength(1);
  });
});
