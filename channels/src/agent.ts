import {
  type Api,
  type AssistantMessage,
  contentText,
  type FetchFunction,
  type Message,
  type Model,
  type Models,
} from "@earendil-works/pi-ai";
import {
  type AgentChange,
  type CompactionSettings,
  configure,
  defineExtension,
  type Extension,
  type Harness,
  type HarnessOptions,
  type HookApi,
  type RunEnd,
  type RunEndApi,
  section,
} from "@earendil-works/pi-durable";
import { createFitImagesExtension } from "@earendil-works/pi-durable/images/fit";
import { CodingTools, createCodingTools, type ImageProcessor } from "@earendil-works/pi-durable/tools";
import { Checklist } from "./checklist.ts";
import { createCompactionRegistry, NativeCompaction } from "./compaction/context.ts";
import {
  type ModelRef,
  type Profile,
  parseModelRef,
  type RawSettings,
  type Reasoning,
  STANDARD_SPEED,
} from "./config.ts";
import { type FileLocator, forRequest, withLocalFiles } from "./attachments.ts";
import type { ChannelEnvironmentAdapter } from "./env.ts";
import { type GoalOptions, goalExtension } from "./goals.ts";
import {
  classifyLimit,
  hasFallbackNote,
  type Limit,
  type LimitCarrier,
  type LimitEntry,
  observeLimits,
} from "./limits.ts";
import type { ChannelSpeeds } from "./speeds.ts";
import type { ChannelRecord } from "./storage/registry.ts";
import { type SubagentLog, subagentExtension } from "./subagent.ts";
import { type ChannelPlatform, channelTools } from "./tools.ts";
import { type WebToolsOptions, webTools } from "./web.ts";
import type { ModelCallUsage } from "./usage.ts";
import { gatewayToolsSlot } from "./gateway-tools.ts";
import { wovenToolsSlot } from "./woven-tools.ts";


export type CompactionConfig = RawSettings["compaction"];

/**
 * Claude Code refuses a request within 23,000 tokens of a model's whole window, before Pi Durable's
 * usual reserve would have it compacted.
 */
const WHOLE_WINDOW = 1_000_000;
const WHOLE_WINDOW_RESERVE = 33_000;

/** `[compaction]` as Pi Durable's harness-wide policy with per-model overrides. */
export function compactionSettings(
  config: CompactionConfig | undefined,
  contextWindows: RawSettings["contextWindows"] = {},
): CompactionSettings {
  if (!config) return { backgroundTokens: 0 };
  const whole = Object.entries(contextWindows)
    .filter(([, window]) => window >= WHOLE_WINDOW)
    .map(([ref]) => [ref, { reserveTokens: Math.max(config.reserve_tokens, WHOLE_WINDOW_RESERVE) }] as const);
  const overrides = Object.fromEntries([
    ...whole,
    ...Object.entries(config.models).map(([ref, value]) => [
      ref,
      {
        ...(value.enabled !== undefined ? { enabled: value.enabled } : {}),
        ...(value.reserve_tokens !== undefined ? { reserveTokens: value.reserve_tokens } : {}),
        ...(value.keep_recent_tokens !== undefined
          ? { keepRecentTokens: value.keep_recent_tokens }
          : {}),
        ...(value.background_tokens !== undefined
          ? { backgroundTokens: value.background_tokens }
          : {}),
      },
    ] as const),
  ]);
  return {
    enabled: config.enabled,
    reserveTokens: config.reserve_tokens,
    keepRecentTokens: config.keep_recent_tokens,
    backgroundTokens: config.background_tokens,
    ...(Object.keys(overrides).length ? { modelOverrides: overrides } : {}),
  };
}

/** Harness options plus the callback that hands hooks the opened Harness. */
export type ChannelHarnessOptions = HarnessOptions & { readonly attach?: (harness: Harness) => void };

