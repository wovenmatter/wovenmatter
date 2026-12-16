import { readFile } from "node:fs/promises";
import { z } from "zod";
import { ConfigError, type RawSettings, settingsSchema } from "../config.ts";

export function parseSettings(input: unknown, source = "settings"): RawSettings {
  // Channels once chose their own title model; their threads are titled as every chat is now.
  if (input && typeof input === "object" && "titles" in input) {
    const { titles: _titles, ...rest } = input as Record<string, unknown>;
    input = rest;
  }
  const result = settingsSchema.safeParse(input);
  if (!result.success) {
    throw new ConfigError(`invalid ${source}:\n${z.prettifyError(result.error)}`);
  }
  return result.data;
}

/**
 * The settings every machine's channels share, as the library holds them (`channels.settings`): read
 * from the runtime's config at start, then every change is a serialized read-modify-write that
 * `persist` saves in the library before it applies, so concurrent edits (profiles, context windows)
 * never lose each other here. A change made on another machine arrives with `replace`. Without
 * `persist` (tests) the settings live in memory only.
 */
export class SettingsStore {
  #current: RawSettings;
  readonly #persist: ((value: RawSettings) => Promise<void>) | undefined;
  readonly #listeners = new Set<(next: RawSettings, previous: RawSettings) => void | Promise<void>>();
  #queue: Promise<unknown> = Promise.resolve();

  constructor(current: RawSettings, persist?: (value: RawSettings) => Promise<void>) {
    this.#current = current;
    this.#persist = persist;
  }

  static memory(input: unknown = {}): SettingsStore {
    return new SettingsStore(parseSettings(input));
  }

  get current(): RawSettings {
    return this.#current;
  }

  update(change: (current: RawSettings) => RawSettings): Promise<RawSettings> {
    const run = this.#queue.then(async () => {
      const next = parseSettings(change(this.#current));
      await this.#persist?.(next);
      this.#current = next;
      return next;
    });
    this.#queue = run.catch(() => {});
    return run;
  }

  /** Called after a change from another machine, with the settings before it. */
  onReplace(listener: (next: RawSettings, previous: RawSettings) => void | Promise<void>): () => void {
    this.#listeners.add(listener);
    return () => this.#listeners.delete(listener);
  }

  /**
   * The library's value changed (another machine, or this one's own write coming back). Applies
   * it unless it is what this store holds already; returns whether it did.
   */
  replace(input: unknown): Promise<boolean> {
    const run = this.#queue.then(async () => {
      const next = parseSettings(input);
      if (JSON.stringify(next) === JSON.stringify(this.#current)) return false;
      const previous = this.#current;
      this.#current = next;
      for (const listener of this.#listeners) await listener(next, previous);
      return true;
    });
    this.#queue = run.catch(() => {});
    return run;
  }
}

/**
 * The settings a runtime starts with: the library's, else those an earlier release kept on this
 * machine (`settings.json`, and the user's name and account notes from its database), which
 * `carry` says to save in the library once the server is reached. With neither, the defaults,
 * which are not saved until the person changes something.
 */
export async function startingSettings(
  shared: unknown,
  file: string,
  notes: () => Promise<{ userName?: string; accountNotes?: string }>,
): Promise<{ settings: RawSettings; carry: boolean }> {
  if (shared !== undefined && shared !== null) return { settings: parseSettings(shared, "shared settings"), carry: false };
  let saved: unknown;
  try {
    saved = JSON.parse(await readFile(file, "utf8"));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
  const { userName, accountNotes } = await notes();
  const carried = { ...(saved as object | undefined), ...(userName ? { userName } : {}), ...(accountNotes ? { accountNotes } : {}) };
  return { settings: parseSettings(carried, file), carry: saved !== undefined || Boolean(userName || accountNotes) };
}
