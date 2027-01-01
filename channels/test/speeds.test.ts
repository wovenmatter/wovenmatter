import { join } from "node:path";
import { zstdDecompressSync } from "node:zlib";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { CredentialStore, Models } from "@earendil-works/pi-ai";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  type FauxResponseFactory,
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createChannelHarnessOptions } from "../src/agent.ts";
import { ChannelManager } from "../src/channels.ts";
import { normalizeProfiles, type Profile, type ProfileSet, profilesToRaw } from "../src/config.ts";
import { ServerCredentials } from "../src/host/credentials.ts";
import { ModelAvailability } from "../src/limits.ts";
import { createChannelModels } from "../src/models.ts";
import { ProfileStore } from "../src/profiles.ts";
import type { ModelCatalog, ProfilesList } from "../src/protocol.ts";
import { parseSettings } from "../src/settings/store.ts";
import { ChannelSpeeds } from "../src/speeds.ts";
import type { SubagentLog } from "../src/subagent.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import { tempDir } from "./helpers.ts";
import { startTestRuntime, testSettings } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

const ctx = BACKGROUND_CONTEXT;
const CODEX = "openai-codex";

/** What the account's Codex catalog says: Sol has both faster speeds, Astra Fast alone, Luna none. */
const catalog = {
  models: [
    { slug: "sol", service_tiers: [{ id: "priority" }, { id: "ultrafast" }] },
    { slug: "astra", service_tiers: [{ id: "priority" }] },
    { slug: "luna", service_tiers: [] },
  ],
};
const tokenOf = (account: string) =>
  ["x", Buffer.from(JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: account } })).toString("base64url"), "x"].join(".");
const token = tokenOf("one");
const signedIn = (access: string) => ({ type: "oauth" as const, access, refresh: "r", expires: Date.now() + 86_400_000 });
const signIn = () => signedIn(token);
/** Reaches no provider. */
const answering = (body: unknown) => ({
  codexRelease: async () => "1.2.3",
  fetch: (async () => new Response(JSON.stringify(body))) as unknown as typeof fetch,
});
const offline = answering(catalog);

/** A ChatGPT stand-in: Sol, Astra and Luna, and the service tier each request named, by model. */
function chatgpt() {
  const faux = fauxProvider({
    provider: CODEX,
    tokensPerSecond: 5000,
    models: ["sol", "astra", "luna"].map((id) => ({ id, reasoning: true })),
  });
  const models = createModels();
  models.setProvider({
    ...faux.provider,
    auth: { apiKey: { name: "Test", resolve: async () => ({ auth: { apiKey: token } }) } },
  } as typeof faux.provider);
  const asked: [string, unknown][] = [];
  const reply =
    (message: ReturnType<typeof fauxAssistantMessage>): FauxResponseFactory =>
    async (_context, options, _state, model) => {
      const body = ((await options?.onPayload?.({}, model as never)) ?? {}) as { service_tier?: string };
      asked.push([model.id, body.service_tier]);
      return message;
    };
  return { faux, models, asked, reply };
}

const profile = (more: Partial<Profile>): Profile => ({
  id: "a",
  name: "A",
  main: `${CODEX}/sol`,
  reasoning: "high",
  memoryReasoning: "medium",
  pool: [],
  ...more,
});

