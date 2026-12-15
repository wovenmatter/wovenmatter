import type { Observation, TaskGraph } from "@earendil-works/pi-durable";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { Bot } from "./bots.ts";
import type { BotRun } from "./protocol.ts";

type Watched = {
  readonly bot: Bot;
  observation?: Observation<TaskGraph>;
  /** Conversations with a live foreground turn, as the graph last said. */
  busy: string;
  run: BotRun;
  /** One look at a time, in order. */
  looking: Promise<void>;
};

const idle = (botId: string): BotRun => ({ botId, main: false, threads: [] });
const same = (a: BotRun, b: BotRun) =>
  a.main === b.main && a.threads.length === b.threads.length && a.threads.every((id, n) => id === b.threads[n]);

/**
 * Conversations of the graph's turns: live tasks that are neither background work nor owned (subagents),
 * and that can run here (a blocked one waits for a definition and runs nothing).
 */
function turns(graph: TaskGraph): string {
  const ids = new Set<number>();
  for (const task of Object.values(graph.tasks)) {
    if (!task.background && task.owner === undefined && task.blocked === undefined) ids.add(Number(task.conversationId));
  }
  return [...ids].sort((a, b) => a - b).join(",");
}

/**
 * Which of each bot's own chats have a turn running: its main chat and its threads. Forum
 * seats are not its own chats, so their turns never count. Follows each bot's task graph and
 * tells `notify` only when a bot's chats change, to none as well.
 */
export class BotRuns {
  readonly #notify: (run: BotRun) => void;
  readonly #log: (message: string) => void;
  readonly #bots = new Map<string, Watched>();

  constructor(options: { notify: (run: BotRun) => void; log?: (message: string) => void }) {
    this.#notify = options.notify;
    this.#log = options.log ?? (() => {});
  }

  /** Follow a bot's task graph (again, for a reopened bot). */
  async attach(bot: Bot): Promise<void> {
    this.forget(bot.id);
    const watched: Watched = { bot, busy: "", run: idle(bot.id), looking: Promise.resolve() };
    this.#bots.set(bot.id, watched);
    // Calls can come before the observation resolves; theirs is newer than its value.
    let advanced = false;
    try {
      const observation = await bot.harness.observeTaskGraph(
        {
          advance: (call) => {
            if (call.kind !== "value") return;
            advanced = true;
            this.#graph(watched, call.value);
          },
          end: () => {
            if (this.#bots.get(bot.id) === watched) this.forget(bot.id);
          },
        },
        BACKGROUND_CONTEXT,
      );
      if (this.#bots.get(bot.id) !== watched) return observation.detach();
      watched.observation = observation;
      if (!advanced) this.#graph(watched, observation.value);
    } catch (error) {
      if (this.#bots.get(bot.id) === watched) this.#bots.delete(bot.id);
      this.#log(`channel ${bot.id}: running chats not followed: ${String(error)}`);
    }
  }

  /** A bot's threads changed: a turn may have started in one before it was listed. */
  threadsChanged(botId: string): void {
    const watched = this.#bots.get(botId);
    if (watched) this.#look(watched);
  }

  /** The bot was deleted, purged or closed; a run it had ends here. */
  forget(botId: string): void {
    const watched = this.#bots.get(botId);
    if (!watched) return;
    this.#bots.delete(botId);
    watched.observation?.detach();
    if (watched.run.main || watched.run.threads.length) this.#notify(idle(botId));
  }

  /** Only the bots with something running. */
  list(): BotRun[] {
    return [...this.#bots.values()]
      .map((watched) => watched.run)
      .filter((run) => run.main || run.threads.length);
  }

  close(): void {
    for (const watched of this.#bots.values()) watched.observation?.detach();
    this.#bots.clear();
  }

  #graph(watched: Watched, graph: TaskGraph): void {
    const busy = turns(graph);
    if (busy === watched.busy) return;
    watched.busy = busy;
    this.#look(watched);
  }

  /** Sort the busy conversations into the bot's main chat and threads. */
  #look(watched: Watched): void {
    watched.looking = watched.looking.then(async () => {
      if (this.#bots.get(watched.bot.id) !== watched) return;
      const busy = new Set(watched.busy ? watched.busy.split(",").map(Number) : []);
      const run = idle(watched.bot.id);
      if (busy.size) {
        const [main, ...threads] = await watched.bot.conversations();
        run.main = main !== undefined && busy.has(main.conversationId);
        run.threads = threads
          .map((thread) => thread.conversationId)
          .filter((id) => busy.has(id))
          .sort((a, b) => a - b);
      }
      if (this.#bots.get(watched.bot.id) !== watched || same(run, watched.run)) return;
      watched.run = run;
      this.#notify(run);
    }).catch((error: unknown) => this.#log(`channel ${watched.bot.id}: running chats: ${String(error)}`));
  }
}
