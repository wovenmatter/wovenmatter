import {
  DEFAULT_MEMORY_REASONING,
  DEFAULT_REASONING,
  isReasoning,
  type PoolModel,
  PROFILE_ID,
  type Profile,
  type ProfileSet,
  parseModelRef,
  REASONING,
  SPEEDS,
  type Speed,
  STANDARD_SPEED,
} from "./config.ts";

export class ProfileError extends Error {}

/** An edit needs to know which speeds `main` offers, which it cannot wait for. */
class SpeedsUnread extends Error {
  readonly main: string;
  constructor(main: string) {
    super(`the speeds of ${main} are not read yet`);
    this.main = main;
  }
}

const isSpeed = (value: string): value is Speed => (SPEEDS as readonly string[]).includes(value);

/** The most main-model fallbacks a profile may list. */
export const MAX_FALLBACKS = 5;

/** What a client or a channel sends to create or replace a profile. */
export type ProfileInput = {
  readonly id: string;
  readonly name: string;
  /** Omitted or "": no main model yet. */
  readonly main?: string;
  /** The main model's and fallbacks' reasoning level; omitted: unchanged (high for a new profile). */
  readonly reasoning?: string;
  /**
   * The main model's and fallbacks' speed; omitted: unchanged, or Standard when the main model
   * changes to one that doesn't offer it (and for a new profile).
   */
  readonly speed?: string;
  /** Ordered main-model fallbacks for usage limits, at most 5. */
  readonly fallbacks?: readonly string[];
  /** Memory extraction model; omitted, null or "": the active main model. */
  readonly memoryModel?: string | null;
  /** Memory extraction's reasoning level; omitted: unchanged (medium for a new profile). */
  readonly memoryReasoning?: string;
  /** Model preferences: free text for choosing subagent models. */
  readonly guidance?: string;
  /** Additional subagent models with optional notes. */
  readonly pool?: readonly { model: string; useFor?: string }[];
};

/** What `ProfileStore` persists: the new set, and the set it replaces (only the change is written). */
export type ProfileWrite = ProfileSet & { readonly previous?: ProfileSet };

export type ProfileStoreOptions = {
  /** Writes the profiles to the shared settings; omitted (tests): memory only. */
  readonly persist?: (set: ProfileWrite) => Promise<void>;
  /** Throws for a model this server does not know (Settings' model check). */
  readonly checkModel?: (ref: string) => void;
  /** The speeds a model offers on this machine's sign-in; omitted: Standard alone. */
  readonly speeds?: (ref: string) => Promise<readonly Speed[]>;
};

/**
 * The live model profiles. Changes apply without a restart: they are written to the shared settings
 * and listeners re-apply the main model to the
 * affected channels, which takes effect from their next request.
 */
export class ProfileStore {
  #set: ProfileSet;
  readonly #options: ProfileStoreOptions;
  readonly #listeners = new Set<(previous: ProfileSet) => void | Promise<void>>();
  #queue: Promise<unknown> = Promise.resolve();
  /** This machine's edits, in the order they were asked for. */
  #edits: Promise<unknown> = Promise.resolve();

  constructor(set: ProfileSet, options: ProfileStoreOptions = {}) {
    this.#set = set;
    this.#options = options;
  }

  get defaultId(): string {
    return this.#set.defaultId;
  }

  list(): readonly Profile[] {
    return this.#set.profiles;
  }

  snapshot(): ProfileSet {
    return this.#set;
  }

  get(id: string): Profile | undefined {
    return this.#set.profiles.find((profile) => profile.id === id);
  }

