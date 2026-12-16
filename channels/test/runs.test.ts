import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText } from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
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
});
