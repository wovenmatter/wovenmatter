import { createModels } from "@earendil-works/pi-ai/models";
import { fauxAssistantMessage, fauxProvider, fauxText } from "@earendil-works/pi-ai/providers/faux";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HostChannel } from "../src/host/channel.ts";
import type { AccountsSummary, BotSummary, HostMethods, HostRequest } from "../src/protocol.ts";
import { echoModels, tempDir } from "./helpers.ts";
import { startTestRuntime, type TestRuntime } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

describe("the host interface", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: TestRuntime | undefined;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await app?.close();
    app = undefined;
    await dir.cleanup();
  });

  it("asks the server on the server's own connection and uses its answer", async () => {
    app = await startTestRuntime(dir.path, { models: echoModels().models });
    const server = await FakeServer.open(app.socket, {
      credentials: ({ provider }) => ({
        credential: provider === "openai" ? { type: "apiKey", key: "sk-test" } : null,
      }),
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
    });
    try {
      const { accounts } = await server.request<AccountsSummary>("settings.accounts");
      expect(accounts.find((account) => account.id === "openai")?.configured).toBe(true);
      expect(accounts.find((account) => account.id === "anthropic")?.configured).toBe(false);
      expect(server.calls("credentials")).toContainEqual({ provider: "openai" });
    } finally {
      await server.close();
    }
  });

  type Listing = HostMethods["tools.list"]["data"];
  const tool = (name: string) => ({ name, description: name, inputSchema: { type: "object", properties: {} } });

  /**
   * A runtime whose server lists Woven tools with `list`, and one bot, Ada: how often the bot has
   * asked, and a check that its next turn offers the Woven tools expected.
   */
  const withWovenTools = async (list: () => Listing) => {
    // The tools each model request offered: its system messages, replayed.
    const offered: string[][] = [];
    const faux = fauxProvider({ tokensPerSecond: 5000 });
    type System = { role: string; toolsAdded?: { name: string }[]; toolsRemoved?: { name: string }[] };
    const step = (context: unknown) => {
      const tools = new Set<string>();
      for (const message of (context as { messages: System[] }).messages) {
        if (message.role !== "system") continue;
        for (const tool of message.toolsRemoved ?? []) tools.delete(tool.name);
        for (const tool of message.toolsAdded ?? []) tools.add(tool.name);
      }
      offered.push([...tools]);
      return fauxAssistantMessage([fauxText("ok")]);
    };
    faux.setResponses(Array.from({ length: 40 }, () => step));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => ({ bots: {}, forum: 0 }),
      "mirror.bot": () => ({}),
      "mirror.forum": () => ({}),
      "mirror.purge": () => ({}),
      "tools.list": () => list(),
    });
    const { bot } = await server.request<{ bot: BotSummary }>("bots.create", { name: "Ada" });
    const asked = () => server.calls("tools.list").filter((call) => call.botId === bot.id).length;
    const turn = async () => {
      const before = offered.length;
      await server.request("message.send", { botId: bot.id, text: "again" });
      await vi.waitFor(() => expect(offered.length).toBeGreaterThan(before), { timeout: 5000 });
      return (offered.at(-1) ?? []).filter((name) => name.startsWith("woven_"));
    };
    // The list is installed once its reply arrives, so a turn may start just before.
    const offers = (expected: string[]) =>
      vi.waitFor(async () => expect(await turn()).toEqual(expected), { timeout: 5000, interval: 50 });
    return { server, bot, asked, offers };
  };

  it("offers a bot the Woven tools the server lists, again when the server says they changed", async () => {
    let listing: Listing = { allowed: true, instructions: "", tools: [tool("list_places")] };
    const { server, asked, offers } = await withWovenTools(() => listing);
    try {
      await vi.waitFor(() => expect(asked()).toBe(1), { timeout: 5000 });
      await offers(["woven_list_places"]);

      listing = { allowed: true, instructions: "", tools: [tool("list_places"), tool("computer")] };
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(2), { timeout: 5000 });
      await offers(["woven_list_places", "woven_computer"]);

      listing = { allowed: false };
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(3), { timeout: 5000 });
      await offers([]);
    } finally {
      await server.close();
    }
  });

  it("asks again after a failed list, and a closed harness asks for nothing more", async () => {
    let failing = true;
    const { server, bot, asked, offers } = await withWovenTools(() => {
      if (failing) throw new Error("library busy");
      return { allowed: true, instructions: "", tools: [tool("list_places")] };
    });
    try {
      await vi.waitFor(() => expect(asked()).toBe(1), { timeout: 5000 });
      failing = false;
      await vi.waitFor(() => expect(asked()).toBe(2), { timeout: 5000 });
      await offers(["woven_list_places"]);

      // A list that fails after one was installed leaves nothing offered until one succeeds.
      failing = true;
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(3), { timeout: 5000 });
      await offers([]);
      failing = false;
      await offers(["woven_list_places"]);

      // Deleting the bot closes its harness; restoring and using it opens a new one.
      await server.request("bots.delete", { botId: bot.id });
      await server.request("bots.restore", { botId: bot.id });
      await offers(["woven_list_places"]);
      const before = asked();
      await server.request("tools.refresh");
      await vi.waitFor(() => expect(asked()).toBe(before + 1), { timeout: 5000 });
      await new Promise((resolve) => setTimeout(resolve, 200));
      expect(asked()).toBe(before + 1);
    } finally {
      await server.close();
    }
  });

  it("fails a request the server refuses, with the server's message", async () => {
    const channel = new HostChannel();
    channel.attach((request) =>
      queueMicrotask(() => channel.deliver({ type: "host.error", id: request.id, message: "No such bot." })),
    );
    await expect(channel.call("git.setup", { botId: "x" })).rejects.toThrow("No such bot.");
  });

  it("fails plainly with no server, without an answer in time, and when the server goes away", async () => {
    const channel = new HostChannel({ timeoutMs: 50 });
    await expect(channel.call("tools.access", { botId: "x" })).rejects.toThrow(
      "The Woven server is not connected.",
    );
    const sent: HostRequest[] = [];
    const detach = channel.attach((request) => sent.push(request));
    await expect(channel.call("tools.access", { botId: "x" })).rejects.toThrow(/did not answer tools.access in time/);
    const waiting = channel.call("tools.access", { botId: "y" });
    detach();
    await expect(waiting).rejects.toThrow("The Woven server disconnected.");
    expect(sent.map((request) => request.method)).toEqual(["tools.access", "tools.access"]);
  });
});
