// Goals of a channel's chats, with faux models only.
import { join } from "node:path";
import { createModels } from "@earendil-works/pi-ai/models";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import { fauxAssistantMessage, fauxProvider, fauxText, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { createChannelHarnessOptions } from "../src/agent.ts";
import { type Channel, ChannelManager } from "../src/channels.ts";
import type { Profile } from "../src/config.ts";
import { type Goal, goalNotice, goalOf, goalSent, stripGoalNote } from "../src/goals.ts";
import { mirrorItems } from "../src/mirror.ts";
import { ModelAvailability } from "../src/limits.ts";
import { exportChannel, importChannel, removeChannel } from "../src/move.ts";
import { ProfileStore } from "../src/profiles.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import { tempDir } from "./helpers.ts";

const ctx = BACKGROUND_CONTEXT;
const GOAL = "ship the thing";

const say = (text: string) => fauxAssistantMessage([fauxText(text)]);
const met = () =>
  fauxAssistantMessage([fauxToolCall("goal_met", { evidence: "It shipped." })], { stopReason: "toolUse" });
const nothing = () => fauxAssistantMessage([]);
/** An answer that never comes: the request ends only when its runtime stops it. */
const never = ({ signal }: Request) =>
  new Promise<AssistantMessage>((_resolve, reject) => {
    if (signal?.aborted) reject(new Error("stopped"));
    signal?.addEventListener("abort", () => reject(new Error("stopped")));
  });

/** A request as the test's model sees it: its latest user text, its model, and whether it follows a tool. */
type Request = { text: string; model: string; afterTool: boolean; signal: AbortSignal | undefined };
type Answer = (request: Request, count: number) => AssistantMessage | Promise<AssistantMessage>;

const closers: (() => Promise<unknown>)[] = [];
let dir: Awaited<ReturnType<typeof tempDir>>;
beforeEach(async () => {
  dir = await tempDir();
});
afterEach(async () => {
  for (const close of closers.splice(0).reverse()) await close();
  await dir.cleanup();
});

/** One machine's runtime: `answer` is its model, `owed` what its server says about started sessions. */
async function openMachine(name: string, answer: Answer) {
  const db = await openSharedDatabase(join(dir.path, `${name}.sqlite`));
  const requests: Request[] = [];
  const machine = {
    path: join(dir.path, `${name}.sqlite`),
    requests,
    answer,
    owed: async (_conversationId: number): Promise<boolean> => false,
  };
  const faux = fauxProvider({ models: [{ id: "main" }, { id: "spare" }] });
  faux.setResponses(
    Array.from({ length: 200 }, () => (context, options, _state, model) => {
      const messages = context.messages as readonly { role: string; content: unknown }[];
      const content = messages.findLast((message) => message.role === "user")?.content;
      const text =
        typeof content === "string"
          ? content
          : ((content ?? []) as { text?: string }[]).map((block) => block.text ?? "").join("");
      const request = { text, model: model.id, afterTool: messages.at(-1)?.role === "toolResult", signal: options?.signal };
      requests.push(request);
      return request.afterTool ? say("Done.") : machine.answer(request, requests.length);
    }),
  );
  const models = createModels();
  models.setProvider(faux.provider);
  const profile: Profile = {
    id: "default",
    name: "Default",
    main: "faux/main",
    fallbacks: ["faux/spare"],
    reasoning: "high",
    memoryReasoning: "medium",
    pool: [],
  };
  const availability = new ModelAvailability();
  const manager = await ChannelManager.open({
    db,
    profiles: new ProfileStore({ defaultId: profile.id, profiles: [profile] }),
    availability,
    harnessOptions: (channel, self) =>
      createChannelHarnessOptions({
        channel,
        models,
        profile: () => profile,
        onLimit: (conversationId, model, limit) => self.reportLimit(channel.id, conversationId, model, limit),
        goals: {
          awaitsReport: (id) => machine.owed(id),
          waitMs: 20,
        },
      }),
  });
  let closed = false;
  const close = async () => {
    if (closed) return;
    closed = true;
    await manager.close();
    await db.close();
  };
  closers.push(close);
  return Object.assign(machine, { manager, availability, close });
}

async function entries(channel: Channel, conversationId?: number) {
  const conversation = await channel.conversation(conversationId);
  return (await conversation.entries({ order: "ascending" }, 200, undefined, ctx)).items;
}

async function notices(channel: Channel, conversationId?: number): Promise<string[]> {
  return (await entries(channel, conversationId)).flatMap((entry) => goalNotice(entry)?.text ?? []);
}

const goalTurns = async (channel: Channel, conversationId?: number) =>
  (await entries(channel, conversationId)).filter(goalSent).length;

/** The conversation's goal without its bookkeeping. */
async function goal(channel: Channel, conversationId?: number): Promise<Pick<Goal, "text" | "pause"> | undefined> {
  const found = await goalOf(channel.harness, (await channel.conversation(conversationId)).id, ctx);
  return found && { text: found.text, ...(found.pause ? { pause: found.pause } : {}) };
}

const start = (channel: Channel, text: string = GOAL, conversationId?: number) => channel.setGoal(text, conversationId);

async function until(check: () => Promise<boolean> | boolean): Promise<void> {
  const deadline = Date.now() + 15_000;
  while (!(await check())) {
    if (Date.now() > deadline) throw new Error("timed out");
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

const idle = (channel: Channel) =>
  until(async () => {
    const live = await channel.harness.inspect(ctx);
    return live.submissions.length === 0 && live.tasks.every((task) => task.record.background);
  });

/** Long enough for a turn that should not come. */
const settle = () => new Promise((resolve) => setTimeout(resolve, 150));

/** An answer the test lets go of. */
function gate() {
  let open = () => {};
  const opened = new Promise<void>((resolve) => {
    open = resolve;
  });
  return { opened, open };
}

async function openChannel(answer: Answer) {
  const machine = await openMachine("one", answer);
  const { id } = await machine.manager.create("Ada");
  return { machine, id, channel: await machine.manager.get(id) };
}

describe("goals", () => {
  it("works on until goal_met clears the goal", async () => {
    const { machine, channel } = await openChannel((_request, count) => (count < 3 ? say("Working.") : met()));
    await start(channel);
    await until(async () => !(await goal(channel)));
    await idle(channel);
    await settle();
    const sent = (await entries(channel)).filter((entry) => entry.kind === "channel.input");
    expect(sent.map(goalSent)).toEqual([false, true, true]);
    expect(stripGoalNote(machine.requests[0]?.text ?? "")).toBe(GOAL);
    expect(machine.requests[1]?.text).toContain(GOAL);
    expect(machine.requests).toHaveLength(4);
    expect(await notices(channel)).toEqual([`Goal met: ${GOAL}\n\nIt shipped.`]);
    // The library keeps the goal's own messages and lines as the goal's.
    const kept = mirrorItems(await entries(channel)).items.map(({ item }) => item);
    expect(kept.filter(({ from }) => from).map(({ kind, text, from }) => [kind, text, from?.source])).toEqual([
      ["user", "Continue toward the goal.", "goal"],
      ["user", "Continue toward the goal.", "goal"],
      ["goalMet", `Goal met: ${GOAL}\n\nIt shipped.`, "goal"],
    ]);
    // Each starts a turn of its own.
    expect(kept.some(({ steering }) => steering)).toBe(false);
  });

  it("does not steer a running turn, and starts when that turn ends", async () => {
    const held = gate();
    const { machine, channel } = await openChannel(async (_request, count) => {
      if (count > 1) return met();
      await held.opened;
      return say("Hello.");
    });
    await channel.send("hello");
    await until(() => machine.requests.length === 1);
    await start(channel);
    expect(machine.requests).toHaveLength(1);
    held.open();
    await until(async () => !(await goal(channel)));
    expect(await goalTurns(channel)).toBe(1);
  });

  it("replaces and clears a goal", async () => {
    const held = gate();
    const { machine, channel } = await openChannel(async () => {
      await held.opened;
      return say("Working.");
    });
    await start(channel, "the first");
    await until(() => machine.requests.length === 1);
    await start(channel, "the second");
    expect(await goal(channel)).toEqual({ text: "the second" });
    await channel.setGoal(undefined);
    expect(await goal(channel)).toBeUndefined();
    held.open();
    await idle(channel);
    await settle();
    expect(await goalTurns(channel)).toBe(0);
  });

  it("pauses on Stop until the person writes", async () => {
    const held = gate();
    const { machine, channel } = await openChannel(async (_request, count) => {
      if (count === 1) await held.opened;
      return count === 4 ? met() : say("Yes.");
    });
    await start(channel);
    await until(() => machine.requests.length === 1);
    const stopping = channel.abort();
    held.open();
    await stopping;
    expect(await goal(channel)).toEqual({ text: GOAL, pause: "stopped" });
    // A message that is not the person's is answered and leaves it paused.
    await channel.send("a report", undefined, 1);
    await until(() => machine.requests.length === 2);
    await idle(channel);
    await settle();
    expect(await goal(channel)).toEqual({ text: GOAL, pause: "stopped" });
    expect(await goalTurns(channel)).toBe(0);
    await channel.send("go on");
    await until(async () => !(await goal(channel)));
    expect(await goalTurns(channel)).toBe(1);
  });

  it("pauses after three goal turns in a row that did nothing", async () => {
    const { machine, channel } = await openChannel((_request, count) => (count === 1 ? say("Working.") : nothing()));
    await start(channel);
    await until(async () => (await goal(channel))?.pause === "idle");
    await idle(channel);
    await settle();
    expect(await goalTurns(channel)).toBe(3);
    expect(machine.requests).toHaveLength(4);
    expect(await notices(channel)).toEqual([
      "Stopped working toward the goal: the last three turns did nothing. Send a message to resume.",
    ]);
  });

  it("is not continued by a failed turn, but by the next one that answers", async () => {
    const { channel } = await openChannel((_request, count) => {
      if (count === 1) return fauxAssistantMessage([], { stopReason: "error", errorMessage: "invalid request" });
      return count === 2 ? say("Yes.") : met();
    });
    await start(channel);
    await idle(channel);
    await settle();
    expect(await goalTurns(channel)).toBe(0);
    expect(await goal(channel)).toEqual({ text: GOAL });
    await channel.send("a report", undefined, 1);
    await until(async () => !(await goal(channel)));
    expect(await goalTurns(channel)).toBe(1);
  });

  it("starts a thread without its parent's goal", async () => {
    const { channel } = await openChannel((request) =>
      request.text.includes("in the thread") ? say("Hi.") : nothing(),
    );
    await start(channel);
    await until(async () => (await goal(channel))?.pause === "idle");
    await idle(channel);
    const last = (await entries(channel)).findLast((entry) => entry.kind === "channel.input");
    const { conversationId } = await channel.fork({ entryId: Number(last?.id) });
    expect(await goal(channel, conversationId)).toBeUndefined();
    await channel.send("in the thread", conversationId);
    await idle(channel);
    await settle();
    const own = (await entries(channel, conversationId)).filter((entry) => entry.conversationId === conversationId);
    expect(own.filter(goalSent)).toHaveLength(0);
  });
});

describe("a turn and the goal it belongs to", () => {
  /** A goal whose turn has answered and is held as it asks what is next: the goal set then queues its first message. */
  async function replacedAtTheEnd() {
    const held = gate();
    const { machine, channel } = await openChannel(() => say("Working."));
    let asked = false;
    machine.owed = async () => {
      asked = true;
      await held.opened;
      return false;
    };
    await start(channel, "the first");
    await until(() => asked);
    await start(channel, "the second");
    return { machine, channel, held };
  }

  it("takes back what a deleted goal had queued", async () => {
    const { machine, channel, held } = await replacedAtTheEnd();
    await channel.setGoal(undefined);
    held.open();
    await idle(channel);
    await settle();
    expect(machine.requests).toHaveLength(1);
    expect(await goal(channel)).toBeUndefined();
  });

  it("starts only the last of the goals set as a turn ends", async () => {
    const { machine, channel, held } = await replacedAtTheEnd();
    machine.answer = () => met();
    await start(channel, "the third");
    held.open();
    await until(async () => !(await goal(channel)));
    await idle(channel);
    expect(machine.requests.some(({ text }) => text.includes("the second"))).toBe(false);
    expect(await notices(channel)).toEqual(["Goal met: the third\n\nIt shipped."]);
  });

  it("does not let an earlier goal's turn meet the one that replaced it", async () => {
    const held = gate();
    const { machine, channel } = await openChannel(async (_request, count) => {
      if (count === 1) await held.opened;
      return met();
    });
    await start(channel, "the first");
    await until(() => machine.requests.length === 1);
    await start(channel, "the second");
    held.open();
    await until(async () => !(await goal(channel)));
    await idle(channel);
    // Met by its own turn, after the first goal's had ended.
    expect(await goalTurns(channel)).toBe(1);
    expect(machine.requests.some(({ text }) => text.includes("the second"))).toBe(true);
    expect(await notices(channel)).toEqual(["Goal met: the second\n\nIt shipped."]);
  });

  it("does not let another turn meet a stopped goal", async () => {
    const { machine, channel } = await openChannel((request, count) => (count === 1 ? never(request) : met()));
    await start(channel);
    await until(() => machine.requests.length === 1);
    await channel.abort();
    await channel.send("the timer", undefined, 0, undefined, { from: { name: "T", source: "timer" } });
    await until(() => machine.requests.length === 3);
    await idle(channel);
    expect(await goal(channel)).toEqual({ text: GOAL, pause: "stopped" });
    expect(await notices(channel)).toEqual([]);
    // The person's message resumes it, and its turn may meet it.
    await channel.send("go on");
    await until(async () => !(await goal(channel)));
    expect(await goalTurns(channel)).toBe(0);
  });
});

describe("a goal and usage limits", () => {
  const limited = () => fauxAssistantMessage([], { stopReason: "error", errorMessage: "usage_limit_reached" });

  it("goes on with the fallback a message would get", async () => {
    const { machine, channel } = await openChannel((request, count) => {
      if (count === 1) return say("Working.");
      if (request.model === "main") return limited();
      return count < 5 ? say("Still working.") : met();
    });
    await start(channel);
    await until(async () => !(await goal(channel)));
    expect(machine.requests.slice(0, 5).map(({ model }) => model)).toEqual(["main", "main", "spare", "spare", "spare"]);
  });

  it("fails as a message does when every model is out, and does not go on by itself", async () => {
    const { machine, channel } = await openChannel((_request, count) => (count === 1 ? say("Working.") : limited()));
    const other = await openMachine("two", limited);
    const plain = await other.manager.get((await other.manager.create("Bo")).id);
    await Promise.all([start(channel), plain.send("hello")]);
    const failed = async (of: Channel) => (await entries(of)).at(-1)?.model?.[0]?.role === "assistant";
    await until(async () => machine.requests.length > 1 && (await goalTurns(channel)) === 1 && (await failed(plain)));
    await Promise.all([idle(channel), idle(plain)]);
    await settle();
    // The goal's turn asked the models a message asks, as often.
    expect(machine.requests.slice(1).map(({ model }) => model)).toEqual(other.requests.map(({ model }) => model));
    expect((await entries(channel)).at(-1)?.model?.[0]).toMatchObject({ stopReason: "error" });
    expect(await goal(channel)).toEqual({ text: GOAL });
    expect(await goalTurns(channel)).toBe(1);
  });
});

describe("a timer and a goal", () => {
  it("finds the chat busy as long as the goal is worked toward", async () => {
    const attempts: Promise<unknown>[] = [];
    const { channel } = await openChannel((_request, count) => (count < 6 ? say("Working.") : met()));
    await start(channel);
    // Tried all along, also as one goal turn ends and the next begins.
    while (await goal(channel)) {
      attempts.push(channel.send("the timer", undefined, 0, undefined, { from: { name: "T", source: "timer" }, whenBusy: "reject" }));
      await Promise.allSettled(attempts.slice(-1));
    }
    const sent = (await Promise.allSettled(attempts)).filter((attempt) => attempt.status === "fulfilled");
    expect(attempts.length).toBeGreaterThan(5);
    expect(await goalTurns(channel)).toBe(5);
    // Only one tried after the goal was met can have gone.
    expect(sent.length).toBeLessThanOrEqual(1);
  });
});

describe("a goal that waits for a session's report", () => {
  it("goes on when the session is gone, and is no work under way meanwhile", async () => {
    const { machine, channel } = await openChannel((_request, count) => (count === 1 ? say("Started one.") : met()));
    let gone = false;
    machine.owed = async () => !gone;
    await start(channel);
    await until(async () => (await goalOf(channel.harness, (await channel.main()).id, ctx))?.wait !== undefined);
    await idle(channel);
    await settle();
    expect(machine.requests).toHaveLength(1);
    expect(await machine.manager.activeWork()).toBe(0);
    gone = true;
    await until(async () => !(await goal(channel)));
    expect(await goalTurns(channel)).toBe(1);
  });

  it("goes on from the report's own turn, once", async () => {
    const { machine, channel } = await openChannel((_request, count) => (count < 3 ? say("Ok.") : met()));
    let owed = true;
    machine.owed = async () => owed;
    await start(channel);
    await until(() => machine.requests.length === 1);
    await idle(channel);
    owed = false;
    await channel.send("the report", undefined, 1);
    await until(async () => !(await goal(channel)));
    await idle(channel);
    await settle();
    expect(await goalTurns(channel)).toBe(1);
  });

  it("does not go on by itself when the report's turn fails", async () => {
    const { machine, channel } = await openChannel((_request, count) =>
      count === 1
        ? say("Started one.")
        : fauxAssistantMessage([], { stopReason: "error", errorMessage: "usage_limit_reached" }),
    );
    let owed = true;
    machine.owed = async () => owed;
    await start(channel);
    await until(async () => (await goalOf(channel.harness, (await channel.main()).id, ctx))?.wait !== undefined);
    await idle(channel);
    // Its session owes nothing more from here on, but the wait looks only once the turn has failed.
    await channel.send("the report", undefined, 1);
    await idle(channel);
    const before = machine.requests.length;
    owed = false;
    await settle();
    expect(machine.requests).toHaveLength(before);
    expect(await goalTurns(channel)).toBe(0);
    expect(await goal(channel)).toEqual({ text: GOAL });
  });

  it("waits on while the server cannot say", async () => {
    const { machine, channel } = await openChannel((_request, count) => (count === 1 ? say("Ok.") : met()));
    machine.owed = async () => {
      throw new Error("the server is away");
    };
    await start(channel);
    await until(() => machine.requests.length === 1);
    await settle();
    expect(await goalTurns(channel)).toBe(0);
    machine.owed = async () => false;
    await until(async () => !(await goal(channel)));
  });
});

describe("a goal whose channel or thread goes away", () => {
  it("goes on after a restart in the middle of its turn", async () => {
    const { machine, id, channel } = await openChannel((request, count) => (count === 2 ? never(request) : say("Working.")));
    await start(channel);
    await until(() => machine.requests.length === 2);
    await machine.close();
    const again = await openMachine("one", () => met());
    const reopened = await again.manager.get(id);
    await until(async () => !(await goal(reopened)));
    // The interrupted turn was taken up, not sent a second time.
    expect(await goalTurns(reopened)).toBe(1);
  });

  it("ends with a deleted thread", async () => {
    const { machine, channel } = await openChannel(() => say("Working."));
    await channel.send("hello");
    await until(() => machine.requests.length === 1);
    await idle(channel);
    const last = (await entries(channel)).at(-1);
    const { conversationId } = await channel.fork({ entryId: Number(last?.id) });
    machine.owed = async () => true;
    await start(channel, GOAL, conversationId);
    await until(async () => (await goalOf(channel.harness, conversationId, ctx))?.wait !== undefined);
    await channel.deleteThread(conversationId);
    machine.owed = async () => false;
    const before = machine.requests.length;
    await until(async () => (await channel.harness.inspect(ctx)).tasks.length === 0);
    await settle();
    expect(machine.requests).toHaveLength(before);
  });

  it("is paused by the Trash, and only its interrupted turn goes on after a restore", async () => {
    const { machine, id, channel } = await openChannel((request, count) => {
      if (count === 2) return never(request);
      return count === 4 ? met() : say("Working.");
    });
    await start(channel);
    await until(() => machine.requests.length === 2);
    await machine.manager.delete(id);
    await machine.manager.restore(id);
    const restored = await machine.manager.get(id);
    await idle(restored);
    await settle();
    expect(await goal(restored)).toEqual({ text: GOAL, pause: "stopped" });
    expect(machine.requests).toHaveLength(3);
    expect(await goalTurns(restored)).toBe(1);
    await restored.send("go on");
    await until(async () => !(await goal(restored)));
  });

  it("leaves what others sent queued through the Trash", async () => {
    const { machine, id, channel } = await openChannel((request, count) => (count === 1 ? never(request) : say("Yes.")));
    await start(channel);
    await until(() => machine.requests.length === 1);
    const report = (to: Channel) => to.send("the report", undefined, 1, undefined, { requestId: "report" });
    await channel.send("my message");
    await report(channel);
    await machine.manager.delete(id);
    await machine.manager.restore(id);
    const restored = await machine.manager.get(id);
    await idle(restored);
    await settle();
    const sent = JSON.stringify((await entries(restored)).filter((entry) => entry.kind === "channel.input"));
    expect(sent.split("my message")).toHaveLength(2);
    expect(sent.split("the report")).toHaveLength(2);
    expect((await report(restored)).repeated).toBe(true);
    expect((await entries(restored)).at(-1)?.model?.[0]).toMatchObject({ role: "assistant", stopReason: "stop" });
    expect(await goal(restored)).toEqual({ text: GOAL, pause: "stopped" });
    expect(await goalTurns(restored)).toBe(0);
  });

  it("does not send what it had queued itself after the Trash", async () => {
    const held = gate();
    const { machine, id, channel } = await openChannel(() => say("Working."));
    let asked = false;
    machine.owed = async () => {
      asked = true;
      await held.opened;
      return false;
    };
    await start(channel, "the first");
    await until(() => asked);
    await start(channel, "the second");
    const deleting = machine.manager.delete(id);
    await until(async () => (await machine.manager.listDeleted()).length === 1);
    held.open();
    await deleting;
    await machine.manager.restore(id);
    const restored = await machine.manager.get(id);
    await idle(restored);
    await settle();
    expect(machine.requests).toHaveLength(1);
    expect(await goal(restored)).toEqual({ text: "the second", pause: "stopped" });
  });

  it.each(["before", "after"])("is paused once when the restore is cut off just %s its mark is cleared", async (when) => {
    const { machine, id, channel } = await openChannel((request, count) => (count === 2 ? never(request) : say("Working.")));
    await start(channel);
    await until(() => machine.requests.length === 2);
    await machine.manager.delete(id);
    const { registry } = machine.manager;
    const clear = registry.goalsPaused.bind(registry);
    registry.goalsPaused = async (channelId) => {
      if (when === "after") await clear(channelId);
      throw new Error("cut off");
    };
    await expect(machine.manager.restore(id)).rejects.toThrow("cut off");
    expect(await registry.goalsToPause(id)).toBe(when === "before");
    await machine.close();
    expect(machine.requests).toHaveLength(2);
    const again = await openMachine("one", (_request, count) => (count === 1 ? say("Working.") : met()));
    const reopened = await again.manager.get(id);
    await idle(reopened);
    await settle();
    expect(await goal(reopened)).toEqual({ text: GOAL, pause: "stopped" });
    expect(again.requests).toHaveLength(1);
    expect(await again.manager.registry.goalsToPause(id)).toBe(false);
    // Resumed by the person, it is not paused again by a later start.
    await reopened.send("go on");
    await until(async () => !(await goal(reopened)));
  });

  it("is paused, in every chat, when the channel is deleted while it is closed", async () => {
    const { machine, id, channel } = await openChannel((request) => (request.text.includes("hello") ? say("Hi.") : never(request)));
    await channel.send("hello");
    await until(() => machine.requests.length === 1);
    await idle(channel);
    const { conversationId } = await channel.fork({ entryId: Number((await entries(channel)).at(-1)?.id) });
    await start(channel);
    await start(channel, "the thread's", conversationId);
    await until(() => machine.requests.length === 3);
    await machine.manager.suspend(id);
    await machine.manager.delete(id);
    await machine.manager.resume(id);
    machine.answer = () => say("Working.");
    await machine.manager.restore(id);
    const restored = await machine.manager.get(id);
    await idle(restored);
    await settle();
    expect(await goal(restored)).toEqual({ text: GOAL, pause: "stopped" });
    expect(await goal(restored, conversationId)).toEqual({ text: "the thread's", pause: "stopped" });
    expect(machine.requests).toHaveLength(5);
  });

  it("is still paused when the deleted channel moves before it is restored", async () => {
    const { machine, id, channel } = await openChannel((request) => never(request));
    await start(channel);
    await until(() => machine.requests.length === 1);
    await machine.manager.delete(id);
    const file = join(dir.path, "moved.sqlite");
    await exportChannel(machine.path, id, file);
    const other = await openMachine("two", () => say("Working."));
    importChannel(other.path, file);
    await other.manager.restore(id);
    const moved = await other.manager.get(id);
    await idle(moved);
    await settle();
    expect(await goal(moved)).toEqual({ text: GOAL, pause: "stopped" });
    expect(other.requests).toHaveLength(1);
  });

  it("moves with the channel and runs on one machine only", async () => {
    const { machine, id, channel } = await openChannel((request, count) => (count === 2 ? never(request) : say("Working.")));
    await start(channel);
    await until(() => machine.requests.length === 2);
    await machine.manager.suspend(id);
    const file = join(dir.path, "moved.sqlite");
    await exportChannel(machine.path, id, file);
    const other = await openMachine("two", () => met());
    importChannel(other.path, file);
    await other.manager.adopt(id);
    await machine.manager.remove(id, () => removeChannel(machine.path, id));
    const moved = await other.manager.get(id);
    await until(async () => !(await goal(moved)));
    await idle(moved);
    await settle();
    expect(machine.requests).toHaveLength(2);
    expect(await notices(moved)).toHaveLength(1);
  });
});
