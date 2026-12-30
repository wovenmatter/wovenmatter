import { randomUUID } from "node:crypto";
import type { Context } from "@earendil-works/chord/context";
import {
  type Conversation,
  ConversationBusy,
  type ConversationId,
  defineDoc,
  defineEntry,
  defineExtension,
  defineTask,
  defineTool,
  type EntryRecord,
  type Extension,
  GenerationTask,
  type Harness,
  hook,
  hookTask,
  InboxDoc,
  type InputSubmissionDraft,
  LiveDoc,
  type TaskRuntime,
  type Tx,
} from "@earendil-works/pi-durable";
import { Type } from "typebox";
import { conversationId as toConversationId, entryId as toEntryId } from "./ids.ts";

// A goal is a prompt that belongs to one conversation of a channel: its main chat or a thread. The
// channel works toward it as a session does (`Goals.swift`):
//
// - Setting one starts a turn toward it, or, while a turn runs, takes effect when that turn ends.
// - Each turn that ends with an answer and the goal still set is followed by another toward it. Both are
//   one commit, so a crash neither loses the next turn nor makes two, and nothing finds the chat idle between.
// - `goal_met` or the person clears it.
// - It pauses after Stop, and after three goal turns in a row that neither said nor did anything; the
//   person's next message resumes it. A failed turn is not followed by another.
// - It waits while a session the conversation started owes it a report, whose turn continues it.
//
// Its messages carry its `id`. One still queued is taken back once its goal is cleared, replaced or paused, and
// `goal_met` meets only a goal that goes on and whose message the model has had.
//
// Its turns run as any message's do, with the profile's fallbacks when a model is out of usage.

/** Goal turns in a row that do nothing before the goal pauses, as for a session (`idleGoalTurnLimit`). */
const IDLE_TURNS = 3;

/** How often a goal that waits for a session's report looks whether it is still owed one. */
const WAIT_MS = 30_000;

export type GoalPause = "stopped" | "idle";

export type Goal = {
  /** What its messages carry (`goalOfMessage`). */
  id: string;
  text: string;
  /** Why it does not go on until the person writes. */
  pause?: GoalPause;
  /** Goal turns in a row that did nothing. */
  idle: number;
  /** The task that waits for a session's report. */
  wait?: number;
};

const GOAL_DOC = "channel.goal";

/**
 * A conversation's goal, in the channel's own tables: it outlives a restart and compaction and moves with
 * the channel. A thread starts without its parent's.
 */
export const GoalDoc = defineDoc<{ goal?: Goal }>({
  kind: GOAL_DOC,
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  checkpointWhen: () => true,
  initial: () => ({}),
});

/** `at`: epoch milliseconds. */
export type GoalNotice = { at: number } & ({ event: "met"; goal: string; evidence: string } | { event: "paused" });

/** What the chat says about its goal where it happened. The model never sees it. */
export const GoalEntry = defineEntry<GoalNotice>("channel.goal");

/** An entry's notice, in the words a session's notice has (`SessionHost.goalMet`, `idleGoalText`). */
export function goalNotice(entry: EntryRecord): { met: boolean; text: string; at: number } | undefined {
  if (!GoalEntry.is(entry)) return undefined;
  const notice = entry.data;
  return notice.event === "met"
    ? { met: true, text: `Goal met: ${notice.goal}${notice.evidence ? `\n\n${notice.evidence}` : ""}`, at: notice.at }
    : {
        met: false,
        text: "Stopped working toward the goal: the last three turns did nothing. Send a message to resume.",
        at: notice.at,
      };
}

const MET = "When it is met, call `goal_met` with a short account of what shows it is met.";
const START = `[Woven Matter: the user set the goal below. Work toward it until it is met. ${MET} Until then, each time you stop you will be asked to continue.]\n\n`;

const CONTINUE = "[Woven Matter: continue working toward the goal below.";

/** What the chat and the library show for a turn the goal sent, as sessions save theirs (`Goals.continuedText`). */
const CONTINUED_TEXT = "Continue toward the goal.";

/** What a message of a goal shows: the goal as the person wrote it, or that it goes on. */
export function stripGoalNote(text: string): string {
  if (text.startsWith(CONTINUE)) return CONTINUED_TEXT;
  return text.startsWith(START) ? text.slice(START.length) : text;
}