export type ChannelAgentOptions = {
  readonly channel: ChannelRecord;
  /** pi-ai models resolving credentials from the shared credential store. */
  readonly models: Models | (() => Models);
  /**
   * The channel's model profile, read live: its main model drives the main chat and threads;
   * `run_subagent` runs on the conversation's own current model or a pool model. Never hardcoded.
   */
  readonly profile: Profile | (() => Profile);
  /** A request's body at the profile's speed (`ChannelSpeeds.payload`); omitted: always Standard. */
  readonly atSpeed?: ChannelSpeeds["payload"];
  /** Server-side log of model choices (subagent runs). */
  readonly onSubagent?: SubagentLog;
  /** A model's marked usage limit (`ModelAvailability.limit`), shown in the subagent model list. */
  readonly modelLimit?: (ref: string) => LimitEntry | undefined;
  /** Channel tools (list/create/message channels, setup); omitted: none. */
  readonly platform?: ChannelPlatform;
  /** `web_search` and `fetch_url` (the app always passes it); omitted: no web tools. */
  readonly web?: WebToolsOptions;
  readonly env?: ChannelEnvironmentAdapter;
  /** Fits the images tools return to what the model takes: one it refuses would fail every later request. */
  readonly images?: ImageProcessor;
  /** The channel's Woven tools, when the server allows them (`woven-tools.ts`); returns what stops them. */
  readonly wovenTools?: (install: (extension: Extension) => void) => () => void;
  /** The MCP gateway's tools, which every channel gets (`gateway-tools.ts`); returns what stops them. */
  readonly gatewayTools?: (install: (extension: Extension) => void) => () => void;
  /** Throws when `conversationId` is no chat of the channel any more (`Channel.chat`): its tool calls are refused. */
  readonly chat?: (conversationId: number) => Promise<unknown>;
  readonly onReport?: (error: unknown, info: unknown) => void;
  readonly compaction?: CompactionConfig;
  readonly contextWindows?: RawSettings["contextWindows"];
  /** Saves a model call made outside the conversation's entries (compaction), for that conversation. */
  readonly recordUsage?: (conversationId: number, purpose: string, usage: ModelCallUsage) => void;
  /** Fetch for provider requests (native compaction and generation); tests inject a fake. */
  readonly fetch?: FetchFunction;
  /** What the goals of the channel's conversations ask of it (`goals.ts`); omitted: it has no goals. */
  readonly goals?: GoalOptions;
  /** The channel's extracted memory as prompt text (`memorySection`); undefined: none yet. */
  readonly memory?: () => Promise<string | undefined>;
  /**
   * A request in `conversationId` on `model` hit a usage limit or ran out of credits. Returns the
   * fallback the conversation runs now (the failed request is retried on it), if it switched.
   */
  readonly onLimit?: (
    conversationId: number,
    model: ModelRef,
    limit: Limit,
  ) => Promise<string | undefined>;
  /**
   * The fallback note while `conversationId` answers on a fallback main model. New turns store it
   * (`Channel.send`); this covers the turn that was switched mid-way.
   */
  readonly fallbackNote?: (conversationId: number) => Promise<string | undefined>;
  /** Where a file attached to a message is on this machine: the channel may have moved since. */
  readonly locateFile?: FileLocator;
  /** A turn that called a tool is over, however it ended; `turn` as its Woven tool calls name it. */
  readonly onTurnEnd?: (conversationId: number, turn: number) => void;
};

const LIMIT_TEXT: Record<Limit["kind"], string> = {
  five_hour: "hit its 5-hour usage limit",
  weekly: "hit its weekly usage limit",
  usage: "hit a usage limit",
  credits: "ran out of credits",
};

/**
 * After a usage limit: mark it and, when the conversation switched to a fallback, reword the error
 * so Pi Durable's normal retry runs the request again (on the fallback). Transient rate limits and
 * ordinary errors are left to the normal retry rules.
 */
export function limitHook(onLimit: NonNullable<ChannelAgentOptions["onLimit"]>) {
  return async (message: AssistantMessage, api: { readonly conversationId: unknown }) => {
    const found = classifyLimit(message as AssistantMessage & LimitCarrier);
    if (!found || found.kind === "rate") return;
    const model = { provider: message.provider, modelId: message.model };
    const next = await onLimit(Number(api.conversationId), model, found);
    if (!next) return;
    message.errorMessage = `${model.provider}/${model.modelId} ${LIMIT_TEXT[found.kind]}. Woven Matter switched to the fallback ${next}; you can retry your request.`;
  };
}

/**
 * Put the fallback note in front of the turn's user message for this request when it lacks one
 * (the turn was sent before the switch). Later turns carry it in their stored input.
 */
