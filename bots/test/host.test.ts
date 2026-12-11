import { createHash } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HostChannel } from "../src/host/channel.ts";
import type {
  AccountsSummary,
  BotSummary,
  HostMethods,
  HostRequest,
  MirrorBot,
  MirrorForum,
  Replies,
} from "../src/protocol.ts";
import { type DisplayEntry, displayEntry } from "../src/transcript.ts";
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
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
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

  it("titles a thread with the server's title, and leaves it untitled when the server has none", async () => {
    app = await startTestRuntime(dir.path, { models: echoModels().models });
    // A bot's thread started before the server connects is titled once it does.
    const bot = await app.manager.get((await app.manager.create("Ada")).id);
    const { submission } = await bot.send("Start here.");
    await submission.wait(BACKGROUND_CONTEXT);
    const { items } = await (await bot.conversation()).entries({ order: "descending" }, 1, undefined, BACKGROUND_CONTEXT);
    const early = await bot.fork({ entryId: items[0]?.id ?? 0 });
    await (await bot.send("Book the train", early.conversationId)).submission.wait(BACKGROUND_CONTEXT);
    await app.manager.titles?.idle();
    expect((await app.manager.registry.getThread(bot.id, early.conversationId))?.title).toBe("");
    const server = await FakeServer.open(app.socket, {
      title: ({ text }) => {
        if (text === "No title") throw new Error("no title now");
        return { title: `About: ${text}` };
      },
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
    });
    try {
      const forum = app.forum;
      const thread = async (text: string) => {
        const { roomId } = await forum.createThread((await forum.postAsUser({ text: "a topic" })).id);
        await forum.postAsUser({ roomId, text });
        return roomId;
      };
      const untitled = await thread("No title");
      const titled = await thread("Plan the move");
      await vi.waitFor(async () => expect((await forum.store.room(titled))?.title).toBe("About: Plan the move"));
      expect((await forum.store.room(untitled))?.title ?? "").toBe("");
      await vi.waitFor(async () =>
        expect((await app?.manager.registry.getThread(bot.id, early.conversationId))?.title).toBe("About: Book the train"),
      );
    } finally {
      await server.close();
    }
  });

  it("replies to the sending bot's thread by default and can explicitly choose its main chat", async () => {
    const { models, faux } = echoModels();
    app = await startTestRuntime(dir.path, { models });
    const ada = await app.manager.get((await app.manager.create("Ada")).id);
    const grace = await app.manager.get((await app.manager.create("Grace")).id);
    const ctx = BACKGROUND_CONTEXT;
    const fork = async (bot: typeof ada) => {
      const { conversation, submission } = await bot.send("Start here.");
      await submission.wait(ctx);
      const entry = (await conversation.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!entry) throw new Error("no message to fork from");
      return bot.fork({ entryId: entry.id });
    };
    const thread = await fork(ada);
    const graceThread = await fork(grace);
    await app.manager.registry.setThreadTitle(ada.id, thread.conversationId, "Build changes");

    faux.setResponses(Array.from({ length: 16 }, () => (context) => {
      const last = context.messages.at(-1);
      if (last?.role === "user") {
        const text = JSON.stringify(last.content);
        if (text.includes("Ask Grace.")) {
          return fauxAssistantMessage([fauxToolCall("message_bot", {
            botID: grace.id, threadID: graceThread.conversationId, text: "Check the build.",
          })], { stopReason: "toolUse" });
        }
        if (text.includes("Check the build.")) {
          return fauxAssistantMessage([fauxToolCall("message_bot", {
            botID: ada.id, text: "The build passed.",
          })], { stopReason: "toolUse" });
        }
        if (text.includes("Update Ada's main chat.")) {
          return fauxAssistantMessage([fauxToolCall("message_bot", {
            botID: ada.id, mainChat: true, text: "Available for review.",
          })], { stopReason: "toolUse" });
        }
      }
      return fauxAssistantMessage([fauxText("OK")]);
    }));

    await (await ada.send("Ask Grace.", thread.conversationId)).submission.wait(ctx);
    await (await grace.conversation(graceThread.conversationId)).waitForIdle(ctx);
    await (await ada.conversation(thread.conversationId)).waitForIdle(ctx);
    const inputs = async (bot: typeof ada, id: number) => {
      const messages: string[] = [];
      for await (const entry of bot.ownEntries(id)) {
        const shown = displayEntry(entry);
        if (shown?.role === "user") messages.push(shown.text);
      }
      return messages;
    };
    expect((await inputs(grace, graceThread.conversationId)).at(-1)).toContain(
      `in its thread “Build changes” (conversation ${thread.conversationId})`,
    );
    expect((await inputs(ada, thread.conversationId)).at(-1)).toContain("The build passed.");
    const adaMain = await ada.main();
    expect(await inputs(ada, adaMain.id)).toEqual(["Start here."]);

    await (await grace.send("Update Ada's main chat.", graceThread.conversationId)).submission.wait(ctx);
    await adaMain.waitForIdle(ctx);
    expect((await inputs(ada, adaMain.id)).at(-1)).toContain("Available for review.");
    expect((await inputs(ada, thread.conversationId)).at(-1)).toContain("The build passed.");

    // The Woven MCP's runtime request uses the same destination validation.
    const server = await FakeServer.open(app.socket);
    try {
      await server.request("thread.delete", { botId: ada.id, conversationId: thread.conversationId });
      const request = { botId: ada.id, conversationId: thread.conversationId, text: "Session report." };
      await expect(server.request("message.send", { ...request, routing: "thread" })).rejects.toThrow(/no thread/);
      await expect(server.request<Replies["message.send"]>("message.send", { ...request, routing: "reply" }))
        .resolves.toMatchObject({ conversationId: (await ada.main()).id });
    } finally {
      await server.close();
    }
  });

  it("shows a bot the images attached to a chat message and a Forum post, read from the server's content", async () => {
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
    const bots: MirrorBot[] = [];
    const forum: MirrorForum[] = [];
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "content.file": ({ digest: asked }) => {
        if (asked !== digest) throw new Error("That attachment is not on this machine.");
        return { path: file };
      },
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": (push) => (bots.push(push), {}),
      "mirror.forum": (push) => (forum.push(push), {}),
    });
    try {
      const { bot } = await server.request<{ bot: BotSummary }>("bots.create", { name: "Ada" });
      // An image alone is a message; the model gets the image itself.
      await server.request("message.send", { botId: bot.id, text: "", attachments: [attachment] });
      await vi.waitFor(() => expect(seen).toHaveLength(1), { timeout: 5000 });
      expect(seen[0]?.images).toEqual([png.toString("base64")]);
      const ada = await app.manager.get(bot.id);
      const shown: DisplayEntry[] = [];
      for await (const entry of ada.ownEntries((await ada.main()).id)) {
        const display = displayEntry(entry);
        if (display?.role === "user") shown.push(display);
      }
      expect(shown.map((entry) => entry.attachments)).toEqual([[attachment]]);
      await vi.waitFor(() =>
        expect(bots.flatMap((push) => push.items).find((item) => item.kind === "user")?.attachments).toEqual([attachment]),
      { timeout: 5000 });

      // A Forum post's image reaches the bots that hear it, named in the words before it.
      await server.request("forum.post", { text: "@Ada what is this?", mentions: [bot.id], attachments: [attachment] });
      const delivered = () => seen.find((input) => input.text.includes("what is this? [image: Pasted Image.png]"));
      await vi.waitFor(() => expect(delivered()).toBeDefined(), { timeout: 5000 });
      expect(delivered()?.images).toEqual([png.toString("base64")]);
      await vi.waitFor(() =>
        expect(forum.flatMap((push) => push.posts).find((post) => post.author === "user")?.attachments).toEqual([attachment]),
      { timeout: 5000 });
      await expect(server.request("message.send", { botId: bot.id, text: " " })).rejects.toThrow(/text or an image/);
    } finally {
      await server.close();
    }
  });

  it("orders bots and keeps teams one level deep and together in groups, over the wire", async () => {
    app = await startTestRuntime(dir.path, { models: echoModels().models });
    const server = await FakeServer.open(app.socket, {
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
    });
    type Bot = { bot: BotSummary };
    try {
      const make = async (name: string) => (await server.request<Bot>("bots.create", { name })).bot;
      const lead = await make("Lead");
      const member = await make("Member");
      const solo = await make("Solo");
      const list = async () => (await server.request<{ bots: BotSummary[] }>("bots.list")).bots;
      const names = async () => (await list()).map((bot) => bot.name);

      // Joining makes the other bot a manager; the last member leaving ends that.
      await server.request("bots.setTeam", { botId: member.id, managerId: lead.id });
      expect((await list()).find((bot) => bot.id === lead.id)?.manager).toBe(true);
      await expect(
        server.request("bots.setTeam", { botId: solo.id, managerId: member.id }),
      ).rejects.toThrow(/one level deep/);

      // A team moves to a group with its manager, never on its own.
      const { group } = await server.request<{ group: { id: string } }>("groups.create", { name: "Work" });
      await expect(
        server.request("bots.setGroup", { botId: member.id, groupId: group.id }),
      ).rejects.toThrow(/move Lead to move it/);
      await server.request("bots.setGroup", { botId: lead.id, groupId: group.id });
      expect((await list()).find((bot) => bot.id === member.id)?.groupId).toBe(group.id);

      // One stored order; a reorder must name every bot once and pushes a refresh.
      const others = (await list()).filter((bot) => ![lead.id, member.id, solo.id].includes(bot.id));
      const before = server.messages.length;
      const { bots } = await server.request<{ bots: BotSummary[] }>("bots.reorder", {
        botIds: [solo.id, lead.id, member.id, ...others.map((bot) => bot.id)],
      });
      expect(bots.map((bot) => bot.name).slice(0, 3)).toEqual(["Solo", "Lead", "Member"]);
      await server.waitFor(
        (message) => message.type === "bots.changed" && server.messages.indexOf(message) >= before,
      );
      await expect(server.request("bots.reorder", { botIds: [solo.id] })).rejects.toThrow(/every bot/);
      expect((await names()).slice(0, 3)).toEqual(["Solo", "Lead", "Member"]);

      await server.request("bots.setTeam", { botId: member.id, managerId: null });
      const after = await list();
      expect(after.find((bot) => bot.id === lead.id)?.manager).toBe(false);
      expect(after.find((bot) => bot.id === member.id)).toMatchObject({ groupId: group.id });
      expect(after.find((bot) => bot.id === member.id)?.managerId).toBeUndefined();
    } finally {
      await server.close();
    }
  });

  type Listing = HostMethods["tools.list"]["data"];
  const tool = (name: string) => ({ name, description: name, inputSchema: { type: "object", properties: {} } });

  /**
   * A runtime whose server lists Woven tools with `list`, and one bot, Ada: how often the bot has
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
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
      "mirror.purge": () => ({}),
      "tools.list": () => list(),
      ...extra,
    });
    const { bot } = await server.request<{ bot: BotSummary }>("bots.create", { name: "Ada" });
    const asked = () => server.calls("tools.list").filter((call) => call.botId === bot.id).length;
    const turn = async () => {
      const before = offered.length;
      await server.request("message.send", { botId: bot.id, text: "again" });
      await vi.waitFor(() => expect(offered.length).toBeGreaterThan(before), { timeout: 5000 });
      // The Woven tools, and the gateway's (`<server>__<tool>`).
      return (offered.at(-1) ?? []).filter((name) => name.startsWith("woven_") || name.includes("__"));
    };
    // The list is installed once its reply arrives, so a turn may start just before.
    const offers = (expected: string[]) =>
      vi.waitFor(async () => expect(await turn()).toEqual(expected), { timeout: 5000, interval: 50 });
    return { server, bot, asked, offers };
  };

  it("offers a bot the Woven tools the server lists, again when the server says they changed", async () => {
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

  it("offers every bot the MCP gateway's tools, again when the server says they changed", async () => {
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
    const { server, bot, asked, offers } = await withWovenTools(() => {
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

      // Deleting the bot closes its harness; restoring and using it opens a new one.
      await server.request("bots.delete", { botId: bot.id });
      await server.request("bots.restore", { botId: bot.id });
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

  it("fails a request the server refuses, with the server's message", async () => {
    const channel = new HostChannel();
    channel.attach((request) =>
      queueMicrotask(() => channel.deliver({ type: "host.error", id: request.id, message: "No such bot." })),
    );
    await expect(channel.call("git.setup", { botId: "x" })).rejects.toThrow("No such bot.");
  });

  it("fails plainly with no server, without an answer in time, and when the server goes away", async () => {
    const channel = new HostChannel({ timeoutMs: 50 });
    await expect(channel.call("tools.access", { botId: "x" })).rejects.toThrow(
      "The Woven server is not connected.",
    );
    const sent: HostRequest[] = [];
    const detach = channel.attach((request) => sent.push(request));
    await expect(channel.call("tools.access", { botId: "x" })).rejects.toThrow(/did not answer tools.access in time/);
    const waiting = channel.call("tools.access", { botId: "y" });
    detach();
    await expect(waiting).rejects.toThrow("The Woven server disconnected.");
    expect(sent.map((request) => request.method)).toEqual(["tools.access", "tools.access"]);
  });
});
