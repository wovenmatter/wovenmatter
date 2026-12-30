import type { Api, AssistantMessage, Model, Models } from "@earendil-works/pi-ai";
import { ROOT_CONVERSATION_ID } from "@earendil-works/pi-durable";
import type { ChannelManager } from "./channels.ts";
import { DEFAULT_MEMORY_REASONING, parseModelRef } from "./config.ts";
import { type CronSchedule, parseCron, zonedParts } from "./cron.ts";
import { displayEntry } from "./transcript.ts";
import { replyUsage } from "./usage.ts";

/** Facts kept per channel; the oldest are dropped beyond this. */
export const MAX_FACTS = 200;
/** New facts taken from one extraction. */
const MAX_NEW_FACTS = 20;
const MAX_FACT_CHARS = 300;
/** Transcript sent per extraction; older new messages beyond it are skipped (newest kept). */
const MAX_TRANSCRIPT_CHARS = 60_000;
const MAX_MESSAGE_CHARS = 4_000;

/**
 * The channel's memory as its prompt section. It changes only when an extraction adds facts or the
 * user edits them, so the system prompt stays cacheable in between.
 */
export function memorySection(facts: readonly string[]): string | undefined {
  if (facts.length === 0) return undefined;
  return [
    "What you remember from earlier conversations with the user (durable facts and preferences):",
    ...facts.map((fact) => `- ${fact}`),
  ].join("\n");
}

/** The request sent to the extraction model. */
export function extractionPrompt(existing: readonly string[], transcript: string): string {
  return `You maintain the long-term memory of a personal assistant. From the conversation below, extract durable facts about the user: preferences, projects, people, decisions and standing instructions that will still matter in future conversations.
Skip small talk, one-off requests, anything already in memory and any secret (passwords, keys, tokens).
Reply with one short, self-contained fact per line, each starting with "- ". Reply NONE if there is nothing new.

Memory so far:
${existing.length ? existing.map((fact) => `- ${fact}`).join("\n") : "(empty)"}

Conversation:
${transcript}`;
}

/** The facts in a reply: bullet lines, trimmed and capped. */
export function parseFacts(reply: string): string[] {
  const facts: string[] = [];
  for (const line of reply.split(/\r?\n/)) {
    const match = /^\s*(?:[-*•]|\d+[.)])\s+(.+)$/.exec(line);
    const fact = match?.[1]?.trim().replace(/\s+/g, " ");
    if (!fact || /^none\.?$/i.test(fact)) continue;
    facts.push(fact.length > MAX_FACT_CHARS ? `${fact.slice(0, MAX_FACT_CHARS - 1)}…` : fact);
  }
  return facts;
}

const normalize = (fact: string) =>
  fact
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .trim();

/**
 * `existing` plus the facts of `found` it doesn't already have (case and punctuation ignored),
 * capped at `MAX_FACTS` (oldest dropped), and how many were added.
 */
export function mergeFacts(
  existing: readonly string[],
  found: readonly string[],
): { facts: string[]; added: number } {
  const seen = new Set(existing.map(normalize));
  const added: string[] = [];
  for (const fact of found) {
    const key = normalize(fact);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    added.push(fact);
    if (added.length >= MAX_NEW_FACTS) break;
  }
  return { facts: [...existing, ...added].slice(-MAX_FACTS), added: added.length };
}

/** The longest fact the user can save (extracted facts are shorter). */
export const MAX_EDITED_FACT_CHARS = 1000;

/** A user's change to a channel's memory (Settings → Channels → Memory). Facts are named by their text. */
export type MemoryEdit =
  | { readonly kind: "add"; readonly text: string }
  | { readonly kind: "update"; readonly fact: string; readonly text: string }
  | { readonly kind: "delete"; readonly fact: string };

/** A memory edit that can't apply: an empty, too long or duplicate fact, or one that is gone. */
export class MemoryEditError extends Error {
  override name = "MemoryEditError";
}

/**
 * `facts` with one user edit applied. Text is trimmed onto one line; a fact already in memory
 * (case and punctuation ignored) is refused, as is adding to a full memory. An updated fact keeps
 * its place; an added one goes last, like an extracted one.
 */
export function editFacts(facts: readonly string[], edit: MemoryEdit): string[] {
  const at = edit.kind === "add" ? -1 : facts.indexOf(edit.fact);
  if (edit.kind !== "add" && at < 0) {
    throw new MemoryEditError("that fact is no longer in this channel's memory; reload and try again");
  }
  if (edit.kind === "delete") return facts.filter((_, index) => index !== at);
  const text = edit.text.trim().replace(/\s+/g, " ");
  if (!normalize(text)) throw new MemoryEditError("a fact needs some text");
  if (text.length > MAX_EDITED_FACT_CHARS) {
    throw new MemoryEditError(`a fact is at most ${MAX_EDITED_FACT_CHARS} characters`);
  }
  if (facts.some((fact, index) => index !== at && normalize(fact) === normalize(text))) {
    throw new MemoryEditError("that fact is already in memory");
  }
  if (edit.kind === "update") return facts.map((fact, index) => (index === at ? text : fact));
  if (facts.length >= MAX_FACTS) {
    throw new MemoryEditError(`memory is full (${MAX_FACTS} facts); delete one first`);
  }
  return [...facts, text];
}

