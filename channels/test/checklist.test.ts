import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { expect, it, vi } from "vitest";
import type { ChannelSummary, ConversationSnapshot, PlanItem, ThreadSummary } from "../src/protocol.ts";
import { tempDir } from "./helpers.ts";
import { startTestRuntime, testSettings } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

const checklist = (...statuses: ("pending" | "in_progress" | "completed")[]) =>
  fauxAssistantMessage([
    fauxToolCall("update_checklist", {
      todos: statuses.map((status, n) => ({ id: `${n}`, content: `Step ${n + 1}`, status })),
    }),
  ], { stopReason: "toolUse" });
const plan = (...statuses: PlanItem["status"][]): PlanItem[] =>
  statuses.map((status, n) => ({ text: `Step ${n + 1}`, status }));

it("shows a running reply's checklist, to whoever opens the chat, until the reply ends", async () => {
  const dir = await tempDir();
  // Each model request waits here until the test answers it.
  const asked: ((message: AssistantMessage) => void)[] = [];
  const answer = async (message: AssistantMessage) => {
    await expect.poll(() => asked.length).toBeGreaterThan(0);
    asked.shift()?.(message);
  };
  const faux = fauxProvider({ tokensPerSecond: 100_000 });
  faux.setResponses(Array.from({ length: 40 }, () => (_context, options) =>
    new Promise<AssistantMessage>((resolve, reject) => {
      asked.push(resolve);
      options?.signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
    })));
  const models = createModels();
  models.setProvider(faux.provider);
  // Keep nothing back, so a short conversation compacts.
  const settings = testSettings("faux/faux-1", { compaction: { keep_recent_tokens: 0 } });
  let app = await startTestRuntime(dir.path, { models, settings });
  let server = await FakeServer.open(app.socket);
  const open = (target: Record<string, unknown>) => server.request<ConversationSnapshot>("conversation.open", target);
  const plans = (conversationId: number) =>
    server.messages.flatMap((message) =>
      message.type === "event" && message.conversationId === conversationId && message.event.kind === "plan"
        ? [message.event.plan]
        : [],
    );
  try {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const target = { channelId: channel.id };
    const main = (await open(target)).conversationId;
    await server.request("message.send", { ...target, text: "Move the site" });
    await answer(checklist("in_progress", "pending"));
    await server.until(() => plans(main).length === 1);
    expect(plans(main)).toEqual([plan("inProgress", "pending")]);
    // Another device opens it part-way.
    expect((await open(target)).plan).toEqual(plan("inProgress", "pending"));

    // A message that joins the reply leaves its plan alone.
    await server.request("message.send", { ...target, text: "And the blog" });
    await answer(checklist("completed", "in_progress"));
    await server.until(() => plans(main).length === 2);
    expect(plans(main)[1]).toEqual(plan("completed", "inProgress"));
    // Only the plan crosses, never the call behind it.
    expect(JSON.stringify(server.messages)).not.toContain("update_checklist");

    // The history before it is compacted, then the runtime restarts, in the middle of the task.
    await expect.poll(() => asked.length).toBe(1);
    const { harness } = await app.manager.get(channel.id);
    const chat = await harness.root(BACKGROUND_CONTEXT);
    await chat.compact(undefined, BACKGROUND_CONTEXT);
    await expect.poll(() => asked.length).toBe(2);
    asked.pop()?.(fauxAssistantMessage([fauxText("The site and the blog are moving.")]));
    await expect.poll(async () =>
      (await harness.inspect(BACKGROUND_CONTEXT)).tasks.some((task) => task.record.kind === "pi.compaction"),
    ).toBe(false);
    // It lands after the next tool round.
    await answer(fauxAssistantMessage([fauxToolCall("update_checklist", { todos: "none" })], { stopReason: "toolUse" }));
    await expect.poll(async () =>
      (await chat.entries({}, 50, undefined, BACKGROUND_CONTEXT)).items.some((entry) => entry.head !== undefined),
    ).toBe(true);
    expect((await open(target)).plan).toEqual(plan("completed", "inProgress"));
    await server.close();
    await app.close();
    asked.length = 0;
    app = await startTestRuntime(dir.path, { models, settings });
    server = await FakeServer.open(app.socket);
    const resumed = await open(target);
    expect(resumed).toMatchObject({ running: true, plan: plan("completed", "inProgress") });

    // Stopped with an item open: it goes, and the next reply starts without one.
    await server.request("conversation.abort", target);
    expect(await open(target)).not.toHaveProperty("plan");
    asked.length = 0;
    await server.request("message.send", { ...target, text: "Thanks" });
    await expect.poll(() => asked.length).toBe(1);
    const next = await open(target);
    expect(next.running).toBe(true);
    expect(next).not.toHaveProperty("plan");

    // A thread's plan is its own.
    const { thread } = await server.request<{ thread: ThreadSummary }>("thread.fork", {
      ...target,
      entryId: next.entries[0]?.id ?? 0,
    });
    await answer(fauxAssistantMessage([fauxText("Any time.")]));
    await expect.poll(async () => (await open(target)).running).toBe(false);
    const inThread = { ...target, conversationId: thread.conversationId };
    await open(inThread);
    await server.request("message.send", { ...inThread, text: "Plan the blog" });
    await answer(checklist("in_progress"));
    await server.until(() => plans(thread.conversationId).length === 1);
    expect((await open(inThread)).plan).toEqual(plan("inProgress"));
    expect(await open(target)).not.toHaveProperty("plan");
  } finally {
    for (const resolve of asked) resolve(fauxAssistantMessage([fauxText("done")]));
    await server.close();
    await app.close();
    await dir.cleanup();
  }
}, 20_000);

