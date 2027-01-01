import { spawn, spawnSync } from "node:child_process";
import { chmod, mkdir, readdir, rm, writeFile } from "node:fs/promises";
import { delimiter, join } from "node:path";
import { createModels } from "@earendil-works/pi-ai/models";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { claudeAgentProvider, claudeRequest, MAX_EXTRA_BODY } from "../src/claude/provider.ts";
import { ClaudeAgentRuntime, type ClaudeSdkQuery, claudeExecutable } from "../src/claude/runtime.ts";
import { runs, updating, useClaude } from "../src/claude/use.ts";
import { NATIVE_KEY, ServerCredentials } from "../src/host/credentials.ts";
import { FileModelsStore, newestFirst } from "../src/model-catalog.ts";
import { claudeFacts, claudeModelName } from "../src/claude/window.ts";
import { tempDir } from "./helpers.ts";

describe("the installed Claude Code", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  it("is the first executable claude on PATH, or a clear error", async () => {
    const none = join(dir.path, "none");
    const plain = join(dir.path, "plain");
    const installed = join(dir.path, "installed");
    for (const folder of [none, plain, installed]) await mkdir(folder);
    await writeFile(join(plain, "claude"), "");
    await writeFile(join(installed, "claude"), "#!/bin/sh\n");
    await chmod(join(installed, "claude"), 0o755);
    expect(claudeExecutable([none, plain, installed].join(delimiter))).toBe(join(installed, "claude"));
    expect(() => claudeExecutable([none, plain].join(delimiter))).toThrow("Claude Code is not installed on this machine.");
  });

  it("shows each use while it lasts, and waits while a server here replaces it", async () => {
    const folder = join(dir.path, "updates");
    const mark = join(folder, `claude.updating.${process.pid}.a`);
    const uses = async () => (await readdir(folder)).filter((name) => name.startsWith(`claude.use.${process.pid}.`));
    const first = await useClaude({ folder });
    expect(await uses()).toHaveLength(1);
    first();
    expect(await uses()).toEqual([]);
    await writeFile(mark, "");
    let end: (() => void) | undefined;
    const start = useClaude({ folder }).then((ended) => {
      end = ended;
    });
    await new Promise((resolve) => setTimeout(resolve, 400));
    expect(end).toBeUndefined();
    expect(await uses()).toEqual([]);
    await rm(mark);
    await start;
    expect(await uses()).toHaveLength(1);
    end?.();
    // A mark left by a server that is gone holds nothing.
    for (const gone of ["999999999", "-999999999"]) await writeFile(join(folder, `claude.updating.${gone}.a`), "");
    (await useClaude({ folder }))();
  });

  describe("with another process group here", () => {
    let id: number;
    let child: ReturnType<typeof spawn>;
    beforeEach(() => {
      child = spawn("/bin/sleep", ["20"], { detached: true, stdio: "ignore" });
      id = child.pid ?? 0;
    });
    afterEach(() => {
      child.kill("SIGKILL");
    });

    it("is not held by what has ended and only waits for its parent, and is by what nobody can tell", async () => {
      const proc = join(dir.path, "proc");
      // As Linux lists them: each process's state, group and number of threads.
      const list = async (listed: [number, string, number, number][]) => {
        await rm(proc, { recursive: true, force: true });
        for (const [pid, state, of, threads] of [[1, "S", 1, 1] as const, ...listed]) {
          for (let thread = 0; thread < threads; thread++) await mkdir(join(proc, `${pid}/task/${pid + thread}`), { recursive: true });
          await writeFile(join(proc, `${pid}/stat`), `${pid} (a) S 1 (b) ${state} 1 ${of} 0 0`);
        }
      };
      const cases: [[number, string, number, number][], boolean, boolean][] = [
        [[[id, "Z", id, 1]], false, false],
        [[[id, "Z", id, 1], [id + 1, "Z", id, 1], [id + 2, "S", 7, 1]], false, false],
        [[[id, "Z", id, 1], [id + 1, "S", id, 1]], false, true],
        // Its first thread has ended and others go on.
        [[[id, "Z", id, 3]], true, true],
        [[[id, "S", id, 1]], true, true],
        // It answers a signal and is not in the list.
        [[[id + 1, "Z", 7, 1]], true, true],
      ];
      for (const [listed, one, all] of cases) {
        await list(listed);
        expect([runs(id, proc), runs(-id, proc)], JSON.stringify(listed)).toEqual([one, all]);
      }
      // Where others' processes are hidden, and without any list.
      await list([[id, "Z", id, 1]]);
      await rm(join(proc, "1"), { recursive: true });
      expect([runs(-id, proc), runs(-id, join(proc, "missing"))]).toEqual([true, true]);
    });

    it("is never freed by a server that dies as it hands an update to its updater", () => {
      const dead = `claude.updating.${spawnSync("/usr/bin/true").pid}.a`;
      const looks = [[dead], [dead, `claude.updating.-${id}.a`]];
      // The updater's mark comes just after the first look.
      expect(updating(dir.path, () => (looks.length > 1 ? looks.shift() : looks[0]) ?? [])).toBe(true);
      expect(updating(dir.path, () => [dead])).toBe(false);
      for (const holder of ["-2147483648", "2147483648", "-99999999999999999999", "0", "1", "-1", "", "x"]) {
        expect(updating(dir.path, () => [`claude.updating.${holder}.a`]), holder).toBe(true);
      }
    });
  });

  it("stops waiting for an update, and starts nothing, once its request is given up on", async () => {
    const folder = join(dir.path, "updates");
    const mark = join(folder, `claude.updating.${process.pid}.a`);
    const ran = join(dir.path, "ran");
    await mkdir(folder);
    await writeFile(mark, "");
    await writeFile(join(dir.path, "claude"), `#!/bin/sh\necho x >> '${ran}'\n`);
    await chmod(join(dir.path, "claude"), 0o755);
    vi.stubEnv("WOVEN_CLI_UPDATES", folder);
    vi.stubEnv("PATH", dir.path + delimiter + process.env.PATH);
    try {
      const runtime = new ClaudeAgentRuntime({ directory: dir.path });
      const waiting = new AbortController();
      const query = () => runtime.query({ prompt: (async function* () {})(), options: { abortController: waiting } });
      const started = Date.now();
      setTimeout(() => waiting.abort(), 300);
      await expect(query()).rejects.toMatchObject({ name: "AbortError" });
      expect(Date.now() - started).toBeLessThan(2000);
      // Nor does one begin that was given up on before, with nothing to wait for.
      await rm(mark);
      await expect(query()).rejects.toMatchObject({ name: "AbortError" });
      expect(await readdir(folder)).toEqual([]);
      await expect(readdir(dir.path)).resolves.not.toContain("ran");
    } finally {
      vi.unstubAllEnvs();
    }
  });
});

