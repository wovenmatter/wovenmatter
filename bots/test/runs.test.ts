import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText } from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type {
  BotRun,
  BotSummary,
  ConversationSnapshot,
  ForumPost,
  ForumState,
  ForumThreadSummary,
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
  beforeEach(async () => {
    dir = await tempDir();
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(
      Array.from({ length: 20 }, () => async () => {
        await held;
        return fauxAssistantMessage([fauxText("done")]);
      }),
    );
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "tools.access": () => ({ allowed: false }),
    });
  });
  afterEach(async () => {
    letGo();
    await server.close();
    await app.close();
    await dir.cleanup();
  });

  const pushed = (botId: string) =>
    server.messages.flatMap((message: ServerMessage) =>
      message.type === "runs.changed" && message.botId === botId
        ? [{ botId, main: message.main, threads: message.threads }]
        : [],
    );
  const listed = async () => (await server.request<{ runs: BotRun[] }>("runs.list")).runs;
  const forumPushed = () =>
    server.messages.flatMap((message: ServerMessage) => (message.type === "runs.forumChanged" ? [message.roomIds] : []));
  const forumListed = async () =>
    (await server.request<{ forumRoomIds: number[] }>("runs.list")).forumRoomIds;

  it("says when a channel's main chat or one of its threads has a turn running, and when it ends", async () => {
    const { bot } = await server.request<{ bot: BotSummary }>("bots.create", { name: "Ada" });
    const idle = { botId: bot.id, main: false, threads: [] };

    hold();
    await server.request("message.send", { botId: bot.id, text: "hello" });
    await server.until(() => pushed(bot.id).length === 1);
    expect(await app.idleForUpdate()).toBe(false);
    expect(pushed(bot.id)).toEqual([{ botId: bot.id, main: true, threads: [] }]);
    expect(await listed()).toEqual([{ botId: bot.id, main: true, threads: [] }]);
    letGo();
    await server.until(() => pushed(bot.id).length === 2);
    expect(pushed(bot.id)[1]).toEqual(idle);
    expect(await listed()).toEqual([]);

    const main = await server.request<ConversationSnapshot>("conversation.open", { botId: bot.id });
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", {
      botId: bot.id,
      entryId: main.entries.at(-1)?.id ?? 0,
    });
    hold();
    await server.request("message.send", { botId: bot.id, conversationId: thread.conversationId, text: "aside" });
    await server.until(() => pushed(bot.id).length === 3);
    expect(pushed(bot.id)[2]).toEqual({ botId: bot.id, main: false, threads: [thread.conversationId] });
    letGo();
    await server.until(() => pushed(bot.id).length === 4);
    expect(pushed(bot.id)[3]).toEqual(idle);
    await expect.poll(() => app.idleForUpdate()).toBe(true);
  });

  it("says which Forum room has a channel's turn running, and never as the channel's own chats", async () => {
    // Only the first bot the runtime makes: another bot would take a turn on its replies.
    let bots: BotSummary[] = [];
    for (let tries = 0; bots.length === 0; tries += 1) {
      if (tries > 300) throw new Error("the first channel never appeared");
      bots = (await server.request<{ bots: BotSummary[] }>("bots.list")).bots;
      if (bots.length === 0) await new Promise((resolve) => setTimeout(resolve, 10));
    }
    expect(bots).toHaveLength(1);
    const bot = bots[0] as BotSummary;
    const { mainRoomId } = await server.request<ForumState>("forum.get");

    hold();
    const { post } = await server.request<{ post: ForumPost }>("forum.post", { text: "@Bot hello", mentions: [bot.id] });
    await server.until(() => forumPushed().length === 1);
    expect(forumPushed()).toEqual([[mainRoomId]]);
    expect(await forumListed()).toEqual([mainRoomId]);
    // Its seat is not one of its own chats: its row shows nothing running.
    expect(await listed()).toEqual([]);
    letGo();
    await server.until(() => forumPushed().length === 2);
    expect(forumPushed()[1]).toEqual([]);
    expect(await forumListed()).toEqual([]);

    const { thread } = await server.request<{ thread: ForumThreadSummary }>("forum.thread.create", { postId: post.id });
    hold();
    await server.request("forum.post", { roomId: thread.roomId, text: "@Bot aside", mentions: [bot.id] });
    await server.until(() => forumPushed().length === 3);
    expect(await app.idleForUpdate()).toBe(false);
    expect(forumPushed()[2]).toEqual([thread.roomId]);
    expect(await forumListed()).toEqual([thread.roomId]);
    expect(await listed()).toEqual([]);
    letGo();
    await server.until(() => forumPushed().length === 4);
    expect(forumPushed()[3]).toEqual([]);
    expect(pushed(bot.id).filter((run) => run.main || run.threads.length)).toEqual([]);
  });
});