/** The person's message that starts a turn toward the goal. */
const startDraft = (goal: Goal, whenBusy: "reject" | "followUp"): InputSubmissionDraft => ({
  type: "input",
  content: START + goal.text,
  whenBusy,
  entry: { kind: "channel.input", data: { round: 0, goal: goal.id } },
});

/** Who sends the goal's own turns, and says what became of it. */
export const GOAL_SENDER = { name: "Goal", source: "goal" } as const;

/** The goal's own next turn, saved as from the goal (`ItemSource.goal`). */
const continueDraft = (goal: Goal, whenBusy: "reject" | "followUp"): InputSubmissionDraft => ({
  type: "input",
  content: `${CONTINUE} ${MET}]\n\n${goal.text}`,
  whenBusy,
  entry: { kind: "channel.input", data: { round: 0, from: GOAL_SENDER, goal: goal.id } },
});

/** Whether the goal itself sent this message. */
export function goalSent(entry: EntryRecord): boolean {
  if (entry.kind !== "channel.input") return false;
  return (entry.data as { from?: { source?: unknown } } | undefined)?.from?.source === "goal";
}

/** The goal a message, sent or still queued, asks the model to work toward. */
function goalOfMessage(entry: { readonly kind: string; readonly data?: unknown } | undefined): string | undefined {
  if (entry?.kind !== "channel.input") return undefined;
  return (entry.data as { goal?: string } | undefined)?.goal;
}

export type GoalOptions = {
  /** A session the conversation started still owes it a report. One that is gone owes none. */
  readonly awaitsReport: (conversationId: number) => Promise<boolean>;
  readonly waitMs?: number;
};

type Reader = Pick<TaskRuntime<never, never, never, object>, "entries">;

/** The messages a run answers, and whether it said or did anything. */
async function turnOf(api: Reader, first: number, last: number | undefined, context: Context) {
  const messages: EntryRecord[] = [];
  let acted = false;
  let cursor: Parameters<Reader["entries"]>[2];
  do {
    const page = await api.entries(
      { minEntryId: toEntryId(first), ...(last === undefined ? {} : { maxEntryId: toEntryId(last) }), order: "ascending" },
      200,
      cursor,
      context,
    );
    for (const entry of page.items) {
      // Not every user message is one: a compaction's summary is not.
      if (entry.kind === "channel.input") messages.push(entry);
      acted ||= (entry.model ?? []).some(
        (message) =>
          message.role === "assistant" &&
          message.content.some((block) => block.type === "toolCall" || (block.type === "text" && block.text.trim() !== "")),
      );
    }
    cursor = page.next;
  } while (cursor !== undefined);
  return { messages, acted };
}

/** Whether the model has had a message of this goal. */
async function wasTold(tx: Tx, id: ConversationId, goal: Goal): Promise<boolean> {
  let cursor: Parameters<Tx["scanEntries"]>[2];
  do {
    // The newest first: a goal's messages are never far back.
    const page = await tx.scanEntries({ conversationId: id, order: "descending" }, 200, cursor);
    if (page.items.some((entry) => goalOfMessage(entry) === goal.id)) return true;
    cursor = page.next;
  } while (cursor !== undefined);
  return false;
}

/** Takes back the queued messages of every goal but `current`. After what the same commit sends: that reads first. */
async function takeBack(tx: Tx, id: ConversationId, current?: Goal): Promise<void> {
  const { items } = await tx.doc(InboxDoc, id);
  for (let index = items.length - 1; index >= 0; index -= 1) {
    const item = items[index];
    if (!item || item.mode === "write") continue;
    const goal = goalOfMessage(item.entry);
    if (goal === undefined || goal === current?.id) continue;
    tx.settleSubmission(item.id, { status: "unanswered", reason: "aborted" });
    items.splice(index, 1);
  }
}

/** Goal turns run as many as it takes; the ones that do nothing in a row pause it, and the chat says so. */
async function pauseIdle(tx: Tx, id: ConversationId, goal: Goal): Promise<boolean> {
  if (goal.idle < IDLE_TURNS) return false;
  await pause(tx, id, goal, "idle");
  await tx.appendEntry(GoalEntry, id, { data: { at: Date.now(), event: "paused" } });
  return true;
}

async function pause(tx: Tx, id: ConversationId, goal: Goal, reason: GoalPause): Promise<void> {
  goal.pause = reason;
  goal.idle = 0;
  delete goal.wait;
  await takeBack(tx, id);
}

