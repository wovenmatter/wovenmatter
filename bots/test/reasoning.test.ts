import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { createBotHarnessOptions } from "../src/agent.ts";
import { BotManager } from "../src/bots.ts";
import { MemoryExtractor } from "../src/memory.ts";
import { backgroundLevel } from "../src/model-info.ts";
import { ProfileStore } from "../src/profiles.ts";
import type { ModelCatalog, ProfilesList } from "../src/protocol.ts";
import { parseSettings } from "../src/settings/store.ts";
import { TitleGenerator } from "../src/titles.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import { echoModels, tempDir } from "./helpers.ts";
import { startTestRuntime } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

const ctx = BACKGROUND_CONTEXT;

/**
 * A faux provider with reasoning models: "think" (minimal…high) and "deep" (minimal…high and max,
 * no xhigh: pi-ai would round xhigh up to max).
 */
function models() {
  const faux = fauxProvider({
    tokensPerSecond: 5000,
    models: [
      { id: "think", reasoning: true },
      { id: "deep", reasoning: true },
      { id: "only-max", reasoning: true },
    ],
  });
  const deep = faux.models.find((model) => model.id === "deep");
  if (deep) deep.thinkingLevelMap = { max: "max" };
  const only = faux.models.find((model) => model.id === "only-max");
  if (only) {
    only.thinkingLevelMap = { minimal: null, low: null, medium: null, high: null, max: "max" };
  }
  const registry = createModels();
  registry.setProvider(faux.provider);
  return { faux, registry };
}