it("gives a chat opened after a move that did not happen its checklist, and the end of the reply", async () => {
  const dir = await tempDir();
  const asked: ((message: AssistantMessage) => void)[] = [];
  const faux = fauxProvider({ tokensPerSecond: 100_000 });
  faux.setResponses(Array.from({ length: 10 }, () => (_context, options) =>
    new Promise<AssistantMessage>((resolve, reject) => {
      asked.push(resolve);
      options?.signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
    })));
  const models = createModels();
  models.setProvider(faux.provider);
  const app = await startTestRuntime(dir.path, { models, settings: testSettings("faux/faux-1") });
  const server = await FakeServer.open(app.socket);
  const events = () => server.messages.flatMap((message) => (message.type === "event" ? [message.event] : []));
  try {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const target = { channelId: channel.id };
    await server.request("conversation.open", target);
    await server.request("message.send", { ...target, text: "Move the site" });
    await expect.poll(() => asked.length).toBe(1);
    asked.shift()?.(checklist("in_progress", "pending"));
    await server.until(() => events().some((event) => event.kind === "plan"));
    await expect.poll(() => asked.length).toBe(1);
    asked.length = 0;

    await server.request("channels.suspend", target);
    await server.request("channels.resume", target);
    server.messages.length = 0;
    expect(await server.request("conversation.open", target)).toMatchObject({ running: true, plan: plan("inProgress", "pending") });
    await expect.poll(() => asked.length).toBe(1);
    asked.shift()?.(fauxAssistantMessage([fauxText("Moved.")]));
    await server.until(() => events().some((event) => event.kind === "run" && event.state === "end"));
    expect(events().flatMap((event) => (event.kind === "entry" ? [event.entry.text] : []))).toEqual(["Moved."]);
  } finally {
    for (const resolve of asked) resolve(fauxAssistantMessage([fauxText("done")]));
    await server.close();
    await app.close();
    await dir.cleanup();
  }
}, 20_000);

it("ends a chat for those who have it open when opening it once more fails, and says when a thread is gone", async () => {
  const dir = await tempDir();
  const faux = fauxProvider({ tokensPerSecond: 100_000 });
  faux.setResponses(Array.from({ length: 4 }, () => fauxAssistantMessage([fauxText("Yes.")])));
  const models = createModels();
  models.setProvider(faux.provider);
  const app = await startTestRuntime(dir.path, { models, settings: testSettings("faux/faux-1") });
  const server = await FakeServer.open(app.socket);
  const closed = () => server.messages.filter((message) => message.type === "conversation.closed");
  try {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const target = { channelId: channel.id };
    const chat = await (await app.manager.get(channel.id)).main();
    const failOpen = async () => {
      const entries = vi.spyOn(Object.getPrototypeOf(chat), "entries").mockRejectedValueOnce(new Error("disk I/O error"));
      await expect(server.request("conversation.open", target)).rejects.toThrow("disk I/O error");
      entries.mockRestore();
    };
    // Nobody has it open yet: there is no one to tell.
    await failOpen();
    expect(closed()).toEqual([]);
    const { conversationId } = await server.request<ConversationSnapshot>("conversation.open", target);
    await failOpen();
    expect(closed()).toEqual([{ type: "conversation.closed", ...target, conversationId }]);

    // Opened again, it is followed.
    await server.request("conversation.open", target);
    await server.request("message.send", { ...target, text: "Still there?" });
    await server.until(() =>
      server.messages.some((message) => message.type === "event" && message.event.kind === "entry" && message.event.entry.text === "Yes."));

    // Two open it at once. When the second fails, the first one's snapshot comes too late to be followed.
    const openTogether = async (second: "opens" | "fails") => {
      const prototype = Object.getPrototypeOf(chat);
      const read = prototype.entries;
      let release = () => {};
      const held = new Promise<void>((resolve) => { release = resolve; });
      const entries = vi.spyOn(prototype, "entries").mockImplementationOnce(async function (this: unknown, ...args: unknown[]) {
        await held;
        return read.apply(this, args);
      });
      if (second === "fails") entries.mockRejectedValueOnce(new Error("disk I/O error"));
      server.messages.length = 0;
      const first = server.request<ConversationSnapshot>("conversation.open", target).then(() => "opened", (error: Error) => error.message);
      await expect.poll(() => entries.mock.calls.length).toBe(1);
      const other = await server.request("conversation.open", target).then(() => "opened", (error: Error) => error.message);
      release();
      const outcome = [await first, other];
      entries.mockRestore();
      return outcome;
    };
    expect(await openTogether("fails")).toEqual(["Conversation updates temporarily unavailable", "disk I/O error"]);
    expect(server.messages.map((message) => message.type)).toEqual(["conversation.closed", "error", "error"]);
    expect(await openTogether("opens")).toEqual(["opened", "opened"]);

    // A thread that is gone is told apart from an open that failed.
    await expect(server.request("conversation.open", { ...target, conversationId: 999 })).rejects.toThrow("no thread 999");
    expect(server.messages.flatMap((message) => (message.type === "error" ? [message.code] : []))).toEqual(["notFound"]);
  } finally {
    await server.close();
    await app.close();
    await dir.cleanup();
  }
}, 20_000);