describe("profile speeds", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  /** A manager as the app composes it: profiles, usage limits and the speeds this machine offers. */
  async function open(
    models: Models,
    first: Profile,
    { source = offline, fetch, onSubagent }: {
      source?: typeof offline;
      fetch?: typeof globalThis.fetch;
      onSubagent?: SubagentLog;
    } = {},
  ) {
    const speeds = new ChannelSpeeds({ directory: dir.path, models, signIn, ...source });
    const profiles = new ProfileStore(
      { defaultId: "a", profiles: [first] },
      { speeds: (ref) => speeds.known(ref) },
    );
    const availability = new ModelAvailability();
    const db = await openSharedDatabase(join(dir.path, "channels.sqlite"));
    const manager = await ChannelManager.open({
      db,
      profiles,
      availability,
      harnessOptions: (channel, self) =>
        createChannelHarnessOptions({
          channel,
          models,
          profile: () => profiles.resolve(self.assignedProfile(channel.id)),
          atSpeed: (model, speed, body) => speeds.payload(model, speed, body),
          ...(fetch ? { fetch } : {}),
          ...(onSubagent ? { onSubagent } : {}),
        }),
    });
    const channel = await manager.get((await manager.create("Alpha")).id);
    return {
      profiles,
      availability,
      channel,
      async turn(text: string, conversationId?: number) {
        const sent = await channel.send(text, conversationId);
        await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      },
      async close() {
        await manager.close();
        availability.close();
        await db.close();
      },
    };
  }

  it("runs the main chat and threads at the profile's speed, and a pool subagent at Standard", async () => {
    const { faux, models, asked, reply } = chatgpt();
    const run = await open(models, profile({ speed: "ultrafast", pool: [{ model: `${CODEX}/astra`, useFor: "" }] }));
    try {
      faux.setResponses([
        reply(
          fauxAssistantMessage(
            [
              fauxToolCall("run_subagent", { model: `${CODEX}/astra`, reasoning: "low", task: "Add 2 and 2." }),
            ],
            { stopReason: "toolUse" },
          ),
        ),
        reply(fauxAssistantMessage([fauxText("4")])),
        reply(fauxAssistantMessage([fauxText("It is 4.")])),
        reply(fauxAssistantMessage([fauxText("In a thread.")])),
        reply(fauxAssistantMessage([fauxText("At standard.")])),
      ]);
      await run.turn("What is 2 + 2?");
      expect(asked).toEqual([["sol", "ultrafast"], ["astra", undefined], ["sol", "ultrafast"]]);

      const main = await run.channel.main();
      const last = (await main.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      const thread = await run.channel.fork({ entryId: Number(last?.id) });
      await run.turn("And here?", thread.conversationId);
      expect(asked.at(-1)).toEqual(["sol", "ultrafast"]);

      // An edit applies from the next reply.
      await run.profiles.save({ id: "a", name: "A", main: `${CODEX}/sol`, speed: "standard" });
      await run.turn("Slower.");
      expect(asked.at(-1)).toEqual(["sol", undefined]);
    } finally {
      await run.close();
    }
  });

  it("runs a fallback at the profile's speed where it offers it, else at Standard", async () => {
    const { faux, models, asked, reply } = chatgpt();
    const run = await open(models, profile({ speed: "fast", fallbacks: [`${CODEX}/astra`] }));
    try {
      faux.setResponses([1, 2].map(() => reply(fauxAssistantMessage([fauxText("Hello.")]))));
      await run.availability.mark({ provider: CODEX, modelId: "sol" }, { kind: "weekly" });
      await run.profiles.save({ id: "a", name: "A", main: `${CODEX}/sol`, fallbacks: [`${CODEX}/astra`] });
      await run.turn("Hi");
      await run.profiles.save({ id: "a", name: "A", main: `${CODEX}/sol`, fallbacks: [`${CODEX}/astra`], speed: "ultrafast" });
      await run.turn("Hi again");
      expect(asked).toEqual([["astra", "priority"], ["astra", undefined]]);
    } finally {
      await run.close();
    }
  });

  it("keeps a subagent at the speed it started with when the channel falls back meanwhile", async () => {
    const { faux, models, asked, reply } = chatgpt();
    const astra = `${CODEX}/astra`;
    const run = await open(models, profile({ speed: "fast", fallbacks: [astra], pool: [{ model: astra, useFor: "" }] }), {
      // Sol runs out as the subagent starts: Astra is then the channel's model.
      onSubagent: ({ phase }) => {
        if (phase === "start") void run.availability.mark({ provider: CODEX, modelId: "sol" }, { kind: "weekly" });
      },
    });
    const subagent = (model: string) =>
      reply(
        fauxAssistantMessage([fauxToolCall("run_subagent", { model, reasoning: "low", task: "Add 2 and 2." })], {
          stopReason: "toolUse",
        }),
      );
    const answer = () => reply(fauxAssistantMessage([fauxText("4")]));
    try {
      faux.setResponses([subagent(astra), answer(), answer()]);
      await run.turn("What is 2 + 2?");
      expect(asked).toEqual([["sol", "priority"], ["astra", undefined], ["astra", "priority"]]);

      // One on "self" is the channel's model at the channel's speed.
      run.availability.clear(CODEX);
      const back = { id: "a", name: "A", main: `${CODEX}/sol`, fallbacks: [astra] };
      await run.profiles.save(back);
      asked.length = 0;
      faux.setResponses([subagent("self"), answer(), answer()]);
      await run.turn("And again?");
      expect(asked).toEqual([["sol", "priority"], ["sol", "priority"], ["astra", "priority"]]);
    } finally {
      await run.close();
    }
  });

  it("asks nothing of the ChatGPT sign-in for another provider's request", async () => {
    const { models } = chatgpt();
    const other = fauxProvider({ provider: "openrouter", tokensPerSecond: 5000, models: [{ id: "one", reasoning: true }] });
    models.setProvider(other.provider);
    const auth = vi.spyOn(models, "getAuth");
    const run = await open(models, profile({ speed: "fast", fallbacks: ["openrouter/one"] }));
    let body: unknown;
    try {
      await run.availability.mark({ provider: CODEX, modelId: "sol" }, { kind: "weekly" });
      await run.profiles.save({ id: "a", name: "A", main: `${CODEX}/sol`, fallbacks: ["openrouter/one"] });
      auth.mockClear();
      other.setResponses([
        async (_context, options, _state, model) => {
          body = (await options?.onPayload?.({ asked: true }, model as never)) ?? { asked: true };
          return fauxAssistantMessage([fauxText("Hello.")]);
        },
      ]);
      await run.turn("Hi");
      expect(body).toEqual({ asked: true });
      expect(auth.mock.calls.filter(([of]) => (typeof of === "string" ? of : of.provider) === CODEX)).toEqual([]);
    } finally {
      await run.close();
    }
  });

  it("waits for no speed list to save, and keeps another machine's edit that arrives meanwhile", async () => {
    let answer = (): void => {};
    const fetch = (() =>
      new Promise((resolve) => {
        answer = () => resolve(new Response(JSON.stringify(catalog)));
      })) as unknown as typeof globalThis.fetch;
    const speeds = new ChannelSpeeds({ directory: dir.path, models: chatgpt().models, signIn, ...offline, fetch });
    const first: ProfileSet = { defaultId: "a", profiles: [profile({ speed: "fast" }), profile({ id: "b" })] };
    // What every machine has: the last write.
    let library = first;
    const profiles = new ProfileStore(first, {
      speeds: (ref) => speeds.known(ref),
      persist: async (change) => (library = change(library)),
    });
    const settle = () => new Promise((resolve) => setTimeout(resolve, 20));
    const edits = Promise.all([
      profiles.save({ id: "a", name: "A", main: `${CODEX}/luna` }),
      profiles.setDefault("b"),
      profiles.remove("a"),
    ]);
    await settle();
    const remote = { ...first, profiles: [...first.profiles, profile({ id: "c", name: "From the other machine" })] };
    library = remote;
    void profiles.replace(() => remote);
    await settle();
    expect(profiles.snapshot()).toEqual(remote);
    // The list has not come, and every edit is done: the speed is kept while it is not known.
    expect((await profiles.save({ id: "a", name: "A", main: `${CODEX}/luna` })).speed).toBe("fast");
    answer();
    expect((await edits)[0].speed).toBe("fast");
    await settle();
    expect(library.profiles.map((each) => each.id)).toEqual(["a", "b", "c"]);
    expect(profiles.snapshot()).toEqual(library);
    // Known now: Luna offers no faster speed.
    await profiles.save({ id: "a", name: "A", main: `${CODEX}/astra` });
    expect((await profiles.save({ id: "a", name: "A", main: `${CODEX}/luna` })).speed).toBeUndefined();
  });

  it("goes by no other account's list after another ChatGPT sign-in", async () => {
    // The first account has no faster speed for Astra, the second has.
    let account = "one";
    const lists: Record<string, unknown> = {
      one: { models: [{ slug: "sol", service_tiers: [{ id: "priority" }] }] },
      two: { models: [{ slug: "sol", service_tiers: [{ id: "priority" }] }, { slug: "astra", service_tiers: [{ id: "priority" }] }] },
    };
    let release = (): void => {};
    const released = new Promise<void>((resolve) => { release = resolve; });
    const credentials = new ServerCredentials((async () => ({
      credential: { ...signedIn(tokenOf(account)), accountId: account },
    })) as never);
    const speeds = new ChannelSpeeds({
      directory: dir.path,
      models: createChannelModels(credentials),
      signIn: () => credentials.held(CODEX),
      codexRelease: async () => "1.2.3",
      fetch: (async (_url: unknown, init: RequestInit) => {
        const of = (init.headers as Record<string, string>)["chatgpt-account-id"]!;
        if (of === "two") await released;
        return new Response(JSON.stringify(lists[of]));
      }) as unknown as typeof fetch,
    });
    const switchTo = async (main: string) => {
      const profiles = new ProfileStore(
        { defaultId: "a", profiles: [profile({ speed: "fast" })] },
        { speeds: (ref) => speeds.known(ref) },
      );
      return (await profiles.save({ id: "a", name: "A", main: `${CODEX}/${main}` })).speed;
    };
    await speeds.refresh();
    expect(await switchTo("astra")).toBeUndefined();
    account = "two";
    const now = Date.now();
    const clock = vi.spyOn(Date, "now").mockImplementation(() => now + 61_000);
    try {
      // The sign-in is due to be asked for again, then is the second account's before its list is read.
      expect(speeds.known(`${CODEX}/astra`)).toBeUndefined();
      await credentials.read(CODEX);
      expect(await switchTo("astra")).toBe("fast");
      release();
      await speeds.refresh();
      expect(await switchTo("astra")).toBe("fast");
      expect(await switchTo("luna")).toBeUndefined();
    } finally {
      clock.mockRestore();
    }
  });

  it("uses no list that was being read for the account signed in before", async () => {
    // The first account has Fast for Sol alone, the second for Astra alone.
    let account = "one";
    let release = (): void => {};
    const released = new Promise<void>((resolve) => { release = resolve; });
    const credentials = new ServerCredentials((async () => ({ credential: signedIn(tokenOf(account)) })) as never);
    const speeds = new ChannelSpeeds({
      directory: dir.path,
      models: createChannelModels(credentials),
      signIn: () => credentials.held(CODEX),
      codexRelease: async () => "1.2.3",
      fetch: (async (_url: unknown, init: RequestInit) => {
        const first = (init.headers as Record<string, string>)["chatgpt-account-id"] === "one";
        if (first) await released;
        return new Response(JSON.stringify({ models: [{ slug: first ? "sol" : "astra", service_tiers: [{ id: "priority" }] }] }));
      }) as unknown as typeof fetch,
    });
    const reading = speeds.refresh();
    await new Promise((resolve) => setTimeout(resolve, 20));
    account = "two";
    credentials.invalidate(CODEX);
    const request = (id: string) => speeds.payload({ provider: CODEX, id }, "fast", {});
    const overlapping = Promise.all([request("sol"), speeds.offeredFor(`${CODEX}/sol`), speeds.offeredFor(`${CODEX}/astra`)]);
    await new Promise((resolve) => setTimeout(resolve, 20));
    release();
    await reading;
    expect(await overlapping).toEqual([undefined, ["standard"], ["standard", "fast"]]);
    expect(await request("sol")).toBeUndefined();
    expect(await request("astra")).toEqual({ service_tier: "priority" });
  });

  it.each(["save", "setDefaultMain"])("gives overlapping edits the result they have one after the other (%s)", async (how) => {
    const settle = () => new Promise((resolve) => setImmediate(resolve));
    let persisted = (): void => {};
    let saved: ProfileSet = { defaultId: "a", profiles: [profile({})] };
    const profiles = new ProfileStore(saved, {
      speeds: () => ["standard", "fast"],
      persist: async (change) => {
        saved = change(saved);
        await new Promise<void>((resolve) => { persisted = resolve; });
        return saved;
      },
    });
    const astra = `${CODEX}/astra`;
    const faster = profiles.save({ id: "a", name: "A", main: `${CODEX}/sol`, speed: "fast" });
    const switched = how === "save" ? profiles.save({ id: "a", name: "A", main: astra }) : profiles.setDefaultMain(astra);
    const renamed = profiles.save({ id: "a", name: "Last", main: astra });
    for (const [edit, result] of [
      [faster, { name: "A", main: `${CODEX}/sol`, speed: "fast" }],
      [switched, { name: "A", main: astra, speed: "fast" }],
      [renamed, { name: "Last", main: astra, speed: "fast" }],
    ] as const) {
      await settle();
      persisted();
      expect(await edit).toMatchObject(result);
    }
  });

  it("carries a speed to a new main model that offers it, and goes back to Standard on one that doesn't", async () => {
    const speeds = new ChannelSpeeds({ directory: dir.path, models: chatgpt().models, signIn, ...offline });
    await speeds.refresh();
    const profiles = new ProfileStore(
      { defaultId: "a", profiles: [profile({ speed: "fast" })] },
      { speeds: (ref) => speeds.known(ref) },
    );
    const save = (main: string, speed?: string) =>
      profiles.save({ id: "a", name: "A", main: `${CODEX}/${main}`, ...(speed ? { speed } : {}) });
    expect((await save("astra")).speed).toBe("fast");
    expect((await save("luna")).speed).toBeUndefined();
    // Another machine's sign-in may offer what this one's doesn't: it is kept while the model stays.
    expect((await save("luna", "ultrafast")).speed).toBe("ultrafast");
    expect((await save("luna")).speed).toBe("ultrafast");
    expect((await profiles.setDefaultMain(`${CODEX}/astra`)).speed).toBeUndefined();
    await expect(save("sol", "warp")).rejects.toThrow('unknown speed "warp"');
  });

  it("reads profiles saved before speeds, and writes none for Standard", async () => {
    const saved = parseSettings({ profiles: { a: { name: "A", main: `${CODEX}/sol` } }, defaultProfile: "a" });
    const set = normalizeProfiles(saved);
    expect(set.profiles[0]?.speed).toBeUndefined();
    expect(profilesToRaw(set).profiles.a).not.toHaveProperty("speed");
    const fast = profilesToRaw({ ...set, profiles: [profile({ speed: "fast" })] });
    expect(normalizeProfiles(parseSettings(fast)).profiles[0]?.speed).toBe("fast");
  });

  it("lists each model's speeds, and takes a profile's speed from another machine", async () => {
    const app = await startTestRuntime(dir.path, {
      models: chatgpt().models,
      settings: testSettings(`${CODEX}/luna`),
      speeds: offline,
    });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { providers } = await server.request<ModelCatalog>("models.catalog");
      expect(Object.fromEntries((providers[0]?.models ?? []).map((model) => [model.id, model.speeds]))).toEqual({
        sol: ["standard", "fast", "ultrafast"],
        astra: ["standard", "fast"],
        luna: undefined,
      });
      const settings = app.settings.current;
      const synced = { ...settings.profiles.default, speed: "fast" };
      await server.request("settings.changed", { settings: { ...settings, profiles: { default: synced } } });
      // This sign-in offers Luna no faster speed, and the profile keeps what the other machine set.
      await expect
        .poll(async () => (await server.request<ProfilesList>("profiles.list")).profiles[0]?.speed)
        .toBe("fast");
      const { id, name, main, pool } = (await server.request<ProfilesList>("profiles.list")).profiles[0]!;
      const edited = await server.request<ProfilesList>("profiles.save", { profile: { id, name: `${name} 2`, main, pool } });
      expect(edited.profiles[0]).toMatchObject({ name: "Default 2", speed: "fast" });
    } finally {
      await server.close();
      await app.close();
    }
  });

  it.each([["fast", "priority"], ["ultrafast", "ultrafast"]])("asks ChatGPT for %s as a chat does, and records its cost", async (speed, tier) => {
    const credentials: CredentialStore = {
      read: async (provider) =>
        provider === CODEX ? { type: "oauth", access: token, refresh: "r", expires: Date.now() + 3_600_000 } : undefined,
      list: async () => [],
      modify: async () => undefined,
      delete: async () => {},
    };
    const models = createChannelModels(credentials);
    const model = models.getModels(CODEX)[0]!;
    const bodies: { service_tier?: string }[] = [];
    const fetch = (async (_url: unknown, init?: RequestInit) => {
      const sent = init?.body as string | Uint8Array;
      const body = JSON.parse(typeof sent === "string" ? sent : zstdDecompressSync(sent).toString()) as { service_tier?: string };
      bodies.push(body);
      const text = { type: "output_text", text: "Hello.", annotations: [] };
      const item = { type: "message", id: "m", role: "assistant", status: "completed", content: [text] };
      const usage = { input_tokens: 1000, output_tokens: 100, total_tokens: 1100 };
      const response = { id: "r", status: "completed", service_tier: body.service_tier ?? "default", usage };
      const frames = [
        { type: "response.created", response: { id: "r" } },
        { type: "response.output_item.added", output_index: 0, item: { ...item, content: [] } },
        { type: "response.output_item.done", output_index: 0, item },
        { type: "response.completed", response },
      ];
      return new Response(frames.map((frame) => `data: ${JSON.stringify(frame)}\n\n`).join(""), {
        headers: { "content-type": "text/event-stream" },
      });
    }) as typeof globalThis.fetch;
    const tiers = { models: [{ slug: model.id, service_tiers: [{ id: tier }] }] };
    const run = await open(models, profile({ main: `${CODEX}/${model.id}` }), { source: answering(tiers), fetch });
    try {
      await run.turn("Hi");
      await run.profiles.save({ id: "a", name: "A", main: `${CODEX}/${model.id}`, speed });
      await run.turn("Faster");
      expect(bodies.map((body) => body.service_tier)).toEqual([undefined, tier]);
      const entries = (await (await run.channel.main()).entries({ order: "ascending" }, 50, undefined, ctx)).items;
      const costs = entries.flatMap((entry) =>
        (entry.model ?? []).flatMap((message) => (message.role === "assistant" ? [message.usage.cost.total] : [])),
      );
      expect(costs).toHaveLength(2);
      // pi-ai has a price for Fast alone: Ultrafast is recorded at the standard price, in chats too.
      if (speed === "fast") expect(costs[1]).toBeGreaterThan(costs[0]!);
    } finally {
      await run.close();
    }
  });
});
