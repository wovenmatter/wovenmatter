import { readFile } from "node:fs/promises";
import { dirname, isAbsolute, resolve } from "node:path";
import type { ThinkingLevel } from "@earendil-works/pi-ai";
import { z } from "zod";
import { type Speed, speedNames, standard } from "../../default-agent/src/speed.mjs";
import { isCronExpression } from "./cron.ts";

/** `provider/model-id`, e.g. `openai/gpt-6-sol`. The model id may contain further slashes. */
export type ModelRef = { readonly provider: string; readonly modelId: string };

const MODEL_REF = /^([a-z0-9][a-z0-9._-]*)\/(\S+)$/;

export function parseModelRef(value: string): ModelRef {
  const match = MODEL_REF.exec(value);
  if (!match?.[1] || !match[2]) throw new Error(`invalid model reference: ${value}`);
  return { provider: match[1], modelId: match[2] };
}

function isTimeZone(value: string): boolean {
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: value });
    return true;
  } catch {
    return false;
  }
}

export class ConfigError extends Error {
  override name = "ConfigError";
}

const absolute = z.string().min(1).max(4096).refine(isAbsolute, "must be absolute");

/**
 * The runtime configuration the server writes at each start (`D/channels-runtime/config.json`): the
 * channels folder, the socket it listens on and this machine's Pi Durable. No secrets, tokens or
 * machine identifiers.
 */
export const runtimeConfigSchema = z.strictObject({
  /** The channels folder: everything a channel is, with nothing tied to this machine. */
  dataDir: absolute,
  /**
   * Where each channel gets a folder of its own, named after it: `Channels` in the place Woven
   * Matter makes new projects' folders.
   */
  folders: absolute,
  /** The WebSocket the server connects to (a Unix socket in a private directory). */
  socket: absolute,
  /**
   * This machine's Pi Durable (absolute paths): the channels runtime loads the SDK copy it runs
   * (`pi-durable-sdk.ts`). The server always sends it.
   */
  piDurable: z.strictObject({ bundle: absolute, directory: absolute }).optional(),
  /**
   * The shared settings as the library holds them (`channels.settings`), the same for every machine's
   * channels; absent while the library has none.
   */
  settings: z.unknown().optional(),
  /** Channels a move holds: not opened when the runtime starts. */
  suspended: z.array(z.string().uuid()).default([]),
  /**
   * The Docker socket of the engine earlier releases ran channels' tools in, while it is still
   * there: their files are carried into their folders (`carry.ts`).
   */
  earlierEngine: absolute.optional(),
});

export type RuntimeConfig = z.infer<typeof runtimeConfigSchema> & {
  readonly paths: {
    readonly dataDir: string;
    readonly database: string;
    readonly settings: string;
    /** Where each channel's own folder, its tools' working directory, is made. */
    readonly folders: string;
    /** Claude Code's private directory for API-key requests: this machine's, beside the socket. */
    readonly claude: string;
  };
};

export function validateRuntimeConfig(input: unknown, source = "config"): RuntimeConfig {
  const result = runtimeConfigSchema.safeParse(input);
  if (!result.success) {
    throw new ConfigError(`invalid ${source}:\n${z.prettifyError(result.error)}`);
  }
  const raw = result.data;
  const dataDir = resolve(raw.dataDir);
  return {
    ...raw,
    paths: {
      dataDir,
      database: resolve(dataDir, "channels.sqlite"),
      settings: resolve(dataDir, "settings.json"),
      folders: resolve(raw.folders),
      claude: resolve(dirname(raw.socket), "claude-agent"),
    },
  };
}

export async function loadRuntimeConfig(path: string): Promise<RuntimeConfig> {
  const absolute = resolve(path);
  let text: string;
  try {
    text = await readFile(absolute, "utf8");
  } catch (error) {
    throw new ConfigError(`cannot read config ${absolute}: ${(error as Error).message}`);
  }
  let json: unknown;
  try {
    json = JSON.parse(text);
  } catch (error) {
    throw new ConfigError(`invalid JSON in ${absolute}: ${(error as Error).message}`);
  }
  return validateRuntimeConfig(json, absolute);
}

/**
 * Reasoning levels a profile, memory extraction, a title or a subagent runs at: pi-ai's thinking
 * levels. There is no "off": every channel request reasons. Only pi-ai's type is imported here:
 * `cli.ts` loads this module before it switches to Pi Durable's SDK copy, and packaged channels have
 * no SDK of their own.
 */