  /** The profile a channel runs: its assigned one, or the default (also for a missing id). */
  resolve(id: string | undefined): Profile {
    const found = (id ? this.get(id) : undefined) ?? this.get(this.#set.defaultId);
    if (!found) throw new ProfileError("no default profile");
    return found;
  }

  /** Called after every change with the set before it. */
  onChange(listener: (previous: ProfileSet) => void | Promise<void>): () => void {
    this.#listeners.add(listener);
    return () => this.#listeners.delete(listener);
  }

  /** Create (`create: true`, the id must be new) or replace a profile. */
  save(input: ProfileInput, options: { readonly create?: boolean } = {}): Promise<Profile> {
    return this.#edit((set, offered) => {
      const current = set.profiles.find((entry) => entry.id === input.id.trim());
      const profile = this.#withSpeed(this.#validate(input, current), input.speed, current, offered);
      const exists = current !== undefined;
      if (options.create && exists)
        throw new ProfileError(`profile "${profile.id}" already exists`);
      if (!options.create && !exists) throw new ProfileError(`no profile "${profile.id}"`);
      const profiles = exists
        ? set.profiles.map((entry) => (entry.id === profile.id ? profile : entry))
        : [...set.profiles, profile];
      return { next: { ...set, profiles }, result: profile };
    });
  }

  /**
   * Make `model` the default profile's main model, and no longer one of its fallbacks: onboarding's
   * pick, applied to the default profile as it is when the change runs.
   */
  setDefaultMain(model: string): Promise<Profile> {
    return this.#edit((set, offered) => {
      const current = set.profiles.find((entry) => entry.id === set.defaultId);
      if (!current) throw new ProfileError(`no profile "${set.defaultId}"`);
      // Only the pick is checked: the rest was checked when saved, and a model that has left a
      // catalog since must not block the one that replaces it.
      this.#checkModel(model);
      const { fallbacks: _, ...rest } = current;
      const fallbacks = (current.fallbacks ?? []).filter((ref) => ref !== model);
      const picked: Profile = { ...rest, main: model, ...(fallbacks.length ? { fallbacks } : {}) };
      const profile = this.#withSpeed(picked, undefined, current, offered);
      const profiles = set.profiles.map((entry) => (entry.id === profile.id ? profile : entry));
      return { next: { ...set, profiles }, result: profile };
    });
  }

  /** Delete a profile. The default cannot be deleted; channels on it fall back to the default. */
  remove(id: string): Promise<void> {
    return this.#edit((set) => {
      if (id === set.defaultId) throw new ProfileError("the default profile cannot be deleted");
      if (!set.profiles.some((entry) => entry.id === id))
        throw new ProfileError(`no profile "${id}"`);
      return {
        next: { ...set, profiles: set.profiles.filter((entry) => entry.id !== id) },
        result: undefined,
      };
    });
  }

  setDefault(id: string): Promise<void> {
    return this.#edit((set) => {
      if (!set.profiles.some((entry) => entry.id === id))
        throw new ProfileError(`no profile "${id}"`);
      return { next: { ...set, defaultId: id }, result: undefined };
    });
  }

  #checkModel(ref: string): void {
    try {
      parseModelRef(ref);
    } catch {
      throw new ProfileError(`invalid model "${ref}": expected provider/model-id`);
    }
    this.#options.checkModel?.(ref);
  }

  /**
   * `profile` at the speed `asked` for, else the one it had. As in chats, a speed carries over to a
   * new main model that offers it, and goes back to Standard on one that doesn't.
   */
  #withSpeed(
    profile: Profile,
    asked: string | undefined,
    current: Profile | undefined,
    offered: readonly Speed[] | undefined,
  ): Profile {
    const { speed: _, ...rest } = profile;
    if (asked !== undefined && !isSpeed(asked)) {
      throw new ProfileError(`unknown speed "${asked}": ${SPEEDS.join(", ")}`);
    }
    let speed: Speed = asked ?? current?.speed ?? STANDARD_SPEED;
    if (asked === undefined && speed !== STANDARD_SPEED && rest.main !== current?.main) {
      if (rest.main && !offered) throw new SpeedsUnread(rest.main);
      if (!offered?.includes(speed)) speed = STANDARD_SPEED;
    }
    return speed === STANDARD_SPEED ? rest : { ...rest, speed };
  }

  #validate(input: ProfileInput, current: Profile | undefined): Profile {
    const id = input.id.trim();
    if (!PROFILE_ID.test(id)) {
      throw new ProfileError(
        `invalid profile id "${id}": lowercase letters, digits, - and _ (max 40)`,
      );
    }
    const name = input.name.trim();
    if (!name || name.length > 80) throw new ProfileError("profile name is required (max 80)");
    const check = (ref: string) => this.#checkModel(ref);
    const main = input.main?.trim() || undefined;
    if (main) check(main);
    const reasoning = input.reasoning ?? current?.reasoning ?? DEFAULT_REASONING;
    if (!isReasoning(reasoning)) {
      throw new ProfileError(`unknown reasoning level "${reasoning}": ${REASONING.join(", ")}`);
    }
    const fallbacks: string[] = [];
    for (const ref of input.fallbacks ?? []) {
      if (!main) throw new ProfileError("choose a main model before adding fallbacks");
      check(ref);
      if (ref === main) throw new ProfileError(`${ref} is the main model, not a fallback`);
      if (fallbacks.includes(ref)) throw new ProfileError(`fallbacks list ${ref} twice`);
      fallbacks.push(ref);
    }
    if (fallbacks.length > MAX_FALLBACKS) {
      throw new ProfileError(`at most ${MAX_FALLBACKS} fallback models`);
    }
    const pool: PoolModel[] = [];
    for (const entry of input.pool ?? []) {
      check(entry.model);
      if (pool.some((existing) => existing.model === entry.model)) {
        throw new ProfileError(`pool lists ${entry.model} twice`);
      }
      pool.push({ model: entry.model, useFor: (entry.useFor ?? "").trim().slice(0, 500) });
    }
    const memoryModel = input.memoryModel?.trim() || undefined;
    if (memoryModel) check(memoryModel);
    const memoryReasoning =
      input.memoryReasoning ?? current?.memoryReasoning ?? DEFAULT_MEMORY_REASONING;
    if (!isReasoning(memoryReasoning)) {
      throw new ProfileError(
        `unknown memory extraction reasoning level "${memoryReasoning}": ${REASONING.join(", ")}`,
      );
    }
    const guidance = input.guidance?.trim();
    if (guidance && guidance.length > 4000)
      throw new ProfileError("model preferences are too long (max 4000)");
    return {
      id,
      name,
      ...(main ? { main } : {}),
      reasoning,
      ...(fallbacks.length ? { fallbacks } : {}),
      ...(memoryModel ? { memoryModel } : {}),
      memoryReasoning,
      ...(guidance ? { guidance } : {}),
      pool,
    };
  }

  /** The shared settings changed on another machine: take its profiles, without writing them back. */
  replace(set: ProfileSet): Promise<void> {
    return this.#change(() => ({ next: set, result: undefined }), false);
  }

  /**
   * One edit made here, after those asked for before it. When it needs a model's speeds they are read
   * outside the change, which then runs again on the profiles as they are by then: another machine's
   * edit may have arrived meanwhile.
   */
  #edit<T>(
    compute: (set: ProfileSet, offered?: readonly Speed[]) => { next: ProfileSet; result: T },
  ): Promise<T> {
    const run = this.#edits.then(async () => {
      try {
        return await this.#change((set) => compute(set));
      } catch (error) {
        if (!(error instanceof SpeedsUnread)) throw error;
        const offered = (await this.#options.speeds?.(error.main)) ?? [];
        return this.#change((set) => compute(set, offered));
      }
    });
    this.#edits = run.catch(() => {});
    return run;
  }

  /** Serialize changes: compute, persist, swap, notify. */
  #change<T>(compute: (set: ProfileSet) => { next: ProfileSet; result: T }, persist = true): Promise<T> {
    const run = this.#queue.then(async () => {
      const previous = this.#set;
      const { next, result } = compute(previous);
      if (persist) await this.#options.persist?.({ ...next, previous });
      this.#set = next;
      for (const listener of this.#listeners) await listener(previous);
      return result;
    });
    this.#queue = run.catch(() => {});
    return run;
  }
}

/** A profile as tools and clients see it. `main` is "" until a main model is chosen. */
export function describeProfile(profile: Profile, defaultId: string) {
  return {
    id: profile.id,
    name: profile.name,
    main: profile.main ?? "",
    reasoning: profile.reasoning,
    ...(profile.speed ? { speed: profile.speed } : {}),
    ...(profile.fallbacks?.length ? { fallbacks: [...profile.fallbacks] } : {}),
    ...(profile.memoryModel ? { memoryModel: profile.memoryModel } : {}),
    memoryReasoning: profile.memoryReasoning,
    ...(profile.guidance ? { guidance: profile.guidance } : {}),
    pool: profile.pool.map((entry) => ({ model: entry.model, useFor: entry.useFor })),
    ...(profile.id === defaultId ? { default: true } : {}),
  };
}
