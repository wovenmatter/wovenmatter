import { readFile } from "node:fs/promises";
import { isDeepStrictEqual } from "node:util";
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
 * Saves the settings in the library, only while it still holds `replacing` (null: none), and returns
 * what it holds then.
 */
export type PersistSettings = (value: unknown, replacing: unknown) => Promise<unknown>;

/** How many times a change is made again, so settings others never stop changing hold nothing up. */
const ATTEMPTS = 20;

/**
 * The settings every machine's channels share, as the library holds them (`channels.settings`): read
 * from the runtime's config at start, then every change is a serialized read-modify-write that
 * `persist` saves in the library before it applies, so concurrent edits (profiles, context windows)
 * never lose each other. One from another machine that reached the library first stays: the change is
 * made again on top of it. It is told of otherwise with `replace`. Without `persist` (tests) the
 * settings live in memory only.
 */
export class SettingsStore {
  #current: RawSettings;
  /** What the library held when last heard of, as it is written there; null for none. */
  #stored: unknown;
  readonly #persist: PersistSettings | undefined;
  readonly #listeners = new Set<(next: RawSettings, previous: RawSettings) => void | Promise<void>>();
  #queue: Promise<unknown> = Promise.resolve();

  /** `stored`: what the library holds, when `current` was read from it. */
  constructor(current: RawSettings, persist?: PersistSettings, stored: unknown = null) {
    this.#current = current;
    this.#stored = stored ?? null;
    this.#persist = persist;
  }

  static memory(input: unknown = {}): SettingsStore {
    return new SettingsStore(parseSettings(input));
  }

  get current(): RawSettings {
    return this.#current;
  }

  /** `change` is made on the newest settings the library has, so it may be called more than once. */
  update(change: (current: RawSettings) => RawSettings): Promise<RawSettings> {
    const run = this.#queue.then(async () => {
      const previous = this.#current;
      let base = previous;
      for (let attempt = 0; attempt < ATTEMPTS; attempt++) {
        const next = parseSettings(change(base));
        // As it travels, to compare with what comes back.
        const value: unknown = JSON.parse(JSON.stringify(next));
        if (this.#persist && !isDeepStrictEqual(value, this.#stored)) {
          this.#stored = (await this.#persist(value, this.#stored)) ?? null;
          if (!isDeepStrictEqual(value, this.#stored)) {
            base = parseSettings(this.#stored ?? {}, "shared settings");
            continue;
          }
        }
        this.#current = next;
        if (base !== previous) for (const listener of this.#listeners) await listener(next, previous);
        return next;
      }
      throw new Error("The shared settings kept changing. Try again.");
    });
    this.#queue = run.catch(() => {});
    return run;
  }

  /** Called after a change from another machine, also one found by `update`, with the settings before it. */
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
      this.#stored = input ?? null;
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