const DONE = { status: "terminal", outcome: { status: "completed", result: null } } as const;

/** Runs the goals of one channel's conversations. */
export function goalExtension(options: GoalOptions): Extension {
  const waitMs = options.waitMs ?? WAIT_MS;
  // While nobody can say (the server is away), the goal waits and asks again.
  const awaitsReport = (id: number) => options.awaitsReport(id).catch(() => true);

  // Looks again and again whether the goal still has a report to wait for: a session that is gone sends
  // none. In the background, so messages reach the idle conversation meanwhile.
  const WaitForReport = defineTask<null, { phase: "sleep" } | { phase: "look" }, null>({
    name: GOAL_WAIT,
    version: 1,
    initial: () => ({ phase: "sleep" }),
    phases: {
      sleep: (_task, runtime, context) => runtime.sleepUntil(runtime.now() + waitMs, { phase: "look" }, context),
      look: async (_task, runtime, context) => {
        const id = runtime.conversationId;
        const waits = await awaitsReport(id);
        const conversation = await runtime.conversation(id, context);
        await runtime.commit(async (tx) => {
          const { goal } = await tx.doc(GoalDoc, id);
          // Cleared, paused, replaced, or a message came, whose turn decides what is next.
          if (!goal || goal.wait !== runtime.taskId) return DONE;
          if (waits) return { status: "sleeping", until: runtime.now() + waitMs, checkpoint: { phase: "look" } };
          delete goal.wait;
          try {
            await conversation?.admit(tx, continueDraft(goal, "reject"));
          } catch (error) {
            // A turn runs: its end asks what is next.
            if (!(error instanceof ConversationBusy)) throw error;
          }
          return DONE;
        }, context);
      },
    },
    abort: (_task, runtime, context) =>
      runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
  });

  // Runs as each answered turn of a conversation with a goal ends, before the conversation is idle.
  const ContinueGoal = defineTask<{ first: number; last: number }, { phase: "decide" }, null>({
    name: "channel.goal-continue",
    version: 1,
    initial: () => ({ phase: "decide" }),
    phases: {
      decide: async (task, runtime, context) => {
        const id = runtime.conversationId;
        const turn = await turnOf(runtime, task.input.first, task.input.last, context);
        const waits = await awaitsReport(id);
        const conversation = await runtime.conversation(id, context);
        await runtime.commit(async (tx) => {
          const { goal } = await tx.doc(GoalDoc, id);
          if (!goal || goal.pause) return DONE;
          // Only turns the goal itself went on with count, and none of an earlier goal.
          const itsOwn = turn.messages.every((entry) => goalSent(entry) && goalOfMessage(entry) === goal.id);
          goal.idle = itsOwn && turn.messages.length > 0 && !turn.acted ? goal.idle + 1 : 0;
          if (await pauseIdle(tx, id, goal)) return DONE;
          // A message that came meanwhile goes first, and the end of its turn asks again.
          if ((await tx.doc(InboxDoc, id)).items.some((item) => item.mode !== "write")) return DONE;
          if (waits) {
            goal.wait = await tx.createTask(WaitForReport, null, {
              ownership: { kind: "conversation" },
              conversationId: id,
              background: true,
            });
            return DONE;
          }
          await conversation?.admit(tx, continueDraft(goal, "followUp"));
          return DONE;
        }, context);
      },
    },
    abort: (_task, runtime, context) =>
      runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
  });

  return defineExtension({
    name: "channel-goal",
    tasks: [ContinueGoal, WaitForReport],
    hooks: [
      hook(GenerationTask, {
        afterRun: async (run, api, context) => {
          const goal = (await api.snapshot(GoalDoc, api.conversationId, context))?.goal;
          if (!goal || goal.pause) return undefined;
          return { tasks: [hookTask(ContinueGoal, { first: run.first, last: run.last })] };
        },
      }),
    ],
    tools: [
      defineTool({
        name: "goal_met",
        description:
          "Say that this chat's goal is met, with what shows it. The goal is cleared and you are no longer asked to continue toward it. Only call it when the goal truly is met.",
        parameters: Type.Object({ evidence: Type.String({ description: "What shows the goal is met." }) }),
        execute: async (args, api, context) => {
          const met = await api.commit(async (tx) => {
            const state = await tx.doc(GoalDoc, api.conversationId);
            if (!state.goal || state.goal.pause || !(await wasTold(tx, api.conversationId, state.goal))) return false;
            const goal = state.goal.text;
            delete state.goal;
            await tx.appendEntry(GoalEntry, api.conversationId, {
              data: { at: Date.now(), event: "met", goal, evidence: args.evidence.trim() },
            });
            return true;
          }, context);
          return met
            ? { output: [{ type: "text", text: "The goal is cleared." }] }
            : { output: [{ type: "text", text: "You are not working toward a goal now." }], isError: true };
        },
      }),
    ],
  });
}