export function withFallbackNote(
  messages: readonly Message[],
  note: string | undefined,
): readonly Message[] | undefined {
  if (!note) return undefined;
  let index = messages.length - 1;
  while (index >= 0 && messages[index]?.role !== "user") index -= 1;
  const user = messages[index];
  if (user?.role !== "user") return undefined;
  const content = user.content;
  const text = typeof content === "string" ? content : contentText(content);
  if (hasFallbackNote(text)) return undefined;
  const noted: Message = {
    ...user,
    content:
      typeof content === "string"
        ? `${note}\n\n${content}`
        : [{ type: "text", text: `${note}\n\n` }, ...content],
  };
  return [...messages.slice(0, index), noted, ...messages.slice(index + 1)];
}

/**
 * The agent every new channel's main chat starts with: its profile's main model at the profile's
 * reasoning level, which pi-ai clamps to the model on each request. Threads inherit it via fork.
 */
export function defaultAgent(main: ModelRef, reasoning: Reasoning): AgentChange {
  return {
    model: { provider: main.provider, modelId: main.modelId },
    thinkingLevel: reasoning,
  };
}

/** Where the channel's tools run: this machine, as the user, in the channel's own folder. */
const local = (folder: string) =>
  ` Your tools (bash, read, write, edit) run directly on this machine as the user, with your own folder ${folder} as their working directory; keep your files there. This machine is not isolated: your tools share the user's files, programs and sign-ins, so take care with anything outside your folder.`;

/** Every channel's setup instructions: accounts, model profiles and organizing channels for the user. */
export const SETUP_PROMPT = `
You also take care of setup when the user asks: creating, renaming and organizing channels, and model profiles (which models channels use).
Before you change model profiles, say exactly what you will change and ask the user to confirm, unless the user already asked for that change: their request is the go-ahead. Do not ask twice.
Provider sign-ins and API keys (Claude, ChatGPT, Grok, OpenRouter, OpenCode Go, local model servers, web search) are Woven Matter accounts, managed in Woven Matter Settings → Subscriptions & API Keys: point the user there. Never ask the user to paste a secret into the chat and never reveal one. Deleting and restoring channels is done by the user in the Channels settings.
Links: when you point the user to a page, say where it is in words (for example "Settings → Channels → Profiles") and put the links at the end of the message, each on its own line: [Subscriptions & API Keys](wovenmatter://settings/accounts) and [Channel profiles](wovenmatter://settings/channels/profiles). They open those pages in Woven Matter.
Models work through profiles. A profile has a main model, which runs a channel's main chat and every thread, and a reasoning level for it and its fallbacks (high unless the user picks another). It can also set a faster speed for them (Fast or Ultrafast), which ChatGPT subscriptions offer on some models; a model that does not offer it runs at Standard. The main model can always hand self-contained work to subagents running on itself (run_subagent), choosing each subagent's reasoning level; the profile's model pool adds more models for subagents, each with optional notes, and its model preferences are the user's own words about the models, which the main model weighs together with the task, each model's capabilities and its API list prices; they are guidance, not routing rules. Separately, a profile can set a memory extraction model, which reviews new conversation messages and saves useful facts into the channel's memory; unset, the channel's active main model does it. Memory extraction has its own reasoning level (medium unless the user picks another). A profile can also list up to 5 ordered fallback main models: when the main model hits a usage limit or its key runs out of credits, the channel switches to the first available fallback and back once the main model resets; with no fallbacks it is out of usage until then. Every channel runs one profile; new channels get the default profile, and editing a profile changes every channel on it from its next reply.
Setting up models: work from what settings_status lists as signed in and available; never ask the user about subscription tiers or spending. When the user asks for a channel without naming a model or profile, put it on the default profile. When they ask for different models, propose profiles (main and pool models, which channel runs which) and apply them with the profile tools. If a needed connection is missing, send the user to Woven Matter Settings → Subscriptions & API Keys first. Save lasting preferences the user tells you about models with write_account_notes and read them back (read_account_notes) before later model decisions.`;

/** Who the user is. */
async function shared(options: ChannelAgentOptions): Promise<string> {
  const platform = options.platform;
  if (!platform) return "";
  const name = await platform.userName?.();
  let text = "";
  if (name) text += `\nThe user's name is ${name}.`;
  else if (platform.setUserName) {
    text +=
      "\nYou do not know the user's name yet. When they tell you what they would like to be called, save it with set_user_name.";
  }
  return text;
}