describe("channels' Claude subscription", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(async () => {
    await dir.cleanup();
  });

  it("runs Claude Code with its own sign-in, as Pi Durable does", () => {
    const runtime = new ClaudeAgentRuntime({ directory: dir.path });
    const env = runtime.environment({
      PATH: "/bin",
      CLAUDE_CONFIG_DIR: "/somewhere",
      ANTHROPIC_API_KEY: "sk-ant-api",
      ANTHROPIC_BASE_URL: "https://example.invalid",
      CLAUDECODE: "1",
      CLAUDE_CODE_ENTRYPOINT: "cli",
      CLAUDE_CODE_OAUTH_TOKEN: "sk-ant-oat-token",
    });
    expect(env.CLAUDE_CONFIG_DIR).toBe("/somewhere");
    expect(env.PATH).toBe("/bin");
    for (const name of ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_OAUTH_TOKEN"]) {
      expect(env[name]).toBeUndefined();
    }
  });

  it("lists the models Claude Code offers, asks it only when none are stored, and keeps them", async () => {
    let asked = 0;
    const listed = [
      { value: "default", displayName: "Default (recommended)", resolvedModel: "claude-opus-5-5", supportedEffortLevels: ["low", "high", "max"] },
      { value: "opus", displayName: "Opus", resolvedModel: "claude-opus-5-5", supportedEffortLevels: ["low", "high", "max"] },
      { value: "haiku", displayName: "Haiku", resolvedModel: "claude-haiku-5-5" },
    ];
    const query: ClaudeSdkQuery = () => {
      asked += 1;
      return Object.assign((async function* () {})(), { supportedModels: async () => listed });
    };
    const store = new FileModelsStore(join(dir.path, "provider-models"));
    const credentials = new ServerCredentials(async () => ({ credential: { type: "native" } }));
    const make = () => {
      const claude = claudeAgentProvider({ directory: join(dir.path, "claude"), query });
      const models = createModels({ credentials, modelsStore: store });
      models.setProvider(claude.provider);
      return models;
    };
    const first = make();
    expect(first.getModels("claude-subscription")).toEqual([]);
    await first.refresh({ allowNetwork: true });
    expect(first.getModels("claude-subscription").map((model) => [model.id, model.name])).toEqual([
      ["default", "Default (recommended)"],
      ["opus", "Opus 5.5"],
      ["haiku", "Haiku 5.5"],
    ]);
    expect(first.getModel("claude-subscription", "opus")?.thinkingLevelMap).toMatchObject({ low: "low", max: "max", medium: null });
    expect(asked).toBe(1);

    // Stored: a new process lists them without starting Claude Code; a forced refresh asks again.
    const second = make();
    await second.refresh({ allowNetwork: true });
    expect(second.getModels("claude-subscription")).toHaveLength(3);
    expect(asked).toBe(1);
    await second.refresh({ allowNetwork: true, force: true });
    expect(asked).toBe(2);
  });

  it("never runs without Claude Code's sign-in marker", async () => {
    const query: ClaudeSdkQuery = () => {
      throw new Error("Claude Code must not start");
    };
    const { provider } = claudeAgentProvider({ directory: join(dir.path, "claude"), query });
    const model = { id: "opus", api: "claude-agent-sdk", provider: "claude-subscription" } as never;
    const reply = await provider
      .stream(model, { messages: [{ role: "user", content: "hi", timestamp: 0 }] } as never, { apiKey: "sk-ant-oat-token" } as never)
      .result();
    expect(reply.errorMessage).toMatch(/No Claude connection/);
    expect(NATIVE_KEY).toBe("woven-native");
  });

  it("shows Claude each tool under the channel's own name, and takes calls back under it", async () => {
    let seen: { options: Record<string, unknown>; frames: unknown[] } | undefined;
    const query: ClaudeSdkQuery = ({ prompt, options }) => {
      const events = (async function* () {
        const frames: unknown[] = [];
        for await (const frame of prompt) {
          frames.push(frame);
          if (frame.shouldQuery === false) yield { type: "result", subtype: "success", num_turns: 0 };
        }
        seen = { options, frames };
        yield {
          type: "assistant",
          parent_tool_use_id: null,
          message: {
            id: "msg_2",
            stop_reason: "tool_use",
            content: [{ type: "tool_use", id: "toolu_2", name: "run_subagent", input: { task: "look" } }],
          },
        };
        yield { type: "result", subtype: "error_max_turns", is_error: true };
      })();
      return events;
    };
    const { provider } = claudeAgentProvider({ directory: join(dir.path, "claude"), query });
    const model = { id: "opus", api: "claude-agent-sdk", provider: "claude-subscription" } as never;
    const tool = (name: string) => ({ name, description: `${name} tool`, parameters: { type: "object", properties: {} } });
    const messages = [
      { role: "system", content: "", toolsAdded: [tool("run_subagent"), tool("read")], timestamp: 0 },
      { role: "user", content: "hi", timestamp: 0 },
      {
        role: "assistant",
        content: [{ type: "toolCall", id: "toolu_1", name: "read", arguments: { path: "a" } }],
        api: "claude-agent-sdk",
        provider: "claude-subscription",
        model: "opus",
        usage: {},
        stopReason: "toolUse",
        timestamp: 0,
      },
      { role: "toolResult", toolCallId: "toolu_1", toolName: "read", content: [{ type: "text", text: "a" }], isError: false, timestamp: 0 },
    ];
    const reply = await provider.stream(model, { messages } as never, { apiKey: NATIVE_KEY } as never).result();
    expect(reply.errorMessage).toBeUndefined();
    expect(reply.stopReason).toBe("toolUse");
    expect(reply.content).toEqual([{ type: "toolCall", id: "toolu_2", name: "run_subagent", arguments: { task: "look" } }]);
    expect(seen?.options.mcpServers).toEqual({});
    const body = JSON.parse(String((seen?.options.env as Record<string, string>).CLAUDE_CODE_EXTRA_BODY));
    expect(body.tools.map((entry: { name: string }) => entry.name)).toEqual(["run_subagent", "read"]);
    expect(body.tools[0].input_schema).toEqual({ type: "object", properties: {} });
    expect(JSON.stringify(seen?.frames)).toContain('"name":"read"');
    expect(JSON.stringify(seen?.frames)).not.toContain("mcp__");
  });

  it("repeats the conversation up to the last request's cache breakpoint, and counts the reply's real output", async () => {
    const sent: { prompt: string; ttl: string | undefined; frames: string }[] = [];
    const query: ClaudeSdkQuery = ({ prompt, options }) =>
      (async function* () {
        const frames: unknown[] = [];
        for await (const frame of prompt) {
          frames.push(frame.message);
          if (frame.shouldQuery === false) yield { type: "result", subtype: "success", num_turns: 0 };
        }
        sent.push({
          prompt: (options.systemPrompt as { prompt: string }).prompt,
          ttl: (options.env as Record<string, string>).CLAUDE_CODE_PROMPT_CACHE_TTL,
          frames: JSON.stringify(frames),
        });
        // Claude Code repeats the reply's opening usage on its assistant frames; the close has the output.
        const usage = { input_tokens: 3, output_tokens: 1, cache_read_input_tokens: 40 };
        const partial = (event: object) => ({ type: "stream_event", parent_tool_use_id: null, event });
        yield partial({ type: "message_start", message: { id: "msg_1", usage } });
        yield {
          type: "assistant",
          parent_tool_use_id: null,
          message: { id: "msg_1", usage, content: [{ type: "tool_use", id: "toolu_1", name: "read", input: {} }] },
        };
        yield partial({ type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 57 } });
        yield { type: "result", subtype: "error_max_turns", is_error: true };
      })();
    const { provider } = claudeAgentProvider({ directory: join(dir.path, "claude"), query });
    const model = { id: "opus", api: "claude-agent-sdk", provider: "claude-subscription" } as never;
    const messages: unknown[] = [
      {
        role: "system",
        content: "You are Scout.",
        sections: { memory: "<memory>\nnothing yet\n</memory>" },
        toolsAdded: [{ name: "read", description: "read", parameters: { type: "object", properties: {} } }],
        timestamp: 0,
      },
      { role: "user", content: "hi", timestamp: 0 },
    ];
    const step = () => provider.stream(model, { messages: [...messages] } as never, { apiKey: NATIVE_KEY } as never).result();
    const reply = await step();
    expect(reply.usage).toMatchObject({ input: 3, output: 57, cacheRead: 40 });
    messages.push(
      reply,
      { role: "toolResult", toolCallId: "toolu_1", toolName: "read", content: [{ type: "text", text: "a" }], isError: false, timestamp: 0 },
      // New memory arrives as a later system message. In the prompt, it would change the head of the request.
      { role: "system", content: "", sections: { memory: "<memory>\nlikes tea\n</memory>" }, timestamp: 0 },
    );
    const answer = await step();
    messages.push({ ...answer, content: [{ type: "text", text: "Noted." }] }, { role: "user", content: "thanks", timestamp: 0 });
    await step();
    const [first, second, third] = sent as [(typeof sent)[number], (typeof sent)[number], (typeof sent)[number]];
    const mark = ',"cache_control":{"type":"ephemeral","ttl":"1h"}';
    const end = '{"type":"text","text":"<system-reminder>End of tool results.</system-reminder>"';
    expect(first.ttl).toBe("1h");
    // A first message has no reply before it to mark.
    expect(first.frames).not.toContain(mark);
    expect(second.frames.split(mark)).toHaveLength(2);
    // The breakpoint is right after the tool results, which lead their turn.
    expect(second.frames).toContain(`"is_error":false},${end}${mark}},{"type":"text","text":"<system-reminder>`);
    expect(second.frames).toContain("likes tea");
    // The next request repeats everything up to it.
    const until = (frames: string) => frames.slice(0, frames.indexOf(mark));
    expect(third.frames.startsWith(until(second.frames))).toBe(true);
    // Before a user's message, it is on the reply.
    expect(third.frames.split(mark)).toHaveLength(2);
    expect(third.frames).toContain(`"type":"text","text":"Noted."${mark}}`);
    expect(second.prompt).toBe(first.prompt);
  });

  it("refuses a tool list too large for Claude Code's environment, with a clear error", () => {
    const model = { id: "opus", api: "claude-agent-sdk", provider: "claude-subscription" } as never;
    const tool = (name: string, size: number) => ({ name, description: "x".repeat(size), parameters: { type: "object", properties: {} } });
    const messages = (size: number) =>
      [
        { role: "system", content: "", toolsAdded: [tool("a", size), tool("b", size)], timestamp: 0 },
        { role: "user", content: "hi", timestamp: 0 },
      ] as never;
    expect(claudeRequest(messages(1000), model).extraBody.length).toBeLessThan(MAX_EXTRA_BODY);
    expect(() => claudeRequest(messages(MAX_EXTRA_BODY / 2), model)).toThrow(/too large to send through Claude Code/);
  });
});