describe("reasoning levels", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  it("follows profile edits, profile switches and default changes", async () => {
    const { registry } = models();
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [
        { id: "a", name: "A", main: "faux/think", reasoning: "high", memoryReasoning: "medium", pool: [] },
        { id: "b", name: "B", main: "faux/think", reasoning: "low", memoryReasoning: "medium", pool: [] },
      ],
    });
    const db = await openSharedDatabase(join(dir.path, "bots.sqlite"));
    const manager = await BotManager.open({
      db,
      profiles,
      harnessOptions: (bot, self) =>
        createBotHarnessOptions({
          bot,
          models: registry,
          profile: () => profiles.resolve(self.assignedProfile(bot.id)),
        }),
    });
    const level = async (id: string) =>
      (await (await (await manager.get(id)).main()).agent(ctx)).thinkingLevel;
    try {
      const alpha = await manager.create("Alpha");
      const beta = await manager.create("Beta");
      expect(await level(alpha.id)).toBe("high");

      await profiles.save({ id: "a", name: "A", main: "faux/think", reasoning: "medium" });
      expect(await level(alpha.id)).toBe("medium");
      // A save without a level keeps the profile's level.
      await profiles.save({ id: "a", name: "A", main: "faux/think" });
      expect(profiles.get("a")?.reasoning).toBe("medium");

      await manager.setProfile(alpha.id, "b");
      expect(await level(alpha.id)).toBe("low");

      await profiles.setDefault("b");
      expect(await level(beta.id)).toBe("low");
    } finally {
      await manager.close();
      await db.close();
    }
  });

  it("runs the main model at the profile level and a subagent at the level it chose", async () => {
    const { faux, registry } = models();
    const seen: (string | undefined)[] = [];
    faux.setResponses([
      (_context, options) => {
        seen.push(options?.reasoning);
        return fauxAssistantMessage(
          [fauxToolCall("run_subagent", { model: "self", reasoning: "xhigh", task: "Add 2 and 2." })],
          { stopReason: "toolUse" },
        );
      },
      (_context, options) => {
        seen.push(options?.reasoning);
        return fauxAssistantMessage([fauxText("4")]);
      },
      (_context, options) => {
        seen.push(options?.reasoning);
        return fauxAssistantMessage([fauxText("It is 4.")]);
      },
    ]);
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [{ id: "a", name: "A", main: "faux/think", reasoning: "medium", memoryReasoning: "medium", pool: [] }],
    });
    const db = await openSharedDatabase(join(dir.path, "bots.sqlite"));
    const subagents: (string | undefined)[] = [];
    const manager = await BotManager.open({
      db,
      profiles,
      harnessOptions: (bot) =>
        createBotHarnessOptions({
          bot,
          models: registry,
          profile: () => profiles.resolve(undefined),
          onSubagent: (event) => {
            if (event.phase === "start") subagents.push(event.reasoning);
          },
        }),
    });
    try {
      const bot = await manager.get((await manager.create("Alpha")).id);
      const sent = await bot.send("What is 2 + 2?");
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      // Main turn, the subagent, the main turn's follow-up.
      // "think" has no xhigh: the subagent runs at high.
      expect(seen).toEqual(["medium", "high", "medium"]);
      expect(subagents).toEqual(["high"]);
    } finally {
      await manager.close();
      await db.close();
    }
  });

  it("never runs a subagent above xhigh", async () => {
    const { faux, registry } = models();
    const results: string[] = [];
    faux.setResponses([
      () =>
        fauxAssistantMessage(
          [fauxToolCall("run_subagent", { model: "self", reasoning: "max", task: "Add 2 and 2." })],
          { stopReason: "toolUse" },
        ),
      (context) => {
        const last = context.messages.at(-1);
        if (last?.role === "toolResult") {
          results.push(last.content.map((block) => (block.type === "text" ? block.text : "")).join(""));
        }
        return fauxAssistantMessage([fauxText("Done.")]);
      },
    ]);
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [
        { id: "a", name: "A", main: "faux/think", reasoning: "max", memoryReasoning: "medium", pool: [] },
      ],
    });
    const db = await openSharedDatabase(join(dir.path, "bots.sqlite"));
    const subagents: (string | undefined)[] = [];
    const manager = await BotManager.open({
      db,
      profiles,
      harnessOptions: (bot) =>
        createBotHarnessOptions({
          bot,
          models: registry,
          profile: () => profiles.resolve(undefined),
          onSubagent: (event) => subagents.push(event.reasoning),
        }),
    });
    try {
      const bot = await manager.get((await manager.create("Alpha")).id);
      const sent = await bot.send("What is 2 + 2?");
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      expect(subagents).toEqual([]);
      expect(results).toHaveLength(1);
      expect(results[0]).toMatch(/reasoning/);
    } finally {
      await manager.close();
      await db.close();
    }
  });

  it("runs memory extraction at the profile's memory level", async () => {
    const { faux, registry } = models();
    const seen: (string | undefined)[] = [];
    faux.setResponses([
      () => fauxAssistantMessage([fauxText("Noted.")]),
      (_context, options) => {
        seen.push(options?.reasoning);
        return fauxAssistantMessage([fauxText("[]")]);
      },
      () => fauxAssistantMessage([fauxText("Noted again.")]),
      (_context, options) => {
        seen.push(options?.reasoning);
        return fauxAssistantMessage([fauxText("[]")]);
      },
    ]);
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [
        { id: "a", name: "A", main: "faux/think", reasoning: "high", memoryReasoning: "medium", pool: [] },
      ],
    });
    const db = await openSharedDatabase(join(dir.path, "bots.sqlite"));
    const manager = await BotManager.open({
      db,
      profiles,
      harnessOptions: (bot) =>
        createBotHarnessOptions({ bot, models: registry, profile: () => profiles.resolve(undefined) }),
    });
    const extractor = new MemoryExtractor({ manager, models: registry, idleMs: 0 });
    try {
      const bot = await manager.get((await manager.create("Alpha")).id);
      const first = await bot.send("I like tea.");
      await first.submission.wait(ctx);
      await extractor.extract(bot.id);

      await profiles.save({ id: "a", name: "A", main: "faux/think", memoryReasoning: "low" });
      const second = await bot.send("I like green tea.");
      await second.submission.wait(ctx);
      await extractor.extract(bot.id);

      expect(seen).toEqual(["medium", "low"]);
    } finally {
      await extractor.close();
      await manager.close();
      await db.close();
    }
  });
});

describe("profile and title reasoning settings", () => {
  it("gives a new profile medium memory extraction, keeps it on save and refuses max", async () => {
    const profiles = new ProfileStore({ defaultId: "a", profiles: [] });
    const created = await profiles.save({ id: "a", name: "A" }, { create: true });
    expect(created.memoryReasoning).toBe("medium");
    await profiles.save({ id: "a", name: "A", memoryReasoning: "low" });
    await profiles.save({ id: "a", name: "A" });
    expect(profiles.get("a")?.memoryReasoning).toBe("low");
    await expect(profiles.save({ id: "a", name: "A", memoryReasoning: "max" })).rejects.toThrow(
      /memory extraction reasoning/,
    );
  });

  it("reads stored settings without a memory level as medium and max background levels as xhigh", () => {
    const settings = parseSettings({
      profiles: {
        a: { name: "A" },
        b: { name: "B", reasoning: "max", memoryReasoning: "max" },
      },
      titles: { reasoning: "max" },
    });
    expect(settings.profiles.a?.memoryReasoning).toBe("medium");
    expect(settings.profiles.b?.reasoning).toBe("max");
    expect(settings.profiles.b?.memoryReasoning).toBe("xhigh");
    expect(settings.titles.reasoning).toBe("xhigh");
    expect(parseSettings({}).profiles.default?.memoryReasoning).toBe("medium");
  });
});

