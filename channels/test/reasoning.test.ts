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
import { createChannelHarnessOptions } from "../src/agent.ts";
import { ChannelManager } from "../src/channels.ts";
import { MemoryExtractor } from "../src/memory.ts";
import { ProfileStore } from "../src/profiles.ts";
import type { ProfilesList } from "../src/protocol.ts";
import { parseSettings } from "../src/settings/store.ts";
import { poolSection } from "../src/subagent.ts";
import { openSharedDatabase } from "../src/storage/database.ts";
import { echoModels, tempDir } from "./helpers.ts";
import { startTestRuntime } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

const ctx = BACKGROUND_CONTEXT;

/** A faux provider with a reasoning model ("think", minimal…high). */
function models() {
  const faux = fauxProvider({
    tokensPerSecond: 5000,
    models: [{ id: "think", reasoning: true }],
  });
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

  it("sets onboarding's pick on the default as it is then, keeping edits saved just before", async () => {
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [
        { id: "a", name: "A", reasoning: "high", memoryReasoning: "medium", fallbacks: [], pool: [] },
        { id: "b", name: "B", main: "faux/think", reasoning: "low", memoryReasoning: "medium", pool: [] },
      ],
    });
    const edit = profiles.save({ id: "b", name: "B", main: "faux/think", guidance: "Be brief.", pool: [] });
    const switched = profiles.setDefault("b");
    const picked = profiles.setDefaultMain("faux/other");
    await Promise.all([edit, switched]);
    expect(await picked).toMatchObject({ id: "b", main: "faux/other", guidance: "Be brief." });
    expect(profiles.get("a")?.main).toBeUndefined();
  });

  it("checks only onboarding's pick, not models that have left the catalog since", async () => {
    const known = new Set(["faux/old", "faux/pool", "faux/new"]);
    const profiles = new ProfileStore(
      {
        defaultId: "a",
        profiles: [{ id: "a", name: "A", main: "faux/old", reasoning: "high", memoryReasoning: "medium", fallbacks: ["faux/new"], pool: [{ model: "faux/pool", useFor: "" }] }],
      },
      {
        checkModel: (ref) => {
          if (!known.has(ref)) throw new Error(`unknown model "${ref}"`);
        },
      },
    );
    known.delete("faux/old");
    known.delete("faux/pool");
    await expect(profiles.setDefaultMain("faux/gone")).rejects.toThrow('unknown model "faux/gone"');
    const picked = await profiles.setDefaultMain("faux/new");
    expect(picked).toMatchObject({ main: "faux/new", pool: [{ model: "faux/pool" }] });
    expect(picked.fallbacks).toBeUndefined();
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
    const db = await openSharedDatabase(join(dir.path, "channels.sqlite"));
    const manager = await ChannelManager.open({
      db,
      profiles,
      harnessOptions: (channel, self) =>
        createChannelHarnessOptions({
          channel,
          models: registry,
          profile: () => profiles.resolve(self.assignedProfile(channel.id)),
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
          [fauxToolCall("run_subagent", { model: "self", reasoning: "max", task: "Add 2 and 2." })],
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
    const db = await openSharedDatabase(join(dir.path, "channels.sqlite"));
    const subagents: (string | undefined)[] = [];
    const manager = await ChannelManager.open({
      db,
      profiles,
      harnessOptions: (channel) =>
        createChannelHarnessOptions({
          channel,
          models: registry,
          profile: () => profiles.resolve(undefined),
          onSubagent: (event) => {
            if (event.phase === "start") subagents.push(event.reasoning);
          },
        }),
    });
    try {
      const channel = await manager.get((await manager.create("Alpha")).id);
      const sent = await channel.send("What is 2 + 2?");
      await expect(sent.submission.wait(ctx)).resolves.toMatchObject({ status: "done" });
      // Main turn, the subagent, the main turn's follow-up.
      expect(seen).toEqual(["medium", "max", "medium"]);
      expect(subagents).toEqual(["max"]);
    } finally {
      await manager.close();
      await db.close();
    }
  });

  it("runs memory extraction at the profile's memory level", async () => {
    const { faux, registry } = models();
    const seen: (string | undefined)[] = [];
    const extraction = (_context: unknown, options?: { reasoning?: string }) => {
      seen.push(options?.reasoning);
      return fauxAssistantMessage([fauxText("[]")]);
    };
    faux.setResponses([
      () => fauxAssistantMessage([fauxText("Noted.")]),
      extraction,
      () => fauxAssistantMessage([fauxText("Noted again.")]),
      extraction,
    ]);
    const profiles = new ProfileStore({
      defaultId: "a",
      profiles: [
        { id: "a", name: "A", main: "faux/think", reasoning: "high", memoryReasoning: "medium", pool: [] },
      ],
    });
    const db = await openSharedDatabase(join(dir.path, "channels.sqlite"));
    const manager = await ChannelManager.open({
      db,
      profiles,
      harnessOptions: (channel) =>
        createChannelHarnessOptions({ channel, models: registry, profile: () => profiles.resolve(undefined) }),
    });
    const extractor = new MemoryExtractor({ manager, models: registry, idleMs: 0 });
    try {
      const channel = await manager.get((await manager.create("Alpha")).id);
      await (await channel.send("I like tea.")).submission.wait(ctx);
      await extractor.extract(channel.id);

      await profiles.save({ id: "a", name: "A", main: "faux/think", memoryReasoning: "max" });
      await (await channel.send("I like green tea.")).submission.wait(ctx);
      await extractor.extract(channel.id);

      expect(seen).toEqual(["medium", "max"]);
    } finally {
      await extractor.close();
      await manager.close();
      await db.close();
    }
  });

  it("does not recommend max for subagents", async () => {
    const { registry } = models();
    const section = await poolSection(
      { id: "a", name: "A", main: "faux/think", reasoning: "high", memoryReasoning: "medium", pool: [] },
      "faux/think",
      { models: () => registry },
    );
    const guidance = section.split("\n").find((line) => line.startsWith("Reasoning:"));
    expect(guidance).toContain("xhigh only for the hardest problems");
    expect(guidance).not.toMatch(/\bmax\b/);
  });
});

describe("memory extraction reasoning settings", () => {
  it("gives a new profile medium, keeps the level on a save without one and accepts every level", async () => {
    const profiles = new ProfileStore({ defaultId: "a", profiles: [] });
    const created = await profiles.save({ id: "a", name: "A" }, { create: true });
    expect(created.memoryReasoning).toBe("medium");
    await profiles.save({ id: "a", name: "A", memoryReasoning: "max" });
    await profiles.save({ id: "a", name: "A" });
    expect(profiles.get("a")?.memoryReasoning).toBe("max");
    await expect(profiles.save({ id: "a", name: "A", memoryReasoning: "off" })).rejects.toThrow(
      /memory extraction reasoning/,
    );
  });

  it("reads stored profiles without a memory level as medium", () => {
    const settings = parseSettings({ profiles: { a: { name: "A" } } });
    expect(settings.profiles.a?.memoryReasoning).toBe("medium");
    expect(parseSettings({}).profiles.default?.memoryReasoning).toBe("medium");
  });

  it("saves and lists the level over the wire", async () => {
    const dir = await tempDir();
    const app = await startTestRuntime(dir.path, { models: echoModels().models });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const listed = await server.request<ProfilesList>("profiles.list");
      const current = listed.profiles[0];
      expect(current?.memoryReasoning).toBe("medium");
      const saved = await server.request<ProfilesList>("profiles.save", {
        profile: { id: current?.id, name: current?.name, main: current?.main, pool: [], memoryReasoning: "high" },
      });
      expect(saved.profiles[0]?.memoryReasoning).toBe("high");
    } finally {
      await server.close();
      await app.close();
      await dir.cleanup();
    }
  });
});