export const REASONING = [
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
] as const satisfies readonly ThinkingLevel[];
export type Reasoning = (typeof REASONING)[number];

/** A profile's main-model level until the user picks another. */
export const DEFAULT_REASONING: Reasoning = "high";

export const isReasoning = (value: unknown): value is Reasoning =>
  (REASONING as readonly unknown[]).includes(value);

/** A profile's memory extraction level until the user picks another. */
export const DEFAULT_MEMORY_REASONING: Reasoning = "medium";

export type { Speed };

/** Speeds a profile's main model may run at, slowest first: the ones chats offer. */
export const SPEEDS = Object.keys(speedNames) as [Speed, ...Speed[]];

/** The speed of a profile that names none, and of any model that offers no other. */
export const STANDARD_SPEED = standard;

/** The longest account notes. */
export const ACCOUNT_NOTES_CHARS = 8000;

/** `profiles.<id>` keys. */
export const PROFILE_ID = /^[a-z0-9][a-z0-9_-]{0,39}$/;

const modelRef = z
  .string()
  .regex(MODEL_REF, "expected provider/model-id, e.g. openai/gpt-6-sol")
  .describe("provider/model-id");

/**
 * Settings the runtimes edit live (Settings → Channels in the Woven UI): model profiles, memory
 * extraction, compaction, channel-to-channel limits, what channels call
 * the user and the user's account notes. One value for every machine's channels, kept in the
 * library (`channels.settings`); no secrets. Earlier releases kept it in `<dataDir>/settings.json`.
 */
export const settingsSchema = z.strictObject({
  /** What channels call the user; "" for no name yet. */
  userName: z.string().max(80).default(""),
  /** The user's free-text notes on their plans and spending, which every channel reads. */
  accountNotes: z.string().max(ACCOUNT_NOTES_CHARS).default(""),
  defaultProfile: z.string().regex(PROFILE_ID).default("default"),
  profiles: z
    .record(
      z.string().regex(PROFILE_ID, "profile ids are lowercase letters, digits, - and _"),
      z.strictObject({
        name: z.string().trim().min(1).max(80),
        // Unset until the user picks one: no model is assumed for a provider they may not have.
        main: modelRef.optional(),
        // The main model's and fallbacks' reasoning level.
        reasoning: z.enum(REASONING).default(DEFAULT_REASONING),
        // The main model's and fallbacks' speed, saved only when it is not Standard.
        speed: z.enum(SPEEDS).optional(),
        fallbacks: z.array(modelRef).max(5, "at most 5 fallbacks").default([]),
        memoryModel: modelRef.optional(),
        // Memory extraction's reasoning level, on whichever model extracts.
        memoryReasoning: z.enum(REASONING).default(DEFAULT_MEMORY_REASONING),
        guidance: z.string().max(4000).optional(),
        pool: z
          .array(z.strictObject({ model: modelRef, useFor: z.string().max(500).default("") }))
          .max(50)
          .default([]),
      }),
    )
    .default({
      default: {
        name: "Default",
        reasoning: DEFAULT_REASONING,
        fallbacks: [],
        memoryReasoning: DEFAULT_MEMORY_REASONING,
        pool: [],
      },
    }),
  /** The context window chosen for a model that has a choice; without one, its first. */
  contextWindows: z.record(modelRef, z.number().int().positive()).default({}),
  extraction: z
    .strictObject({
      enabled: z.boolean().default(true),
      schedule: z
        .string()
        .default("0 3 * * *")
        .refine(isCronExpression, "expected a 5-field cron expression"),
      timezone: z.string().default("UTC").refine(isTimeZone, "unknown IANA time zone"),
      idle_minutes: z.number().int().min(0).max(10_080).default(30),
    })
    .prefault({}),
  channel_to_channel: z
    .strictObject({
      max_rounds_per_request: z.number().int().min(1).max(100).default(5),
      max_messages_per_hour_per_pair: z.number().int().min(1).max(10_000).default(30),
    })
    .prefault({}),
  compaction: z
    .strictObject({
      enabled: z.boolean().default(true),
      reserve_tokens: z.number().int().min(0).default(16_384),
      keep_recent_tokens: z.number().int().min(0).default(20_000),
      background_tokens: z.number().int().min(0).default(0),
      native: z.enum(["auto", "off"]).default("auto"),
      models: z
        .record(
          modelRef,
          z.strictObject({
            enabled: z.boolean().optional(),
            reserve_tokens: z.number().int().min(0).optional(),
            keep_recent_tokens: z.number().int().min(0).optional(),
            background_tokens: z.number().int().min(0).optional(),
          }),
        )
        .default({}),
    })
    .prefault({}),
});

