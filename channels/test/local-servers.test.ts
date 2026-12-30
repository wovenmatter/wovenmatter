import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { Api, CredentialStore, Model, MutableModels } from "@earendil-works/pi-ai";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { localLimitError } from "../../default-agent/src/local-servers.mjs";
import { type ChannelsRuntime, startRuntime } from "../src/app.ts";
import { channelLocalServers, createChannelModels } from "../src/models.ts";
import type { LocalServerSettings, ModelCatalog, ProfilesList } from "../src/protocol.ts";
import { SettingsService } from "../src/settings/service.ts";
import { SettingsStore } from "../src/settings/store.ts";
import { socketDirectory, tempDir } from "./helpers.ts";
import { testConfig, testSettings } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

const SERVER = "local-server-0190a000-0000-7000-8000-000000000001";
const OTHER = "local-server-0190a000-0000-7000-8000-000000000002";
const KEY = "server-key";
const QWEN = "hf:magnitudedev/Qwen4-35B-A3B-GGUF/NVFP4/Qwen4-35B-A3B-NVFP4-00001-of-00002.gguf";
const ctx = BACKGROUND_CONTEXT;

/** An OpenAI Responses-compatible model server on 127.0.0.1 that answers each turn "ok" and keeps its body. */
async function standIn(): Promise<{ url: string; turns: Record<string, unknown>[]; close(): Promise<void> }> {
  const turns: Record<string, unknown>[] = [];
  const server: Server = createServer(async (request, response) => {
    if (request.headers.authorization !== `Bearer ${KEY}`) {
      response.writeHead(401, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { message: "bad key" } }));
      return;
    }
    let text = "";
    for await (const chunk of request) text += chunk;
    turns.push(JSON.parse(text) as Record<string, unknown>);
    const usage = { input_tokens: 10, output_tokens: 1, total_tokens: 11, input_tokens_details: { cached_tokens: 0 }, output_tokens_details: { reasoning_tokens: 0 } };
    const item = { type: "message", id: "msg-1", role: "assistant", status: "completed", content: [{ type: "output_text", text: "ok", annotations: [] }] };
    response.writeHead(200, { "content-type": "text/event-stream" });
    for (const event of [
      { type: "response.created", response: { id: "resp-1", object: "response", status: "in_progress", output: [] } },
      { type: "response.output_item.added", output_index: 0, item: { ...item, status: "in_progress", content: [] } },
      { type: "response.output_text.delta", output_index: 0, item_id: item.id, content_index: 0, delta: "ok" },
      { type: "response.output_item.done", output_index: 0, item },
      { type: "response.completed", response: { id: "resp-1", object: "response", status: "completed", output: [item], usage } },
    ]) {
      response.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    }
    response.end();
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`,
    turns,
    close: () =>
      new Promise((resolve) => {
        server.closeAllConnections();
        server.close(() => resolve());
      }),
  };
}

/** A server as `Secrets.piLocalServers` describes it: Magnitude's two models, one without limits or reasoning. */
function described(url: string, id = SERVER): LocalServerSettings {
  return {
    id,
    url,
    models: [QWEN, "flash"],
    contextWindows: { [QWEN]: 65_536 },
    maxOutputTokens: { [QWEN]: 16_384 },
    names: { [QWEN]: "Qwen4 35B-A3B", flash: "Qwen3.8 Flash Next" },
    reasoning: { [QWEN]: { efforts: ["none", "low", "High"], defaultEffort: "High", defaultEnabled: true, mandatory: false } },
  };
}

/** The credential store the runtime reads keys from, holding each local server's key. */
const keys = (...ids: string[]): CredentialStore =>
  ({
    read: async (id: string) => (ids.includes(id) ? { type: "api_key", key: KEY } : undefined),
    list: async () => ids.map((providerId) => ({ providerId, type: "api_key" })),
    modify: async () => undefined,
    delete: async () => {},
  }) as unknown as CredentialStore;

const say = (text: string) => ({ messages: [{ role: "user" as const, content: text, timestamp: Date.now() }] });

describe("local model servers in the channels runtime", () => {
  let models: MutableModels;
  beforeEach(() => {
    models = createChannelModels(keys(SERVER, OTHER));
  });

  it("registers each server's models with their names, limits and reasoning, as Pi Durable does", async () => {
    channelLocalServers(models)?.apply([described("http://127.0.0.1:1/v1")]);
    const qwen = models.getModel(SERVER, QWEN) as Model<Api> & { thinkingLevelMap?: Record<string, string | null> };
    expect(qwen).toMatchObject({ name: "Qwen4 35B-A3B", api: "openai-responses", contextWindow: 65_536, maxTokens: 16_384, reasoning: true });
    // The server's own spelling of each effort; levels it lacks are left out.
    expect(qwen.thinkingLevelMap).toMatchObject({ off: "none", low: "low", high: "High", medium: null });
    const flash = models.getModel(SERVER, "flash");
    expect(flash).toMatchObject({ name: "Qwen3.8 Flash Next", reasoning: false, contextWindow: undefined, maxTokens: undefined });
    expect(models.getProvider(SERVER)?.name).toBe("127.0.0.1:1");
    // Available once its key is: an offline server lists its models all the same.
    expect((await models.getAvailable()).filter((model) => model.provider === SERVER).map((model) => model.id)).toEqual([QWEN, "flash"]);
  });

  it("sends the output limit and the server's effort, and stops a request on a model without limits with Pi Durable's error", async () => {
    const server = await standIn();
    try {
      channelLocalServers(models)?.apply([described(server.url)]);
      const reply = await models.streamSimple(models.getModel(SERVER, QWEN)!, say("hi"), { reasoning: "high" }).result();
      expect(reply.stopReason).toBe("stop");
      expect(server.turns[0]).toMatchObject({ model: QWEN, max_output_tokens: 16_384, reasoning: { effort: "High" } });
      // A short budget (a summary) is kept, and still sent explicitly.
      await models.streamSimple(models.getModel(SERVER, QWEN)!, say("sum up"), { maxTokens: 100 }).result();
      expect(server.turns[1]?.max_output_tokens).toBe(100);

      const flash = models.getModel(SERVER, "flash")!;
      const failed = await models.streamSimple(flash, say("hi")).result();
      expect(failed.stopReason).toBe("error");
      expect(failed.errorMessage).toBe(localLimitError(flash));
      expect(failed.errorMessage).toContain("enter the context window and maximum output tokens");
      expect(server.turns).toHaveLength(2);
    } finally {
      await server.close();
    }
  });

  it("leaves out entries that are not servers, and removes a server no longer saved", () => {
    const local = channelLocalServers(models)!;
    local.apply([{ id: "local-server-nope", url: "http://x/v1", models: ["m"] }, { ...described("not a url"), id: OTHER }, described("http://127.0.0.1:1/v1")]);
    expect(models.getProviders().filter((provider) => provider.id.startsWith("local-server-")).map((provider) => provider.id)).toEqual([SERVER]);
    local.apply([]);
    expect(models.getProvider(SERVER)).toBeUndefined();
    // Every other provider stays.
    expect(models.getProvider("openrouter")).toBeDefined();
    expect(models.getProvider("xai-api")).toBeDefined();
  });

  it("fails a request on a local model this machine lacks, saying why, and never runs another model", async () => {
    const local = channelLocalServers(models)!;
    await local.load(async () => ({ servers: [described("http://127.0.0.1:1/v1")] }));
    const elsewhere = models.getModel(OTHER, QWEN)!;
    const failed = await models.streamSimple(elsewhere, say("hi")).result();
    expect(failed.stopReason).toBe("error");
    expect(failed.errorMessage).toContain("not connected on this machine");
    expect(failed.errorMessage).toContain("Settings → Subscriptions & API Keys → Local model servers");
    const gone = await models.streamSimple(models.getModel(SERVER, "retired")!, say("hi")).result();
    expect(gone.errorMessage).toContain("no longer lists retired");
    // Not a model of any other provider: only local servers get a placeholder.
    expect(models.getModel("openrouter", "no-such-model")).toBeUndefined();
  });

  it("keeps a newer answer when an older one comes after it, and waits for the newest at first", async () => {
    const local = channelLocalServers(models)!;
    const [older, newer] = [Promise.withResolvers<{ servers: unknown[] }>(), Promise.withResolvers<{ servers: unknown[] }>()];
    const reads = [local.load(() => older.promise), local.load(() => newer.promise)];
    newer.resolve({ servers: [described("http://127.0.0.1:1/v1")] });
    await reads[1];
    await local.ready();
    older.resolve({ servers: [] });
    await reads[0];
    expect(models.getProvider(SERVER)).toBeDefined();

    // In the order they were asked, the first answer is not the one to wait for.
    const other = channelLocalServers(createChannelModels(keys(SERVER)))!;
    const last = Promise.withResolvers<{ servers: unknown[] }>();
    const early = other.load(async () => ({ servers: [] }));
    const late = other.load(() => last.promise);
    await early;
    let ready = false;
    const waiting = other.ready().then(() => (ready = true));
    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(ready).toBe(false);
    last.resolve({ servers: [] });
    await Promise.all([late, waiting]);
  });

  it("holds a request on a local model until the server has said which servers this machine has", async () => {
    const server = await standIn();
    try {
      const local = channelLocalServers(models)!;
      // Before the first read, a profile's local model is only a placeholder.
      const early = models.streamSimple(models.getModel(SERVER, QWEN)!, say("hi")).result();
      await local.load(async () => ({ servers: [described(server.url)] }));
      expect((await early).stopReason).toBe("stop");
      expect(server.turns[0]?.max_output_tokens).toBe(16_384);
    } finally {
      await server.close();
    }
  });
});

describe("local model servers through the server", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: ChannelsRuntime | undefined;
  let fake: FakeServer | undefined;
  let model: Awaited<ReturnType<typeof standIn>>;
  beforeEach(async () => {
    dir = await tempDir();
    model = await standIn();
  });
  afterEach(async () => {
    await fake?.close();
    fake = undefined;
    await app?.close();
    app = undefined;
    await model.close();
    await dir.cleanup();
  });

  async function start(servers: () => LocalServerSettings[]) {
    const socket = join(socketDirectory(dir.path, "runtime.sock"), "runtime.sock");
    app = await startRuntime(testConfig(join(dir.path, "channels"), socket), {
      env: null,
      settings: testSettings(),
      log: () => {},
      // Nothing reaches Pi's catalog service.
      catalog: { fetch: async () => new Response("offline", { status: 503 }) },
    });
    fake = await FakeServer.open(socket, {
      credentials: ({ provider }) => ({ credential: provider.startsWith("local-server-") ? { type: "apiKey", key: KEY } : null }),
      localServers: () => ({ servers: servers() }),
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    await vi.waitFor(() => expect(app!.models.getModel(SERVER, QWEN)?.contextWindow).toBe(65_536), { timeout: 5000 });
    return fake;
  }

  it("lists a local server's models for profiles, and saves a profile of them", async () => {
    const server = await start(() => [described(model.url)]);
    const catalog = await server.request<ModelCatalog>("models.catalog");
    const local = catalog.providers.find((provider) => provider.id === SERVER);
    expect(local).toMatchObject({ name: new URL(model.url).host, access: { kind: "api_key", label: "Local model server" } });
    expect(local?.models.map((entry) => [entry.id, entry.name, entry.contextWindow, entry.reasoning])).toEqual(
      expect.arrayContaining([
        [QWEN, "Qwen4 35B-A3B", 65_536, true],
        ["flash", "Qwen3.8 Flash Next", 0, false],
      ]),
    );
    const saved = await server.request<ProfilesList>("profiles.save", {
      create: true,
      profile: {
        id: "local",
        name: "Local",
        main: `${SERVER}/${QWEN}`,
        fallbacks: [`${SERVER}/flash`],
        pool: [{ model: `${SERVER}/flash` }],
        memoryModel: `${SERVER}/${QWEN}`,
      },
    });
    expect(saved.profiles.find((profile) => profile.id === "local")?.main).toBe(`${SERVER}/${QWEN}`);
    // A model its server does not list is refused; one of a server on another machine is not.
    await expect(
      server.request("profiles.save", { profile: { id: "local", name: "Local", main: `${SERVER}/retired`, pool: [] } }),
    ).rejects.toThrow(`unknown model "${SERVER}/retired"`);
    await server.request("profiles.save", { profile: { id: "local", name: "Local", main: `${OTHER}/${QWEN}`, pool: [] } });
    // With only a local model server connected, the channels need no sign-in.
    await server.request("profiles.save", { profile: { id: "default", name: "Default", main: `${SERVER}/${QWEN}`, pool: [] } });
    expect(await server.request("onboarding.status")).toMatchObject({ signedIn: true, mainModelAvailable: true, needed: false });
  });

  it("reads the servers again when the server says they changed", async () => {
    let servers = [described(model.url)];
    const server = await start(() => servers);
    servers = [];
    await server.request("localServers.changed");
    await vi.waitFor(() => expect(app!.models.getProvider(SERVER)).toBeUndefined(), { timeout: 5000 });
    const catalog = await server.request<ModelCatalog>("models.catalog");
    expect(catalog.providers.some((provider) => provider.id === SERVER)).toBe(false);
  });

  it("runs a channel on its profile's local model", async () => {
    const server = await start(() => [described(model.url)]);
    await server.request("profiles.save", {
      profile: { id: "default", name: "Default", main: `${SERVER}/${QWEN}`, pool: [] },
    });
    const channel = await app!.manager.get((await app!.manager.create("Ada")).id);
    await vi.waitFor(async () => expect((await (await channel.main()).agent(ctx)).model?.provider).toBe(SERVER), { timeout: 5000 });
    const { submission } = await channel.send("Hello.");
    const settled = await submission.wait(ctx);
    expect(settled.status).toBe("done");
    expect(model.turns.at(-1)).toMatchObject({ model: QWEN, max_output_tokens: 16_384 });
  });
});

describe("the model list profiles choose from", () => {
  it("lists every provider connected in Settings → Subscriptions & API Keys, local model servers among them", async () => {
    const credentials = {
      read: async (id: string) =>
        id === "xai" || id === "openai-codex"
          ? { type: "oauth", access: "access", refresh: "refresh", expires: Date.now() + 3_600_000 }
          : ["openai", "anthropic", "xai-api", "openrouter", "opencode-go", SERVER].includes(id)
            ? { type: "api_key", key: "key" }
            : undefined,
      list: async () => [],
      modify: async () => undefined,
      delete: async () => {},
    } as unknown as CredentialStore;
    const models = createChannelModels(credentials);
    channelLocalServers(models)?.apply([described("http://127.0.0.1:1/v1")]);
    const service = new SettingsService({ credentials, models, store: SettingsStore.memory({}) });
    const catalog = await service.modelCatalog();
    const listed = new Map(catalog.providers.map((provider) => [provider.id, provider]));
    for (const id of ["openai-codex", "openai", "anthropic", "xai", "xai-api", "openrouter", "opencode-go", SERVER]) {
      expect(listed.get(id)?.models.length, id).toBeGreaterThan(0);
    }
    expect(listed.get("xai")?.access.label).toBe("Grok subscription");
    expect(listed.get("xai-api")?.access.label).toBe("xAI API key");
    // A profile can name any of them.
    for (const provider of catalog.providers) service.checkModel(`${provider.id}/${provider.models[0]!.id}`);
    expect(await service.modelAvailable(`${SERVER}/${QWEN}`)).toBe(true);
    expect(await service.modelAvailable(`${OTHER}/${QWEN}`)).toBe(false);
  });
});
