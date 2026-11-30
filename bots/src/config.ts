import { readFile } from "node:fs/promises";
import { dirname, isAbsolute, resolve } from "node:path";
import type { ThinkingLevel } from "@earendil-works/pi-ai";
import { z } from "zod";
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
 * The runtime configuration the server writes at each start (`D/bots-runtime/config.json`): the
 * bots folder, the socket it listens on, the container engine, the bot image and limits. No
 * secrets, tokens or machine identifiers.
 */
export const runtimeConfigSchema = z.strictObject({
  /** The bots folder: everything a bot is, with nothing tied to this machine. */
  dataDir: absolute,
  /** The WebSocket the server connects to (a Unix socket in a private directory). */
  socket: absolute,
  engine: z.strictObject({
    socket: absolute,
    kind: z.enum(["linux-dockerd", "mac-vm"]),
  }),
  /**
   * The bot image. A name without a tag (`wovenmatter-bots`) gets a content-hash tag of
   * bots/image and is built through the Engine API when missing; a name with a tag is used as is.
   */
  image: z.strictObject({ tag: z.string().min(1).max(256) }),
  limits: z.strictObject({
    /** Container memory limit per bot; null: no cap. */
    botMemoryBytes: z
      .number()
      .int()
      .min(64 * 1024 * 1024)
      .nullable(),
  }),
  /**
   * This machine's Pi Durable (absolute paths): bots load the SDK copy it runs
   * (`pi-durable-sdk.ts`). The server always sends it.
   */
  piDurable: z.strictObject({ bundle: absolute, directory: absolute }).optional(),
});

export type RuntimeConfig = z.infer<typeof runtimeConfigSchema> & {
  readonly paths: {
    readonly dataDir: string;
    readonly database: string;
    readonly settings: string;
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
      database: resolve(dataDir, "bots.sqlite"),
      settings: resolve(dataDir, "settings.json"),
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
 * Reasoning levels a profile's main model runs at: pi-ai's thinking levels. There is no "off":
 * every bot request reasons. Only pi-ai's type is imported here: `cli.ts` loads this module
 * before it switches to Pi Durable's SDK copy, and packaged bots have no SDK of their own.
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

/**
 * Levels for work that runs beside the conversation: subagents, memory extraction and thread
 * titles. They stop at xhigh; max is only for the main model.
 */
export const BACKGROUND_REASONING = [
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
] as const satisfies readonly Reasoning[];
export type BackgroundReasoning = (typeof BACKGROUND_REASONING)[number];

/** A profile's memory extraction level until the user picks another. */
export const DEFAULT_MEMORY_REASONING: BackgroundReasoning = "medium";

export const isBackgroundReasoning = (value: unknown): value is BackgroundReasoning =>
  (BACKGROUND_REASONING as readonly unknown[]).includes(value);

/** A stored background level: one above xhigh, saved before the cap, reads as xhigh. */
const backgroundReasoning = (fallback: BackgroundReasoning) =>
  z
    .enum(REASONING)
    .default(fallback)
    .transform((level): BackgroundReasoning => (isBackgroundReasoning(level) ? level : "xhigh"));

/** `profiles.<id>` keys. */
export const PROFILE_ID = /^[a-z0-9][a-z0-9_-]{0,39}$/;

const modelRef = z
  .string()
  .regex(MODEL_REF, "expected provider/model-id, e.g. openai/gpt-6-sol")
  .describe("provider/model-id");

/**
 * Settings the runtime owns and edits live (Settings → Bots in the Woven UI): model profiles, the
 * thread-title model, memory extraction, compaction and bot-to-bot limits. Kept in
 * `<dataDir>/settings.json`; no secrets.
 */
export const settingsSchema = z.strictObject({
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
        fallbacks: z.array(modelRef).max(5, "at most 5 fallbacks").default([]),
        memoryModel: modelRef.optional(),
        // Memory extraction's reasoning level, on whichever model extracts.
        memoryReasoning: backgroundReasoning(DEFAULT_MEMORY_REASONING),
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
  titles: z
    .strictObject({
      // Unset: the default profile's main model titles threads.
      model: modelRef.optional(),
      reasoning: backgroundReasoning("high"),
    })
    .prefault({}),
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
  bot_to_bot: z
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
  /** `provider/model-id` of the main channel and every thread; unset until the user picks one. */
  readonly main?: string;
  /** The reasoning level of the main model and its fallbacks (each runs its nearest supported level). */
  readonly reasoning: Reasoning;
  /** Ordered main-model fallbacks for usage limits (0–5); none: the bot is out of usage at a limit. */
  readonly fallbacks?: readonly string[];
  /** Memory extraction model. Unset: the main model the bot runs at that moment. */
  readonly memoryModel?: string;
  /** Memory extraction's reasoning level, on whichever model extracts. */
  readonly memoryReasoning: BackgroundReasoning;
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