export type MemoryExtractorOptions = {
  readonly manager: ChannelManager;
  /** Models for extraction requests (the app's credential-backed models). */
  readonly models: Models | (() => Models);
  /** `[extraction] schedule`; omitted: idle extraction only. */
  readonly schedule?: string;
  /** `[extraction] timezone` the schedule is read in. */
  readonly timeZone?: string;
  /** A channel idle this long after new messages is extracted; 0: never on idle. */
  readonly idleMs: number;
  /** An extraction added facts to this channel's memory. */
  readonly onChanged?: (channelId: string) => void;
  readonly log?: (message: string) => void;
  readonly now?: () => number;
  readonly timeoutMs?: number;
};

const replyText = (message: AssistantMessage) =>
  message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("");

/**
 * Scheduled memory extraction. Each tick (a minute) queues every channel when the cron schedule fires,
 * and any channel idle `idleMs` since its newest unprocessed message. Queued channels run one at a time:
 * new user and assistant messages since the channel's checkpoint go to its profile's memory extraction
 * model (else its active main model, quietly trying that next on failure), and new facts are appended to its memory with
 * the checkpoint in one transaction, merged into the memory as it is then (so the user's edits
 * made meanwhile stay). Nothing touches the channels' conversations, so user turns never wait.
 */
export class MemoryExtractor {
  readonly #options: MemoryExtractorOptions;
  readonly #schedule: CronSchedule | undefined;
  readonly #queue = new Set<string>();
  /** Per channel: the newest entry id seen and since when (idle detection). */
  readonly #seen = new Map<string, { id: number; since: number }>();
  readonly #failedAt = new Map<string, number>();
  readonly #abort = new AbortController();
  #lastMinute: string | undefined;
  #worker: Promise<void> | undefined;
  #timer: ReturnType<typeof setInterval> | undefined;

  constructor(options: MemoryExtractorOptions) {
    this.#options = options;
    this.#schedule = options.schedule ? parseCron(options.schedule) : undefined;
  }

  /** Tick every `intervalMs` (a minute) until `close()`. */
  start(intervalMs = 60_000): void {
    if (this.#timer) return;
    let ticking = false;
    this.#timer = setInterval(() => {
      if (ticking) return;
      ticking = true;
      this.tick()
        .catch((error: unknown) => this.#log(`memory: ${String(error)}`))
        .finally(() => {
          ticking = false;
        });
    }, intervalMs);
    this.#timer.unref?.();
  }

