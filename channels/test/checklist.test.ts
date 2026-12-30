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

it("keeps the open chats of a channel whose move did not happen", async () => {
  const dir = await tempDir();
  const asked: ((message: AssistantMessage) => void)[] = [];
  const faux = fauxProvider({ tokensPerSecond: 100_000 });
  faux.setResponses(Array.from({ length: 20 }, () => (_context, options) =>
    new Promise<AssistantMessage>((resolve, reject) => {
      asked.push(resolve);
      options?.signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
    })));
  const models = createModels();
  models.setProvider(faux.provider);
  const app = await startTestRuntime(dir.path, { models, settings: testSettings("faux/faux-1") });
  const server = await FakeServer.open(app.socket);
  const events = () => server.messages.flatMap((message) => (message.type === "event" ? [message.event] : []));
  // Suspended while the model is asked: the request made after the move failed is the one to answer.
  const failMove = async (channelId: string) => {
    await expect.poll(() => asked.length).toBe(1);
    asked.length = 0;
    await server.request("channels.suspend", { channelId });
    server.messages.length = 0;
    await server.request("channels.resume", { channelId });
    await expect.poll(() => asked.length).toBe(1);
  };
  try {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const target = { channelId: channel.id };
    const { conversationId, subscriptionId } = await server.request<ConversationSnapshot>("conversation.open", target);
    await server.request("message.send", { ...target, text: "Move the site" });
    await expect.poll(() => asked.length).toBe(1);
    asked.shift()?.(checklist("in_progress", "pending"));
    await server.until(() => events().some((event) => event.kind === "plan"));

    // The reply goes on, and so does what the open chat gets: progress, the answer and the end.
    await failMove(channel.id);
    asked.shift()?.(checklist("completed", "in_progress"));
    await server.until(() => events().some((event) => event.kind === "plan"));
    expect(events().filter((event) => event.kind === "plan")).toEqual([{ kind: "plan", plan: plan("completed", "inProgress") }]);
    // Again, in the same reply.
    await failMove(channel.id);
    asked.shift()?.(fauxAssistantMessage([fauxText("Moved.")]));
    await server.until(() => events().some((event) => event.kind === "run" && event.state === "end"));
    const said = events().flatMap((event) => (event.kind === "entry" ? [event.entry.text] : []));
    expect(said).toEqual(["Moved."]);

    // A chat closed while its channel is stopped stays closed.
    await server.request("message.send", { ...target, text: "And the blog" });
    await expect.poll(() => asked.length).toBe(1);
    asked.length = 0;
    await server.request("channels.suspend", target);
    expect(await server.request("conversation.close", { ...target, conversationId, subscriptionId })).toEqual({ closed: true });
    server.messages.length = 0;
    await server.request("channels.resume", target);
    await expect.poll(() => asked.length).toBe(1);
    asked.shift()?.(fauxAssistantMessage([fauxText("Moved too.")]));
    const other = await FakeServer.open(app.socket);
    await expect.poll(async () => (await other.request<ConversationSnapshot>("conversation.open", target)).running).toBe(false);
    await other.close();
    expect(events()).toEqual([]);
  } finally {
    for (const resolve of asked) resolve(fauxAssistantMessage([fauxText("done")]));
    await server.close();
    await app.close();
    await dir.cleanup();
  }
}, 20_000);