/** The preamble, read live so a rename applies from the next request. */
async function preamble(options: ChannelAgentOptions): Promise<string> {
  return (await roles(options)) + (await shared(options));
}

async function roles(options: ChannelAgentOptions): Promise<string> {
  const tools = options.env && options.channel.folder ? local(options.channel.folder) : "";
  const platform = options.platform;
  const channels = platform ? await platform.manager().list() : [];
  const self = channels.find((channel) => channel.id === options.channel.id);
  // The current name: the user may rename a channel at any time.
  let text = `You are ${self?.name ?? options.channel.name}, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.${tools}`;
  if (!platform) return text;
  text +=
    "\nYou can create channels when the user asks (create_channel) and message any channel (message_channel)." + SETUP_PROMPT;
  text += "\nIn message_channel, set threadID for an existing thread or mainChat for the main chat, or omit both to reply where the channel wrote from.";
  return text;
}

/**
 * Runs a conversation's requests at the profile's speed. The main chat and threads have it; a
 * subagent has it or not from its start, whatever the channel falls back to meanwhile.
 */
const speedExtension = (profile: () => Profile, atSpeed: ChannelAgentOptions["atSpeed"]): Extension =>
  defineExtension({
    name: "speed",
    hooks: [
      {
        task: "pi.generation",
        handlers: {
          beforeProviderRequest: async ({ model, payload }: { model: Model<Api>; payload: unknown }) => {
            const changed = await atSpeed?.(model, profile().speed ?? STANDARD_SPEED, payload);
            return changed === undefined ? undefined : { payload: changed };
          },
        },
      },
    ],
  });

/**
 * Harness options for one channel, following the pi-durable-chat composition: one registry and
 * extension, `conversationCreated` configures only the root (main chat) conversation; forks
 * keep the copies they were forked with. With an environment adapter the channel also gets Pi Durable's
 * coding tools (bash, read, write, edit), which run in that environment (the channel's folder);
 * without one it has no tools.
 */