describe("reasoning levels on the wire", () => {
  it("saves and lists a profile's memory extraction level and keeps background levels below max", async () => {
    const dir = await tempDir();
    const app = await startTestRuntime(dir.path, { models: echoModels().models });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
    });
    try {
      const listed = await server.request<ProfilesList>("profiles.list");
      const current = listed.profiles[0];
      expect(current?.memoryReasoning).toBe("medium");
      const profile = { id: current?.id, name: current?.name, main: current?.main, pool: [] };
      const saved = await server.request<ProfilesList>("profiles.save", {
        profile: { ...profile, memoryReasoning: "high" },
      });
      expect(saved.profiles[0]?.memoryReasoning).toBe("high");
      await expect(
        server.request("profiles.save", { profile: { ...profile, memoryReasoning: "max" } }),
      ).rejects.toThrow();

      const catalog = await server.request<ModelCatalog>("models.catalog");
      expect(catalog.reasoningLevels).toContain("max");
      expect(catalog.backgroundReasoningLevels).toEqual(["minimal", "low", "medium", "high", "xhigh"]);
      await expect(server.request("models.setRoles", { titlesReasoning: "max" })).rejects.toThrow(
        /title reasoning/,
      );
    } finally {
      await server.close();
      await app.close();
      await dir.cleanup();
    }
  });
});

describe("background levels on a model without xhigh", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  it("round xhigh down to high, never up to max", async () => {
    const { faux, registry } = models();
    const seen: (string | undefined)[] = [];
    const record = (reply: string) => (_context: unknown, options?: { reasoning?: string }) => {
      seen.push(options?.reasoning);
      return fauxAssistantMessage([fauxText(reply)]);
    };
    faux.setResponses([
      (_context, options) => {
        seen.push(options?.reasoning);
        return fauxAssistantMessage(
          [fauxToolCall("run_subagent", { model: "self", reasoning: "xhigh", task: "Add 2 and 2." })],
          { stopReason: "toolUse" },
        );
      },
      record("4"),
      record("It is 4."),
      record("[]"),
      record("A title"),
    ]);
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [
        { id: "a", name: "A", main: "faux/deep", reasoning: "max", memoryReasoning: "xhigh", pool: [] },
      ],
    });
    const db = await openSharedDatabase(join(dir.path, "bots.sqlite"));
    const manager = await BotManager.open({
      db,
      profiles,
      harnessOptions: (bot) =>
        createBotHarnessOptions({ bot, models: registry, profile: () => profiles.resolve(undefined) }),
    });
    const extractor = new MemoryExtractor({ manager, models: registry, idleMs: 0 });
    try {
      const bot = await manager.get((await manager.create("Alpha")).id);
      const sent = await bot.send("What is 2 + 2?");
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      await extractor.extract(bot.id);
      const titles = new TitleGenerator({
        models: registry,
        model: { provider: "faux", modelId: "deep" },
        reasoning: "xhigh",
      });
      await titles.generate("What is 2 + 2?");
      // Main turn (max), subagent, main follow-up (max), memory extraction, title.
      expect(seen).toEqual(["max", "high", "max", "high", "high"]);
    } finally {
      await extractor.close();
      await manager.close();
      await db.close();
    }
  });
});

describe("backgroundLevel", () => {
  it("keeps a supported level, rounds down, and names max for a max-only model", () => {
    const { registry } = models();
    const think = registry.getModel("faux", "think");
    const deep = registry.getModel("faux", "deep");
    const only = registry.getModel("faux", "only-max");
    expect(backgroundLevel(think, "medium")).toBe("medium");
    expect(backgroundLevel(think, "xhigh")).toBe("high");
    expect(backgroundLevel(deep, "xhigh")).toBe("high");
    expect(backgroundLevel(only, "medium")).toBe("max");
    expect(backgroundLevel(undefined, "low")).toBe("low");
  });
});