it("picks up only what is still open after a move that did not happen, each chat on its own", async () => {
  const dir = await tempDir();
  const asked: ((message: AssistantMessage) => void)[] = [];
  const faux = fauxProvider({ tokensPerSecond: 100_000 });
  faux.setResponses(Array.from({ length: 20 }, () => (_context, options) =>
    new Promise<AssistantMessage>((resolve, reject) => {
      asked.push(resolve);
      options?.signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
    })));
  const models = createModels();
  models.setProvider(faux.provider);
  const app = await startTestRuntime(dir.path, { models, settings: testSettings("faux/faux-1") });
  const server = await FakeServer.open(app.socket);
  const other = await FakeServer.open(app.socket);
  let ended = false;
  void server.closed().then(() => { ended = true; });
  const events = (conversationId: number) =>
    server.messages.flatMap((message) => (message.type === "event" && message.conversationId === conversationId ? [message.event] : []));
  try {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const target = { channelId: channel.id };
    const open = (conversationId?: number) =>
      server.request<ConversationSnapshot>("conversation.open", { ...target, ...(conversationId ? { conversationId } : {}) });
    const reply = async (conversationId: number, text: string, answer: string) => {
      await server.request("message.send", { ...target, conversationId, text });
      await expect.poll(() => asked.length).toBe(1);
      asked.shift()?.(fauxAssistantMessage([fauxText(answer)]));
      await expect.poll(async () => (await other.request<ConversationSnapshot>("conversation.open", { ...target, conversationId })).running).toBe(false);
    };
    const main = (await open()).conversationId;
    await reply(main, "Hi", "Hello.");
    const entryId = (await open()).entries[0]?.id ?? 0;
    const fork = async () =>
      (await server.request<{ thread: ThreadSummary }>("thread.fork", { ...target, entryId })).thread.conversationId;
    const [gone, left, kept] = [await fork(), await fork(), await fork()];
    // The deleted thread is opened first, so the others come after it.
    await open(gone);
    const viewers = [await open(left), await open(left)];
    await open(kept);

    await server.request("channels.suspend", target);
    await app.manager.registry.deleteThread(channel.id, gone);
    // Each viewer closes what it opened.
    for (const { subscriptionId } of viewers) {
      expect(await server.request("conversation.close", { ...target, conversationId: left, subscriptionId })).toEqual({ closed: true });
    }
    server.messages.length = 0;
    await server.request("channels.resume", target);
    // Nothing ran, so nothing ended.
    expect(events(kept)).toEqual([]);
    expect(events(gone)).toEqual([]);

    await reply(left, "Anyone here?", "No.");
    await reply(kept, "Still there?", "Yes.");
    await server.until(() => events(kept).some((event) => event.kind === "run" && event.state === "end"));
    expect(events(kept).flatMap((event) => (event.kind === "entry" ? [event.entry.text] : []))).toEqual(["Still there?", "Yes."]);
    expect(events(left)).toEqual([]);
    expect(ended).toBe(false);
  } finally {
    for (const resolve of asked) resolve(fauxAssistantMessage([fauxText("done")]));
    await other.close();
    await server.close();
    await app.close();
    await dir.cleanup();
  }
}, 20_000);

it("ends only the chat it cannot follow after a move that did not happen, so it is opened again", async () => {
  const dir = await tempDir();
  const faux = fauxProvider({ tokensPerSecond: 100_000 });
  faux.setResponses(Array.from({ length: 4 }, () => fauxAssistantMessage([fauxText("Yes.")])));
  const models = createModels();
  models.setProvider(faux.provider);
  const app = await startTestRuntime(dir.path, { models, settings: testSettings("faux/faux-1") });
  const server = await FakeServer.open(app.socket);
  const about = (conversationId: number) =>
    server.messages.flatMap((message) =>
      (message.type === "event" || message.type === "conversation.closed") && message.conversationId === conversationId
        ? [message.type === "event" ? message.event.kind : message.type]
        : [],
    );
  const answered = async (target: Record<string, unknown>, conversationId: number) => {
    server.messages.length = 0;
    await server.request("message.send", { ...target, conversationId, text: "Still there?" });
    await server.until(() => about(conversationId).includes("run") && about(conversationId).at(-1) === "run");
  };
  try {
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const target = { channelId: channel.id };
    const main = (await server.request<ConversationSnapshot>("conversation.open", target)).conversationId;
    await answered(target, main);
    const entryId = (await server.request<ConversationSnapshot>("conversation.open", target)).entries[0]?.id ?? 0;
    const thread = (await server.request<{ thread: ThreadSummary }>("thread.fork", { ...target, entryId })).thread.conversationId;
    await server.request("conversation.open", { ...target, conversationId: thread });

    // The first chat picked up again, the main one, fails for a passing reason.
    const opened = Object.getPrototypeOf(await app.manager.get(channel.id));
    await server.request("channels.suspend", target);
    server.messages.length = 0;
    const conversation = vi.spyOn(opened, "conversation").mockRejectedValueOnce(new Error("disk I/O error"));
    await server.request("channels.resume", target);
    conversation.mockRestore();
    expect(about(main)).toEqual(["conversation.closed"]);
    expect(about(thread)).toEqual([]);
    await answered(target, thread);
    await server.request("conversation.open", target);
    await answered(target, main);

    // The channel itself opens only at the second try: its chats are picked up all the same.
    await server.request("channels.suspend", target);
    const get = vi.spyOn(app.manager, "get").mockRejectedValueOnce(new Error("disk I/O error"));
    await expect(server.request("channels.resume", target)).rejects.toThrow("disk I/O error");
    get.mockRestore();
    await answered(target, main);
  } finally {
    await server.close();
    await app.close();
    await dir.cleanup();
  }
}, 20_000);