describe("Claude's context windows", () => {
  it("offer every window a model has, and ask Claude Code for a 4.6 model's million by name", () => {
    const windows = (value: string, resolvedModel?: string) => {
      const { contextWindow, contextWindows } = claudeFacts({ value, ...(resolvedModel ? { resolvedModel } : {}) });
      return [contextWindow, contextWindows];
    };
    expect(windows("opus", "claude-opus-5-5")).toEqual([400_000, [400_000, 1_000_000]]);
    expect(windows("claude-opus-4-6")).toEqual([200_000, [200_000, 1_000_000]]);
    expect(windows("claude-haiku-4-5-20251001")).toEqual([200_000, []]);
    expect(claudeModelName({ id: "claude-opus-4-6", contextWindow: 1_000_000 })).toBe("claude-opus-4-6[1m]");
    expect(claudeModelName({ id: "claude-opus-4-6", contextWindow: 200_000 })).toBe("claude-opus-4-6");
    expect(claudeModelName({ id: "opus", contextWindow: 1_000_000 })).toBe("opus");
  });

  it("clears a provider's usage limits when its credential changes", async () => {
    let key = "first";
    const changed: string[] = [];
    const credentials = new ServerCredentials(
      async () => ({ credential: { type: "apiKey", key } }),
      (provider) => changed.push(provider),
    );
    await credentials.read("anthropic");
    credentials.invalidate("anthropic");
    await credentials.read("anthropic");
    expect(changed).toEqual([]);
    key = "second";
    credentials.invalidate("anthropic");
    await credentials.read("anthropic");
    expect(changed).toEqual(["anthropic"]);
  });
});

describe("channels' model lists", () => {
  it("are newest first, Default on top, by an alias's name when its id has no version", () => {
    const listed = [
      ["default", "Default (recommended)"],
      ["claude-opus-4-5-20251101", "Opus 4.5"],
      ["gpt-6", "GPT-6"],
      ["opus", "Opus 5.5"],
      ["claude-fable-5-2[1m]", "Fable 5.2"],
      ["gpt-6.2-sol", "GPT-6.2 Sol"],
      ["gpt-6.1", "GPT-6.1"],
    ].map(([id, name]) => ({ id: id as string, name: name as string }));
    expect(newestFirst(listed).map((model) => model.id)).toEqual([
      "default",
      "gpt-6.2-sol",
      "gpt-6.1",
      "gpt-6",
      "opus",
      "claude-fable-5-2[1m]",
      "claude-opus-4-5-20251101",
    ]);
  });
});