export function createChannelHarnessOptions(options: ChannelAgentOptions): ChannelHarnessOptions {
  const source = options.models;
  const native = new NativeCompaction(typeof source === "function" ? source : () => source, {
    native: options.compaction?.native ?? "auto",
    ...(options.recordUsage
      ? { onUsage: (conversationId: number, usage: ModelCallUsage) => options.recordUsage?.(conversationId, "compaction", usage) }
      : {}),
    ...(options.fetch ? { fetch: options.fetch } : {}),
    ...(options.locateFile ? { locateFile: options.locateFile } : {}),
    ...(options.onReport ? { onReport: options.onReport } : {}),
  });
  const profile = () =>
    typeof options.profile === "function" ? options.profile() : options.profile;
  // The channel's identity, standing instructions and memory; subagents run without them.
  const memory = options.memory;
  const chat = options.chat;
  const identity = defineExtension({
    name: "channel-preamble",
    ...(chat
      ? {
          hooks: [
            {
              task: "pi.tool" as const,
              handlers: {
                beforeTool: async (_call: unknown, api: HookApi) => {
                  try {
                    await chat(Number(api.conversationId));
                    return undefined;
                  } catch (error) {
                    return { block: error instanceof Error ? error.message : String(error) };
                  }
                },
              },
            },
          ],
        }
      : {}),
    sections: [
      section("preamble", () => preamble(options), { tag: false }),
      ...(memory ? [section("memory", () => memory())] : []),
    ],
  });
  const fallbackNote = options.fallbackNote;
  const locateFile = options.locateFile;
  const beforeRequest: typeof native.beforeRequest = fallbackNote || locateFile
    ? async (request, api: HookApi, ctx) => {
        const local = locateFile ? await withLocalFiles(request.messages, forRequest(locateFile, ctx.abortSignal)) : undefined;
        const noted = withFallbackNote(
          local ?? request.messages,
          await fallbackNote?.(Number(api.conversationId)),
        );
        const messages = noted ?? local;
        const next = messages ? { messages } : request;
        return (await native.beforeRequest(next, api, ctx)) ?? (messages ? next : undefined);
      }
    : native.beforeRequest;
  const onTurnEnd = options.onTurnEnd;
  const goals = options.goals ? [goalExtension(options.goals)] : [];
  const extension = defineExtension({
    name: "channel",
    // One implementation for the main chat and every thread.
    hooks: [
      {
        task: "pi.generation",
        handlers: {
          beforeRequest,
          ...(options.onLimit ? { afterResponse: limitHook(options.onLimit) } : {}),
          ...(onTurnEnd
            ? {
                onRunEnd: (end: RunEnd, api: RunEndApi) => {
                  if (end.first !== undefined) onTurnEnd(Number(api.conversationId), Number(end.first));
                },
              }
            : {}),
        },
      },
      { task: "pi.compaction", handlers: { beforeCompact: native.beforeCompact } },
    ],
  });
  const tools = options.platform ? channelTools(options.channel, options.platform) : undefined;
  const woven = options.wovenTools ? wovenToolsSlot : undefined;
  const gateway = options.gatewayTools ? gatewayToolsSlot : undefined;
  const web = options.web ? webTools(options.web) : undefined;
  const coding = options.images ? createCodingTools({ images: options.images }) : CodingTools;
  // What a subagent keeps: coding tools (with an environment) and web tools; nothing channel-specific.
  const childTools = [...(options.env ? [coding] : []), ...(web ? [web] : [])].flatMap(
    (installed) => (installed.tools ?? []).map((tool) => tool.name),
  );
  const speed = speedExtension(profile, options.atSpeed);
  const subagent = subagentExtension({
    childTools,
    profile,
    models: typeof source === "function" ? source : () => source,
    ...(options.modelLimit ? { limit: options.modelLimit } : {}),
    channelMessaging: tools !== undefined,
    // Subagents never get the channel's tools (channel-to-channel messaging, setup), its goal, its checklist or its preamble.
    removeFromChild: [
      identity,
      ...goals,
      Checklist,
      ...(tools ? [tools] : []),
      ...(woven ? [woven] : []),
      ...(gateway ? [gateway] : []),
    ],
    // The profile's speed is its main model's: a subagent on "self" keeps it.
    removeFromPoolChild: [speed],
    ...(options.onSubagent ? { log: options.onSubagent } : {}),
  });
  const extensions = [
    identity,
    extension,
    ...goals,
    Checklist,
    speed,
    ...(options.env ? [coding] : []),
    ...(tools ? [tools] : []),
    ...(woven ? [woven] : []),
    ...(gateway ? [gateway] : []),
    // Subagents keep the web tools: research is typical delegated work.
    ...(web ? [web] : []),
    subagent,
    // Last: it fits what every tool above returns.
    ...(options.images ? [createFitImagesExtension(options.images)] : []),
  ];
  const registry = createCompactionRegistry();
  for (const installed of extensions) registry.install(installed);
  return {
    models: observeLimits(native.models(), options.fetch),
    registry,
    settings: {
      extensions,
      // Messages reach a working channel as steers: everything that queued arrives at one step.
      steeringMode: "all",
      documentRetentionMs: 0,
      // Woven's durable-session settings: SSE transport, no hidden retries, no background compaction.
      // Channels wake whenever a message comes, often minutes apart: the longer cache
      // lifetime keeps their conversation cached between wakes, as Claude Code's own steps do.
      stream: { transport: "sse", maxRetries: 0, cacheRetention: "long" },
      compaction: compactionSettings(options.compaction, options.contextWindows),
    },
    attach: (harness) => {
      native.harness.attach(harness);
      const stops = [options.wovenTools, options.gatewayTools].map((tools) =>
        tools?.((installed) => registry.install(installed)),
      );
      // A closed harness asks for nothing more: a reopened channel's new one asks for itself.
      for (const stop of stops) if (stop) void harness.closed.then(stop, stop);
    },
    conversationCreated: (tx, conversation) => {
      // Without a main model the conversation starts unconfigured; choosing one applies it.
      const { main, reasoning } = profile();
      if (!main || conversation.owner !== undefined || conversation.parent !== undefined) {
        return undefined;
      }
      return configure(tx, conversation.id, defaultAgent(parseModelRef(main), reasoning));
    },
    ...(options.env && options.channel.folder ? { env: options.env.harnessEnv(options.channel.folder) } : {}),
    ...(options.onReport
      ? {
          onReport: (report: import("@earendil-works/pi-durable").Report) =>
            options.onReport?.(report.error, report),
        }
      : {}),
  };
}