  #now(): number {
    return this.#options.now?.() ?? Date.now();
  }

  #log(message: string): void {
    this.#options.log?.(message);
  }

  /** Queue the channels that are due: all of them when the schedule fires, plus idle ones. */
  async tick(): Promise<void> {
    if (this.#abort.signal.aborted) return;
    const now = this.#now();
    const { manager } = this.#options;
    const channels = await manager.list();
    const timeZone = this.#options.timeZone ?? "UTC";
    const minute = zonedParts(now, timeZone).join(":");
    if (this.#schedule?.matches(now, timeZone) && this.#lastMinute !== minute) {
      this.#lastMinute = minute;
      for (const channel of channels) this.request(channel.id);
    }
    const idleMs = this.#options.idleMs;
    if (idleMs <= 0) return;
    for (const record of channels) {
      const channel = await manager.get(record.id).catch(() => undefined);
      if (!channel) continue;
      const latest = await channel.latestEntryId();
      const seen = this.#seen.get(record.id);
      if (seen?.id !== latest) this.#seen.set(record.id, { id: latest, since: now });
      const since = Math.max(
        this.#seen.get(record.id)?.since ?? now,
        this.#failedAt.get(record.id) ?? 0,
      );
      if (now - since < idleMs) continue;
      const { checkpoint } = await manager.registry.memory(record.id);
      if (latest > checkpoint) this.request(record.id);
    }
  }

  /** Queue one channel's extraction (deduplicated; one runs at a time). */
  request(channelId: string): void {
    if (this.#abort.signal.aborted) return;
    this.#queue.add(channelId);
    this.#worker ??= this.#drain();
  }

  async #drain(): Promise<void> {
    try {
      // A Set iterates entries added while it runs, so later requests join this loop.
      for (const channelId of this.#queue) {
        this.#queue.delete(channelId);
        if (this.#abort.signal.aborted) return;
        try {
          const added = await this.extract(channelId);
          this.#failedAt.delete(channelId);
          if (added) this.#log(`memory: channel ${channelId}: ${added} new fact(s)`);
        } catch (error) {
          this.#failedAt.set(channelId, this.#now());
          if (!this.#abort.signal.aborted) {
            this.#log(`memory: channel ${channelId}: ${error instanceof Error ? error.message : error}`);
          }
        }
      }
    } finally {
      this.#worker = undefined;
    }
  }

  /**
   * Extract one channel now: returns how many facts were added. Without new messages nothing is sent;
   * without new chat text only the checkpoint moves. A model failure leaves the checkpoint as is.
   */
  async extract(channelId: string): Promise<number> {
    const { manager } = this.#options;
    const channel = await manager.get(channelId);
    const memory = await manager.registry.memory(channelId);
    let checkpoint = memory.checkpoint;
    const lines: { id: number; text: string }[] = [];
    for (const { conversationId } of await channel.memoryConversations()) {
      for await (const entry of channel.ownEntries(conversationId, memory.checkpoint)) {
        checkpoint = Math.max(checkpoint, entry.id);
        // A timer's words are the channel's own to itself, not the user's.
        if (entry.kind === "channel.input" && (entry.data as { from?: { source?: unknown } } | undefined)?.from?.source) continue;
        const shown = displayEntry(entry);
        const text = shown?.text.trim();
        if (!shown || !text) continue;
        const clipped =
          text.length > MAX_MESSAGE_CHARS ? `${text.slice(0, MAX_MESSAGE_CHARS)}…` : text;
        lines.push({ id: entry.id, text: `${shown.role}: ${clipped}` });
      }
    }
    if (checkpoint === memory.checkpoint) return 0;
    // Saves merge into the memory as it is then: the user may have edited it meanwhile.
    if (lines.length === 0) {
      await manager.registry.updateMemory(channelId, (current) => ({
        facts: current.facts,
        checkpoint,
      }));
      return 0;
    }
    lines.sort((a, b) => a.id - b.id);
    const kept: string[] = [];
    let size = 0;
    for (const line of lines.reverse()) {
      if (size + line.text.length > MAX_TRANSCRIPT_CHARS && kept.length) break;
      kept.unshift(line.text);
      size += line.text.length + 1;
    }
    const reply = await this.#ask(channelId, extractionPrompt(memory.facts, kept.join("\n")));
    const found = parseFacts(reply);
    let added = 0;
    await manager.registry.updateMemory(channelId, (current) => {
      const merged = mergeFacts(current.facts, found);
      added = merged.added;
      return { facts: merged.facts, checkpoint };
    });
    if (added) this.#options.onChanged?.(channelId);
    return added;
  }

  /** The reply of the first memory extraction model that answers. */
  async #ask(channelId: string, prompt: string): Promise<string> {
    const source = this.#options.models;
    const models = typeof source === "function" ? source() : source;
    const candidates = this.#options.manager.memoryModels(channelId);
    if (candidates.length === 0) throw new Error("no model available for memory extraction");
    // The profile's level, on whichever model extracts.
    const reasoning =
      this.#options.manager.profileOf(channelId)?.memoryReasoning ?? DEFAULT_MEMORY_REASONING;
    let failure: unknown;
    for (const ref of candidates) {
      const { provider, modelId } = parseModelRef(ref);
      const model: Model<Api> | undefined = models.getModel(provider, modelId);
      if (!model) {
        failure = new Error(`unknown model ${ref}`);
        continue;
      }
      const timeout = AbortSignal.timeout(this.#options.timeoutMs ?? 120_000);
      try {
        const reply = await models
          .streamSimple(
            model,
            { messages: [{ role: "user", content: prompt, timestamp: Date.now() }] },
            {
              reasoning,
              signal: AbortSignal.any([this.#abort.signal, timeout]),
            },
          )
          .result();
        // The channel's own extraction: saved with its main conversation. A failed save does not fail it.
        await this.#options.manager.registry
          .recordUsage(channelId, ROOT_CONVERSATION_ID as unknown as number, "memory", replyUsage(reply))
          .catch(() => {});
        if (reply.stopReason === "error" || reply.stopReason === "aborted") {
          throw new Error(reply.errorMessage ?? `request ${reply.stopReason}`);
        }
        return replyText(reply);
      } catch (error) {
        failure = new Error(`${ref}: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
    throw failure;
  }

  get busy(): boolean { return !!this.#worker; }

  /** Resolves once the queue is empty (tests, shutdown). */
  async idle(): Promise<void> {
    while (this.#worker) await this.#worker;
  }

  async close(): Promise<void> {
    clearInterval(this.#timer);
    this.#timer = undefined;
    this.#abort.abort();
    this.#queue.clear();
    await this.idle();
  }
}
