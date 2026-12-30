import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { BACKGROUND_CONTEXT, type Context, withAbortSignal } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  type FauxResponseStep,
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import type { EntryRecord } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { LocalChannelEnvironment } from "../src/env.ts";
import { HostLink } from "../src/host/link.ts";
import { mirrorItems } from "../src/mirror.ts";
import type {
  AccountsSummary,
  ChannelSummary,
  HostMethods,
  HostRequest,
  MirrorChannel,
  Replies,
} from "../src/protocol.ts";
import { type DisplayEntry, displayEntry } from "../src/transcript.ts";
import { wovenTools } from "../src/woven-tools.ts";
import { echoModels, tempDir } from "./helpers.ts";
import { startTestRuntime, type TestRuntime } from "./runtime.ts";
import { FakeServer, type HostHandlers } from "./ws-client.ts";

describe("the host interface", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: TestRuntime | undefined;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await app?.close();
    app = undefined;
    await dir.cleanup();
  });

  it("asks the server on the server's own connection and uses its answer", async () => {
    app = await startTestRuntime(dir.path, { models: echoModels().models });
    const server = await FakeServer.open(app.socket, {
      credentials: ({ provider }) => ({
        credential: provider === "openai" ? { type: "apiKey", key: "sk-test" } : null,
      }),
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { accounts } = await server.request<AccountsSummary>("settings.accounts");
      expect(accounts.find((account) => account.id === "openai")?.configured).toBe(true);
      expect(accounts.find((account) => account.id === "anthropic")?.configured).toBe(false);
      expect(server.calls("credentials")).toContainEqual({ provider: "openai" });
    } finally {
      await server.close();
    }
  });

  it("replies to the sending channel's thread by default and can explicitly choose its main chat", async () => {
    const { models, faux } = echoModels();
    app = await startTestRuntime(dir.path, { models });
    const ada = await app.manager.get((await app.manager.create("Ada")).id);
    const grace = await app.manager.get((await app.manager.create("Grace")).id);
    const ctx = BACKGROUND_CONTEXT;
    const fork = async (channel: typeof ada) => {
      const { conversation, submission } = await channel.send("Start here.");
      await submission.wait(ctx);
      const entry = (await conversation.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!entry) throw new Error("no message to fork from");
      return channel.fork({ entryId: entry.id });
    };
    const thread = await fork(ada);
    const graceThread = await fork(grace);
    await app.manager.registry.setThreadTitle(ada.id, thread.conversationId, "Build changes");

    faux.setResponses(Array.from({ length: 16 }, () => (context) => {
      const last = context.messages.at(-1);
      if (last?.role === "user") {
        const text = JSON.stringify(last.content);
        if (text.includes("Ask Grace.")) {
          return fauxAssistantMessage([fauxToolCall("message_channel", {
            channelID: grace.id, threadID: graceThread.conversationId, text: "Check the build.",
          })], { stopReason: "toolUse" });
        }
        if (text.includes("Check the build.")) {
          return fauxAssistantMessage([fauxToolCall("message_channel", {
            channelID: ada.id, text: "The build passed.",
          })], { stopReason: "toolUse" });
        }
        if (text.includes("Update Ada's main chat.")) {
          return fauxAssistantMessage([fauxToolCall("message_channel", {
            channelID: ada.id, mainChat: true, text: "Available for review.",
          })], { stopReason: "toolUse" });
        }
      }
      return fauxAssistantMessage([fauxText("OK")]);
    }));

    await (await ada.send("Ask Grace.", thread.conversationId)).submission.wait(ctx);
    await (await grace.conversation(graceThread.conversationId)).waitForIdle(ctx);
    await (await ada.conversation(thread.conversationId)).waitForIdle(ctx);
    const inputs = async (channel: typeof ada, id: number) => {
      const messages: string[] = [];
      for await (const entry of channel.ownEntries(id)) {
        const shown = displayEntry(entry);
        if (shown?.role === "user") messages.push(shown.text);
      }
      return messages;
    };
    expect((await inputs(grace, graceThread.conversationId)).at(-1)).toContain(
      `in its thread “Build changes” (conversation ${thread.conversationId})`,
    );
    expect((await inputs(ada, thread.conversationId)).at(-1)).toContain("The build passed.");
    // The chat and the library copy say which channel's chat it came from.
    const received: EntryRecord[] = [];
    for await (const entry of grace.ownEntries(graceThread.conversationId)) {
      if (entry.kind === "channel.input") received.push(entry);
    }
    const from = { name: "Ada", channelId: ada.id, conversationId: thread.conversationId };
    expect(received.map((entry) => displayEntry(entry)?.from)).toEqual([from]);
    expect(mirrorItems(received).items.map(({ item }) => item.from)).toEqual([from]);
    const adaMain = await ada.main();
    expect(await inputs(ada, adaMain.id)).toEqual(["Start here."]);

    await (await grace.send("Update Ada's main chat.", graceThread.conversationId)).submission.wait(ctx);
    await adaMain.waitForIdle(ctx);
    expect((await inputs(ada, adaMain.id)).at(-1)).toContain("Available for review.");
    expect((await inputs(ada, thread.conversationId)).at(-1)).toContain("The build passed.");

    // The Woven MCP's runtime request uses the same destination validation.
    const server = await FakeServer.open(app.socket);
    try {
      await server.request("thread.delete", { channelId: ada.id, conversationId: thread.conversationId });
      const request = { channelId: ada.id, conversationId: thread.conversationId, text: "Session report." };
      await expect(server.request("message.send", { ...request, routing: "thread" })).rejects.toThrow(/no thread/);
      await expect(server.request<Replies["message.send"]>("message.send", { ...request, routing: "reply" }))
        .resolves.toMatchObject({ conversationId: (await ada.main()).id });
    } finally {
      await server.close();
    }
  });

  it("shows a channel the images attached to a chat message, read from the server's content", async () => {
    // A 1×1 PNG, kept where the server would keep content.
    const png = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
      "base64",
    );
    const digest = createHash("sha256").update(png).digest("hex");
    const file = join(dir.path, digest);
    await writeFile(file, png);
    const attachment = { name: "Pasted Image.png", mimeType: "image/png", digest, size: png.length };
    const seen: { text: string; images: string[] }[] = [];
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 20 }, () => (context) => {
      const last = context.messages.at(-1);
      if (last?.role === "user" && Array.isArray(last.content)) {
        seen.push({
          text: last.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join(""),
          images: last.content.flatMap((block) => (block.type === "image" ? [block.data] : [])),
        });
      }
      return fauxAssistantMessage([fauxText("I see it.")]);
    }));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    const channels: MirrorChannel[] = [];
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "content.file": ({ digest: asked }) => {
        if (asked !== digest) throw new Error("That attachment is not on this machine.");
        return { path: file };
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": (push) => (channels.push(push), {}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      // An image alone is a message; the model gets the image itself.
      await server.request("message.send", { channelId: channel.id, text: "", attachments: [attachment] });
      await vi.waitFor(() => expect(seen).toHaveLength(1), { timeout: 5000 });
      expect(seen[0]?.images).toEqual([png.toString("base64")]);
      const ada = await app.manager.get(channel.id);
      const shown: DisplayEntry[] = [];
      for await (const entry of ada.ownEntries((await ada.main()).id)) {
        const display = displayEntry(entry);
        if (display?.role === "user") shown.push(display);
      }
      expect(shown.map((entry) => entry.attachments)).toEqual([[attachment]]);
      await vi.waitFor(() =>
        expect(channels.flatMap((push) => push.items).find((item) => item.kind === "user")?.attachments).toEqual([attachment]),
      { timeout: 5000 });

      await expect(server.request("message.send", { channelId: channel.id, text: " " })).rejects.toThrow(/text or an image/);
    } finally {
      await server.close();
    }
  });

  it("moves one channel to another machine's runtime and leaves the others", async () => {
    const handlers = {
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
      "mirror.purge": () => ({}),
    };
    const arrivals: MirrorChannel[] = [];
    const folders = { a: join(dir.path, "a-folders"), b: join(dir.path, "b-folders") };
    app = await startTestRuntime(join(dir.path, "a"), { models: echoModels().models, env: new LocalChannelEnvironment(folders.a) });
    const there = await startTestRuntime(join(dir.path, "b"), {
      models: echoModels().models,
      env: new LocalChannelEnvironment(folders.b),
    });
    const here = await FakeServer.open(app.socket, handlers);
    const away = await FakeServer.open(there.socket, {
      ...handlers,
      "mirror.channel": (push) => {
        arrivals.push(push);
        return {};
      },
    });
    type Channel = { channel: ChannelSummary };
    const names = async (server: FakeServer) =>
      (await server.request<{ channels: ChannelSummary[] }>("channels.list")).channels.map((channel) => channel.name);
    try {
      const ada = (await here.request<Channel>("channels.create", { name: "Ada" })).channel;
      await here.request<Channel>("channels.create", { name: "Bo" });
      // Each channel has a folder of its own, named after it.
      const folder = join(folders.a, "Ada");
      expect((await app.manager.record(ada.id)).folder).toBe(folder);
      await writeFile(join(folder, "notes.md"), "kept");
      const sent = await (await app.manager.get(ada.id)).send("remember me");
      await expect(sent.submission.wait(BACKGROUND_CONTEXT)).resolves.toMatchObject({ status: "done" });

      // Its newest entries are in a thread deleted before the move.
      const source = await app.manager.get(ada.id);
      const thread = await source.fork({ entryId: await source.latestEntryId() });
      await (await source.send("in the thread", thread.conversationId)).submission.wait(BACKGROUND_CONTEXT);
      const saved = await source.latestEntryId();
      await here.request("thread.delete", { channelId: ada.id, conversationId: thread.conversationId });

      // Stopped here while it moves: listed as moving, never opened.
      await here.request("channels.suspend", { channelId: ada.id });
      const moving = (await here.request<{ channels: ChannelSummary[] }>("channels.list")).channels.find((channel) => channel.id === ada.id);
      expect(moving?.moving).toBe(true);
      await expect(here.request("message.send", { channelId: ada.id, text: "hi" })).rejects.toThrow(/moving/);

      const out = join(dir.path, "move");
      await mkdir(out);
      await here.request("channels.export", { channelId: ada.id, dir: out });
      expect(await away.request("channels.import", { dir: out })).toEqual({ channelId: ada.id });
      await here.request("channels.remove", { channelId: ada.id });

      expect(await names(here)).toEqual(["Bo"]);
      expect(await names(away)).toEqual(["Ada"]);
      // The new machine's copy reaches as far as the old one's had, and names the deleted thread.
      await vi.waitFor(() => expect(arrivals.at(-1)?.upTo).toBeGreaterThanOrEqual(saved), { timeout: 5000 });
      expect(arrivals.flatMap((push) => push.deletedThreads ?? [])[0]?.conversationId).toBe(thread.conversationId);
      expect(arrivals.at(-1)?.conversations.map((chat) => chat.kind)).toEqual(["main"]);
      // Its folder went with it.
      expect(existsSync(folder)).toBe(false);
      const arrived = join(folders.b, "Ada");
      expect((await there.manager.record(ada.id)).folder).toBe(arrived);
      expect(await readFile(join(arrived, "notes.md"), "utf8")).toBe("kept");
      const moved = await there.manager.get(ada.id);
      const shown: string[] = [];
      for await (const entry of moved.ownEntries((await moved.main()).id)) {
        const display = displayEntry(entry);
        if (display?.role === "user") shown.push(display.text);
      }
      expect(shown).toEqual(["remember me"]);
      const again = await moved.send("still you?");
      await expect(again.submission.wait(BACKGROUND_CONTEXT)).resolves.toMatchObject({ status: "done" });
    } finally {
      await here.close();
      await away.close();
      await there.close();
    }
  });

  /** Two runtimes, and a channel that moves between them by `move`. */
  const twoRuntimes = async (tokensPerSecond?: number) => {
    const pushes: MirrorChannel[] = [];
    const handlers: HostHandlers = {
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": (push) => {
        pushes.push(push);
        return {};
      },
      "mirror.purge": () => ({}),
    };
    const here = (app = await startTestRuntime(join(dir.path, "a"), { models: echoModels(tokensPerSecond).models }));
    const other = await startTestRuntime(join(dir.path, "b"), { models: echoModels().models });
    const servers = [await FakeServer.open(here.socket, handlers), await FakeServer.open(other.socket, handlers)] as const;
    let moves = 0;
    const move = async (channelId: string, from: FakeServer, to: FakeServer) => {
      const out = join(dir.path, `move-${++moves}`);
      await mkdir(out);
      await from.request("channels.suspend", { channelId });
      await from.request("channels.export", { channelId, dir: out });
      await to.request("channels.import", { dir: out });
      await from.request("channels.remove", { channelId });
    };
    const close = async () => {
      for (const server of servers) await server.close();
      await other.close();
    };
    return { a: servers[0], b: servers[1], here, there: other, pushes, move, close };
  };

  it("deletes a thread at once while its work is slow or fails to stop, and stops it where the channel moves", async () => {
    const { a, b, here, there, pushes, move, close } = await twoRuntimes(2);
    try {
      const { channel } = await a.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const source = await here.manager.get(channel.id);
      await source.send("hello");
      await source.abort();
      const entryId = await source.latestEntryId();
      const threads = [await source.fork({ entryId }), await source.fork({ entryId })].map((thread) => thread.conversationId);
      for (const id of threads) await source.send("side note", id);
      // One never finishes stopping and one fails to.
      const find = source.harness.conversation.bind(source.harness);
      vi.spyOn(source.harness, "conversation").mockImplementation(async (id, context) => {
        const found = await find(id, context);
        const at = threads.indexOf(Number(id));
        if (found && at === 0) vi.spyOn(found, "abort").mockImplementation(() => new Promise(() => {}));
        if (found && at === 1) vi.spyOn(found, "abort").mockRejectedValue(new Error("not now"));
        return found;
      });
      for (const conversationId of threads) {
        expect(await a.request("thread.delete", { channelId: channel.id, conversationId })).toEqual({ deleted: true });
      }
      await a.until(() => pushes.some((push) => push.deletedThreads?.length === 2));
      await expect(a.request("message.send", { channelId: channel.id, conversationId: threads[0], text: "hi" })).rejects.toThrow(/no thread/);

      await move(channel.id, a, b);
      const moved = await there.manager.get(channel.id);
      await vi.waitFor(async () => {
        const live = await moved.harness.inspect(BACKGROUND_CONTEXT);
        expect([...live.tasks, ...live.submissions]).toEqual([]);
      }, { timeout: 5000 });
      expect(await moved.threads()).toEqual([]);
      for (const id of threads) {
        for await (const entry of moved.ownEntries(id)) expect(displayEntry(entry)?.text ?? "").not.toContain("echo: side note");
      }
    } finally {
      await close();
    }
  });

  it("never loses a deletion asked for as the channel moves", async () => {
    const { a, here, close } = await twoRuntimes();
    try {
      const { channel } = await a.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const source = await here.manager.get(channel.id);
      await (await source.send("hello")).submission.wait(BACKGROUND_CONTEXT);
      const entryId = await source.latestEntryId();
      const [first, second] = [await source.fork({ entryId }), await source.fork({ entryId })];
      // Either recorded before the channel is copied, however slowly, or refused.
      const steps: string[] = [];
      const record = here.manager.registry.deleteThread.bind(here.manager.registry);
      vi.spyOn(here.manager.registry, "deleteThread").mockImplementationOnce(async (...thread) => {
        await new Promise((resolve) => setTimeout(resolve, 100));
        const recorded = await record(...thread);
        steps.push("recorded");
        return recorded;
      });
      const before = source.deleteThread(first.conversationId).then(({ stopped }) => stopped.catch(() => {}));
      await here.manager.suspend(channel.id);
      steps.push("suspended");
      expect(steps).toEqual(["recorded", "suspended"]);
      const after = source.deleteThread(second.conversationId);
      await before;
      await expect(after).rejects.toThrow();
      expect([...(await here.manager.registry.deletedThreads(channel.id)).keys()]).toEqual([first.conversationId]);
    } finally {
      await close();
    }
  });

  it("carries deletions, their times and the reports it has had through two moves, and nothing else goes", async () => {
    const { a, b, here, pushes, move, close } = await twoRuntimes();
    try {
      const { channel } = await a.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const source = await here.manager.get(channel.id);
      await (await source.send("hello")).submission.wait(BACKGROUND_CONTEXT);
      const entryId = await source.latestEntryId();
      const [gone, kept] = [await source.fork({ entryId }), await source.fork({ entryId })];
      const report = { channelId: channel.id, text: "Done.", deliveryId: "report:1", conversationId: gone.conversationId, routing: "reply" };
      await a.request("message.send", report);
      await a.request("thread.delete", { channelId: channel.id, conversationId: gone.conversationId });
      const deleted = await here.manager.registry.deletedThreads(channel.id);

      await move(channel.id, a, b);
      expect(await b.request("message.send", report)).toEqual({ duplicate: true });
      await move(channel.id, b, a);
      expect(await a.request("message.send", report)).toEqual({ duplicate: true });
      const back = await here.manager.get(channel.id);
      expect((await back.threads()).map((thread) => thread.conversationId)).toEqual([kept.conversationId]);
      expect(await here.manager.registry.deletedThreads(channel.id)).toEqual(deleted);
      const begun = await back.fork({ entryId });
      expect(deleted.has(begun.conversationId)).toBe(false);
      await a.until(() => pushes.at(-1)?.conversations.length === 3);
      const told = new Set(pushes.flatMap((push) => push.deletedThreads ?? []).map((thread) => JSON.stringify(thread)));
      expect([...told]).toEqual([JSON.stringify({ conversationId: gone.conversationId, deletedAt: deleted.get(gone.conversationId) })]);
    } finally {
      await close();
    }
  });

  type Listing = HostMethods["tools.list"]["data"];
  const tool = (name: string) => ({ name, description: name, inputSchema: { type: "object", properties: {} } });

  /**
   * A runtime whose server lists Woven tools with `list`, and one channel, Ada: how often the channel has
   * asked, and a check that its next turn offers the Woven tools expected.
   */
  const withWovenTools = async (list: () => Listing, extra: HostHandlers = {}) => {
    // The tools each model request offered: its system messages, replayed.
    const offered: string[][] = [];
    const faux = fauxProvider({ tokensPerSecond: 5000 });
    type System = { role: string; toolsAdded?: { name: string }[]; toolsRemoved?: { name: string }[] };
    const step = (context: unknown) => {
      const tools = new Set<string>();
      for (const message of (context as { messages: System[] }).messages) {
        if (message.role !== "system") continue;
        for (const tool of message.toolsRemoved ?? []) tools.delete(tool.name);
        for (const tool of message.toolsAdded ?? []) tools.add(tool.name);
      }
      offered.push([...tools]);
      return fauxAssistantMessage([fauxText("ok")]);
    };
    faux.setResponses(Array.from({ length: 40 }, () => step));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
      "mirror.purge": () => ({}),
      "tools.list": () => list(),
      ...extra,
    });
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const asked = () => server.calls("tools.list").filter((call) => call.channelId === channel.id).length;
    const turn = async () => {
      const before = offered.length;
      await server.request("message.send", { channelId: channel.id, text: "again" });
      await vi.waitFor(() => expect(offered.length).toBeGreaterThan(before), { timeout: 5000 });
      // The Woven tools, and the gateway's (`<server>__<tool>`).
      return (offered.at(-1) ?? []).filter((name) => name.startsWith("woven_") || name.includes("__"));
    };
    // The list is installed once its reply arrives, so a turn may start just before.
    const offers = (expected: string[]) =>
      vi.waitFor(async () => expect(await turn()).toEqual(expected), { timeout: 5000, interval: 50 });
    return { server, channel, asked, offers };
  };

  it("offers a channel the Woven tools the server lists, again when the server says they changed", async () => {
    let listing: Listing = { allowed: true, instructions: "", tools: [tool("list_places")] };
    const { server, asked, offers } = await withWovenTools(() => listing);
    try {
      await vi.waitFor(() => expect(asked()).toBe(1), { timeout: 5000 });
      await offers(["woven_list_places"]);

      listing = { allowed: true, instructions: "", tools: [tool("list_places"), tool("computer")] };
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(2), { timeout: 5000 });
      await offers(["woven_list_places", "woven_computer"]);

      listing = { allowed: false };
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(3), { timeout: 5000 });
      await offers([]);
    } finally {
      await server.close();
    }
  });

  it("offers every channel the MCP gateway's tools, again when the server says they changed", async () => {
    let servers = [{ server: "lookup", tools: [tool("find")] }];
    const { server, offers } = await withWovenTools(() => ({ allowed: false }), {
      "gateway.list": () => ({ servers }),
    });
    try {
      await offers(["lookup__find"]);
      servers = [];
      await server.request("tools.refresh");
      await offers([]);
    } finally {
      await server.close();
    }
  });

  it("asks again after a failed list, and a closed harness asks for nothing more", async () => {
    let failing = true;
    const { server, channel, asked, offers } = await withWovenTools(() => {
      if (failing) throw new Error("library busy");
      return { allowed: true, instructions: "", tools: [tool("list_places")] };
    });
    try {
      await vi.waitFor(() => expect(asked()).toBe(1), { timeout: 5000 });
      failing = false;
      await vi.waitFor(() => expect(asked()).toBe(2), { timeout: 5000 });
      await offers(["woven_list_places"]);

      // A list that fails after one was installed leaves nothing offered until one succeeds.
      failing = true;
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(3), { timeout: 5000 });
      await offers([]);
      failing = false;
      await offers(["woven_list_places"]);

      // Deleting the channel closes its harness; restoring and using it opens a new one.
      await server.request("channels.delete", { channelId: channel.id });
      await server.request("channels.restore", { channelId: channel.id });
      await offers(["woven_list_places"]);
      const before = asked();
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(before + 1), { timeout: 5000 });
      await new Promise((resolve) => setTimeout(resolve, 200));
      expect(asked()).toBe(before + 1);
    } finally {
      await server.close();
    }
  });

  it("sends the server no Woven call of a turn stopped meanwhile", async () => {
    const link = new HostLink();
    const sent: HostRequest[] = [];
    const extensions: Parameters<Parameters<typeof wovenTools>[2]>[0][] = [];
    link.attach((request) => {
      sent.push(request);
      const data =
        request.method === "tools.list"
          ? { allowed: true, instructions: "", tools: [tool("request_secret")] }
          : { content: [{ type: "text", text: "asked" }], isError: false };
      queueMicrotask(() => link.deliver({ type: "host.result", id: request.id, data }));
    });
    const stopped = new AbortController();
    let stops = false;
    const close = wovenTools("ada", link, (extension) => void extensions.push(extension), {
      chat: async (id) => ({ id }),
      sendingMachine: async () => {
        if (stops) stopped.abort();
        return undefined;
      },
    });
    try {
      await vi.waitFor(() => expect(extensions.at(-1)?.tools?.length).toBe(1));
      const registration = extensions.at(-1)!.tools![0] as unknown as {
        execute(args: object, api: object, ctx: Context): Promise<{ isError?: boolean }>;
      };
      const api = { conversationId: 1, snapshot: async () => ({ run: { first: 4 } }) };
      const run = () => registration.execute({}, api, withAbortSignal(stopped.signal, BACKGROUND_CONTEXT));
      const calls = () => sent.filter((request) => request.method === "tools.call").length;
      expect((await run()).isError).toBe(false);
      expect(calls()).toBe(1);
      stops = true;
      expect((await run()).isError).toBe(true);
      expect(calls()).toBe(1);
    } finally {
      close();
    }
  });

  it("names the turn on each Woven call and says each turn's end, also of turns that run together", async () => {
    // Each turn calls the tool twice, then answers once it is let go.
    let held: Promise<void> = Promise.resolve();
    let letGo = () => {};
    const hold = () => {
      held = new Promise((resolve) => (letGo = resolve));
    };
    const call = async () =>
      fauxAssistantMessage([fauxToolCall("woven_request_secret", {})], { stopReason: "toolUse" });
    let answering = 0;
    const answer: FauxResponseStep = async (_context, options) => {
      answering += 1;
      await Promise.race([held, new Promise<void>((stop) => options?.signal?.addEventListener("abort", () => stop()))]);
      return fauxAssistantMessage([fauxText("ok")]);
    };
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 5 }, () => [call, call, answer]).flat());
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "tools.list": () => ({ allowed: true, instructions: "", tools: [tool("request_secret")] }),
      "tools.call": () => ({ content: [{ type: "text", text: "pending" }], isError: false }),
      "turn.ended": () => ({}),
    });
    // What the server hears of the main chat's turns, in order.
    const heard = () =>
      server.hostCalls.flatMap((request) =>
        request.method === "tools.call"
          ? [`call ${request.params.turn}`]
          : request.method === "turn.ended"
            ? [`end ${request.params.turn?.id ?? "all"}`]
            : [],
      );
    const ends = () => heard().filter((entry) => entry.startsWith("end")).length;
    let release = () => {};
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const send = (text: string) => server.request("message.send", { channelId: channel.id, text });
      await server.until(() => server.calls("tools.list").length > 0);
      const live = await app.manager.get(channel.id);
      // From here every look at the channel's chats waits, so the running chats merge into one.
      const slow = new Promise<void>((resolve) => (release = resolve));
      const conversations = live.conversations.bind(live);
      vi.spyOn(live, "conversations").mockImplementation(async () => {
        await slow;
        return conversations();
      });

      hold();
      await send("one");
      await vi.waitFor(() => expect(answering).toBe(1));
      // Sent as the first turn answers: the second starts as the first ends, in one step.
      await send("two");
      letGo();
      await server.until(() => ends() === 2);
      // The third comes a moment after.
      await send("three");
      await server.until(() => ends() === 3);
      expect(server.messages.filter((message) => message.type === "runs.changed")).toEqual([]);

      // Stopped before it answers, and closed with the channel.
      hold();
      await send("four");
      await vi.waitFor(() => expect(answering).toBe(4));
      await server.request("conversation.abort", { channelId: channel.id });
      await server.until(() => ends() === 4);
      await send("five");
      await vi.waitFor(() => expect(answering).toBe(5));
      await live.harness.close(BACKGROUND_CONTEXT);
      await server.until(() => ends() === 5);

      const turns = [...new Set(heard().flatMap((entry) => /^call (\d+)$/.exec(entry)?.[1] ?? []))];
      expect(turns.length).toBe(5);
      expect(heard()).toEqual(
        turns.flatMap((turn, n) => [`call ${turn}`, `call ${turn}`, `end ${n === 4 ? "all" : turn}`]),
      );
    } finally {
      release();
      letGo();
      await server.close();
    }
  });

  it("fails a request the server refuses, with the server's message", async () => {
    const link = new HostLink();
    link.attach((request) =>
      queueMicrotask(() => link.deliver({ type: "host.error", id: request.id, message: "No such channel." })),
    );
    await expect(link.call("mirror.purge", { channelId: "x" })).rejects.toThrow("No such channel.");
  });

  it("fails plainly with no server, without an answer in time, and when the server goes away", async () => {
    const link = new HostLink({ timeoutMs: 50 });
    await expect(link.call("mirror.purge", { channelId: "x" })).rejects.toThrow(
      "The Woven server is not connected.",
    );
    const sent: HostRequest[] = [];
    const detach = link.attach((request) => sent.push(request));
    await expect(link.call("mirror.purge", { channelId: "x" })).rejects.toThrow(/did not answer mirror.purge in time/);
    const waiting = link.call("mirror.purge", { channelId: "y" });
    detach();
    await expect(waiting).rejects.toThrow("The Woven server disconnected.");
    expect(sent.map((request) => request.method)).toEqual(["mirror.purge", "mirror.purge"]);
  });
});
