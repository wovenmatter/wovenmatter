import type { Observation, TaskGraph } from "@earendil-works/pi-durable";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { Channel } from "./channels.ts";
import type { ChannelRun } from "./protocol.ts";

type Watched = {
  readonly channel: Channel;
  observation?: Observation<TaskGraph>;
  /** Conversations with a live foreground turn, as the graph last said. */
  busy: string;
  run: ChannelRun;
  /** One look at a time, in order. */
  looking: Promise<void>;
};

const idle = (channelId: string): ChannelRun => ({ channelId, main: false, threads: [] });
const same = (a: ChannelRun, b: ChannelRun) =>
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
 * Which of each channel's own chats have a turn running: its main chat and its threads. Follows each channel's task graph and
 * tells `notify` only when a channel's chats change, to none as well.
 */
export class ChannelRuns {
  readonly #notify: (run: ChannelRun) => void;
  readonly #log: (message: string) => void;
  readonly #channels = new Map<string, Watched>();

  constructor(options: { notify: (run: ChannelRun) => void; log?: (message: string) => void }) {
    this.#notify = options.notify;
    this.#log = options.log ?? (() => {});
  }

  /** Follow a channel's task graph (again, for a reopened channel). */
  async attach(channel: Channel): Promise<void> {
    this.forget(channel.id);
    const watched: Watched = { channel, busy: "", run: idle(channel.id), looking: Promise.resolve() };
    this.#channels.set(channel.id, watched);
    // Calls can come before the observation resolves; theirs is newer than its value.
    let advanced = false;
    try {
      const observation = await channel.harness.observeTaskGraph(
        {
          advance: (call) => {
            if (call.kind !== "value") return;
            advanced = true;
            this.#graph(watched, call.value);
          },
          end: () => {
            if (this.#channels.get(channel.id) === watched) this.forget(channel.id);
          },
        },
        BACKGROUND_CONTEXT,
      );
      if (this.#channels.get(channel.id) !== watched) return observation.detach();
      watched.observation = observation;
      if (!advanced) this.#graph(watched, observation.value);
    } catch (error) {
      if (this.#channels.get(channel.id) === watched) this.#channels.delete(channel.id);
      this.#log(`channel ${channel.id}: running chats not followed: ${String(error)}`);
    }
  }

  /** A channel's threads changed: a turn may have started in one before it was listed. */
  threadsChanged(channelId: string): void {
    const watched = this.#channels.get(channelId);
    if (watched) this.#look(watched);
  }

  /** The channel was deleted, purged or closed; a run it had ends here. */
  forget(channelId: string): void {
    const watched = this.#channels.get(channelId);
    if (!watched) return;
    this.#channels.delete(channelId);
    watched.observation?.detach();
    if (watched.run.main || watched.run.threads.length) this.#notify(idle(channelId));
  }

  /** Only the channels with something running. */
  list(): ChannelRun[] {
    return [...this.#channels.values()]
      .map((watched) => watched.run)
      .filter((run) => run.main || run.threads.length);
  }

  close(): void {
    for (const watched of this.#channels.values()) watched.observation?.detach();
    this.#channels.clear();
  }

  #graph(watched: Watched, graph: TaskGraph): void {
    const busy = turns(graph);
    if (busy === watched.busy) return;
    watched.busy = busy;
    this.#look(watched);
  }

  /** Sort the busy conversations into the channel's main chat and threads. */
  #look(watched: Watched): void {
    watched.looking = watched.looking.then(async () => {
      if (this.#channels.get(watched.channel.id) !== watched) return;
      const busy = new Set(watched.busy ? watched.busy.split(",").map(Number) : []);
      const run = idle(watched.channel.id);
      if (busy.size) {
        const [main, ...threads] = await watched.channel.conversations();
        run.main = main !== undefined && busy.has(main.conversationId);
        run.threads = threads
          .map((thread) => thread.conversationId)
          .filter((id) => busy.has(id))
          .sort((a, b) => a - b);
      }
      if (this.#channels.get(watched.channel.id) !== watched || same(run, watched.run)) return;
      watched.run = run;
      this.#notify(run);
    }).catch((error: unknown) => this.#log(`channel ${watched.channel.id}: running chats: ${String(error)}`));
  }
}