export type RawSettings = z.infer<typeof settingsSchema>;


/** One additional model the main model may run subagents on. */
export type PoolModel = {
  readonly model: string;
  /** Optional notes on this model for the main model (`use_for`); "" for none. */
  readonly useFor: string;
};

export type Profile = {
  readonly id: string;
  readonly name: string;
  /** `provider/model-id` of the main chat and every thread; unset until the user picks one. */
  readonly main?: string;
  /** The reasoning level of the main model and its fallbacks (each runs its nearest supported level). */
  readonly reasoning: Reasoning;
  /**
   * The speed the main model, or the fallback in its place, runs at where it offers it; unset:
   * Standard. Kept when this machine's sign-in doesn't offer it: another machine's may.
   */
  readonly speed?: Speed;
  /** Ordered main-model fallbacks for usage limits (0–5); none: the channel is out of usage at a limit. */
  readonly fallbacks?: readonly string[];
  /** Memory extraction model. Unset: the main model the channel runs at that moment. */
  readonly memoryModel?: string;
  /** Memory extraction's reasoning level, on whichever model extracts. */
  readonly memoryReasoning: Reasoning;
  /** Model preferences: the user's free-text notes for choosing subagent models. */
  readonly guidance?: string;
  /** Additional subagent models; the main model can always run subagents on itself. */
  readonly pool: readonly PoolModel[];
};

export type ProfileSet = {
  readonly defaultId: string;
  readonly profiles: readonly Profile[];
};

function checkFallbacks(id: string, main: string | undefined, fallbacks: readonly string[]): string[] {
  if (!main) throw new Error(`profiles.${id}.fallbacks: set a main model first`);
  const seen = new Set<string>([main]);
  for (const ref of fallbacks) {
    if (seen.has(ref)) {
      throw new Error(`profiles.${id}.fallbacks: ${ref} is listed twice or is the main model`);
    }
    seen.add(ref);
  }
  return [...fallbacks];
}

export function normalizeProfiles(raw: RawSettings): ProfileSet {
  const profiles: Profile[] = Object.entries(raw.profiles).map(([id, value]) => ({
    id,
    name: value.name,
    ...(value.main ? { main: value.main } : {}),
    reasoning: value.reasoning,
    ...(value.speed && value.speed !== STANDARD_SPEED ? { speed: value.speed } : {}),
    ...(value.fallbacks.length ? { fallbacks: checkFallbacks(id, value.main, value.fallbacks) } : {}),
    ...(value.memoryModel ? { memoryModel: value.memoryModel } : {}),
    memoryReasoning: value.memoryReasoning,
    ...(value.guidance?.trim() ? { guidance: value.guidance.trim() } : {}),
    pool: value.pool.map((entry) => ({ model: entry.model, useFor: entry.useFor })),
  }));
  if (profiles.length === 0) throw new Error("settings need at least one model profile");
  const defaultId = profiles.some((profile) => profile.id === raw.defaultProfile)
    ? raw.defaultProfile
    : (profiles[0]?.id ?? "default");
  return { defaultId, profiles };
}

/** The settings as a ProfileSet's serialized form, for writing back. */
export function profilesToRaw(set: ProfileSet): Pick<RawSettings, "defaultProfile" | "profiles"> {
  return {
    defaultProfile: set.defaultId,
    profiles: Object.fromEntries(
      set.profiles.map((profile) => [
        profile.id,
        {
          name: profile.name,
          ...(profile.main ? { main: profile.main } : {}),
          reasoning: profile.reasoning,
          ...(profile.speed ? { speed: profile.speed } : {}),
          fallbacks: [...(profile.fallbacks ?? [])],
          ...(profile.memoryModel ? { memoryModel: profile.memoryModel } : {}),
          memoryReasoning: profile.memoryReasoning,
          ...(profile.guidance ? { guidance: profile.guidance } : {}),
          pool: profile.pool.map((entry) => ({ model: entry.model, useFor: entry.useFor })),
        },
      ]),
    ),
  };
}