/** The goal among a conversation's documents, as a watch of it has them. */
export function goalText(docs: Readonly<Record<string, unknown>>): string | undefined {
  return (docs[GOAL_DOC] as { goal?: Goal } | undefined)?.goal?.text;
}

/** The task of a goal that waits for a report. It sleeps nearly always, and is no work under way. */
export const GOAL_WAIT = "channel.goal-wait";

/** A conversation's goal, if it has one. */
export async function goalOf(harness: Harness, conversationId: number, context: Context): Promise<Goal | undefined> {
  return (await harness.snapshot(GoalDoc, toConversationId(conversationId), context))?.goal;
}

/**
 * The person sets a goal, in place of any earlier one, or with undefined clears it. A turn starts toward it
 * at once; one already running is not steered, and goes on toward the goal when it ends. Returns whether
 * one started.
 */
export async function setGoal(conversation: Conversation, text: string | undefined, context: Context): Promise<boolean> {
  const words = text?.trim();
  return conversation.commit(async (tx) => {
    const state = await tx.doc(GoalDoc, conversation.id);
    delete state.goal;
    if (!words) {
      await takeBack(tx, conversation.id);
      return false;
    }
    const goal: Goal = { id: randomUUID(), text: words, idle: 0 };
    state.goal = goal;
    // A turn that has answered may have asked for its next step already.
    const ending = (await tx.doc(LiveDoc, conversation.id)).run?.afterRun !== undefined;
    let started = true;
    try {
      await conversation.admit(tx, startDraft(goal, ending ? "followUp" : "reject"));
    } catch (error) {
      if (!(error instanceof ConversationBusy)) throw error;
      started = false;
    }
    await takeBack(tx, conversation.id, goal);
    return started;
  }, context);
}

/**
 * A message came, in the commit that sends it: its turn decides whether the goal goes on, and nothing waits
 * for a report any more. The person's own words also set a paused goal going again.
 */
export async function messageSent(tx: Tx, conversationId: number, byPerson: boolean): Promise<void> {
  const { goal } = await tx.doc(GoalDoc, toConversationId(conversationId));
  if (!goal) return;
  delete goal.wait;
  if (!byPerson) return;
  delete goal.pause;
  goal.idle = 0;
}

/** Stop: the goal goes on only once the person writes. Before the conversation's work is aborted. */
export async function stopGoal(harness: Harness, conversationId: number, context: Context): Promise<void> {
  const id = toConversationId(conversationId);
  if (!(await goalOf(harness, id, context))) return;
  await harness.commit(async (tx) => {
    const { goal } = await tx.doc(GoalDoc, id);
    if (goal && !goal.pause) await pause(tx, id, goal, "stopped");
  }, context);
}

/**
 * Before a channel leaves the Trash and its interrupted work goes on: its goals are stopped, and a turn only a
 * goal asked for is not taken up again. What the person or anyone else asked for is. Saved once this returns.
 */
export async function stopGoalWork(
  harness: Harness,
  conversationIds: readonly number[],
  context: Context,
  onError: (error: unknown) => void,
): Promise<void> {
  for (const conversationId of conversationIds) {
    const id = toConversationId(conversationId);
    await stopGoal(harness, id, context);
    const conversation = await harness.conversation(id, context);
    const first = (await harness.snapshot(LiveDoc, id, context))?.run?.first;
    if (!conversation || first === undefined) continue;
    const { messages } = await turnOf(conversation, first, undefined, context);
    if (messages.length === 0 || messages.some((entry) => goalOfMessage(entry) === undefined)) continue;
    // Not waited for: a tool slow to stop must not keep the channel closed.
    void conversation.abort(context).catch(onError);
  }
  // Commits are saved in order: after this one, so are the aborts.
  await harness.commit(() => undefined, context);
}
