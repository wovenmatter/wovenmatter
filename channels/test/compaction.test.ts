import type { CredentialStore, Message, Models } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import type { FileBlock } from "../src/attachments.ts";
import { NATIVE_COMPACTION_KIND, NativeCompaction } from "../src/compaction/context.ts";
import { compactNative, localWindow } from "../src/compaction/native.ts";
import { createChannelModels } from "../src/models.ts";

const listed = (name: string, digest: string, where: string): FileBlock => ({
  type: "text",
  text: `Attached files:\n- ${name}: ${where}`,
  source: { files: [{ name, digest }] },
});
const said = (...content: (FileBlock | { type: "text"; text: string })[]): Message => ({ role: "user", content, timestamp: 0 });

describe("compaction hook", () => {
  it("declines in the shape Pi Durable reads, so a compaction already done is not summarized again", async () => {
    const native = new NativeCompaction(() => ({}) as Models);
    const api = {
      conversationId: 1,
      taskId: 7,
      snapshot: async () => ({ covered: [], receipt: { taskId: 7, entryId: 3 } }),
    };
    const compaction = { reason: "manual", entries: [], messages: [], firstKept: 3 };
    // biome-ignore lint/suspicious/noExplicitAny: the hook's API and context, stood in for.
    const decision = await native.beforeCompact(compaction as any, api as any, {} as any);
    expect(decision).toEqual({ kind: "decline" });
  });

  it("names a file in a message its window kept where the file is on this machine", async () => {
    const digest = "a".repeat(64);
    const { text, source } = listed("site.zip", digest, `/before/${digest}`);
    const kept = (words: string) => ({ role: "user", content: [{ type: "input_text", text: "Open it" }, { type: "input_text", text: words }] });
    const output = [kept(text), { type: "compaction", encrypted_content: "opaque" }];
    const files = [{ item: 0, part: 1, source }];

    const model = { provider: "openai-codex", id: "m", api: "openai-codex-responses" };
    const route = { provider: model.provider, modelId: model.id, api: model.api, strategy: "codex-compaction-trigger", endpoint: "" };
    let sent: unknown;
    const base = {
      getModel: () => model,
      streamSimple: async (_model: unknown, _input: unknown, options: { onPayload: (payload: unknown, model: unknown) => Promise<unknown> }) => {
        sent = await options.onPayload({ input: [] }, model);
      },
    };
    const native = new NativeCompaction(() => base as unknown as Models, { locateFile: async () => `/now/${digest}` });
    native.harness.attach({
      conversation: async () => ({ context: async () => ({ head: { kind: NATIVE_COMPACTION_KIND, data: { id: "1" } } }) }),
      // biome-ignore lint/suspicious/noExplicitAny: the harness, stood in for.
    } as any);
    const state = { covered: [], active: { id: "1", route, window: { kind: "responses", output, files } }, model };
    // biome-ignore lint/suspicious/noExplicitAny: the hook's API and context, stood in for.
    const next = await native.beforeRequest({ messages: [{ role: "user", content: "Next", timestamp: 0 }] }, { conversationId: 1, snapshot: async () => state } as any, {} as any);
    await native.models().streamSimple(model as never, { messages: [...(next?.messages ?? [])] } as never);
    expect(sent).toEqual({ input: [kept(`Attached files:\n- site.zip: /now/${digest}`), output[1]] });
  });

  it("keeps apart files, and a person's own words, that read the same in the window a provider kept", async () => {
    const [a, b] = ["a".repeat(64), "b".repeat(64)];
    const missing = "not available on this machine yet";
    const typed = listed("same.pdf", a, missing).text;
    const messages = [
      said(listed("same.pdf", a, `/before/${a}`)),
      said(listed("same.pdf", b, `/before/${b}`)),
      said({ type: "text", text: typed }),
    ];
    const credentials = { read: async () => ({ type: "api_key", key: "key" }) } as unknown as CredentialStore;
    const models = createChannelModels(credentials);
    const model = models.getModels("openai")[0]!;
    const sent: string[] = [];
    /** Answers as the provider does: the latest `keep` user messages as they were, then its own item. */
    const compact = async (keep: number) => {
      const fetch = async (_url: unknown, init?: RequestInit) => {
        sent.push(String(init?.body));
        const input = JSON.parse(String(init?.body)).input.filter((item: { role?: string }) => item.role === "user");
        return Response.json({ output: [...input.slice(-keep), { type: "compaction", encrypted_content: "opaque" }] });
      };
      const outcome = await compactNative({ models, model, messages, locateFile: async () => undefined, fetch: fetch as never });
      if ("unsupported" in outcome) throw new Error(outcome.unsupported);
      const window = await localWindow(outcome.window, async (digest) => `/now/${digest}`);
      if (window.kind !== "responses") throw new Error(window.kind);
      return window.output.slice(0, -1).map((item) => (item.content as { text: string }[])[0]?.text);
    };
    const now = [a, b].map((digest) => listed("same.pdf", digest, `/now/${digest}`).text);
    expect(await compact(3)).toEqual([...now, typed]);
    expect(await compact(2)).toEqual([now[1], typed]);
    // The provider got the messages as they read, with nothing added to tell them apart.
    expect(JSON.parse(sent[0]!).input.map((item: { content: { text: string }[] }) => item.content[0]?.text)).toEqual([typed, typed, typed]);
  });

  it("never gives a summarizer a file's path on the machine a channel moved from", async () => {
    const digest = "a".repeat(64);
    const model = { provider: "local", id: "m", api: "openai-completions" };
    const asked: string[] = [];
    let fails = false;
    const models = {
      getModel: () => model,
      completeSimple: async (_model: unknown, input: { messages: Message[] }) => {
        asked.push(JSON.stringify(input.messages));
        if (fails) return { content: [], stopReason: "error", errorMessage: "away", usage: {} };
        return { content: [{ type: "text", text: "They sent a site." }], stopReason: "stop", usage: {} };
      },
    } as unknown as Models;
    const reported: unknown[] = [];
    const run = async (here: string) => {
      const native = new NativeCompaction(() => models, { locateFile: async () => here, onReport: (error) => reported.push(error) });
      native.harness.attach({
        conversation: async () => ({
          id: 1,
          agent: async () => ({}),
          context: async () => ({ messages: [] }),
          commit: async (change: (tx: unknown) => unknown) => change({ doc: async () => ({}) }),
        }),
        // biome-ignore lint/suspicious/noExplicitAny: the harness, stood in for.
      } as any);
      const messages = [said({ type: "text", text: "Look" }, listed("site.zip", digest, "/before/site"))];
      const compaction = { reason: "threshold", entries: [{ id: 2, kind: "channel.input" }], messages, firstKept: 3 };
      const api = { conversationId: 1, taskId: 7, snapshot: async () => ({ covered: [], model }) };
      // biome-ignore lint/suspicious/noExplicitAny: the hook's API and context, stood in for.
      return native.beforeCompact(compaction as any, api as any, {} as any);
    };
    // Not moved: Pi Durable's own summarizer reads the messages as they were saved.
    expect(await run("/before/site")).toBeUndefined();
    expect(asked).toEqual([]);

    expect(await run("/now/site")).toEqual({ kind: "summary", summary: "They sent a site." });
    expect(asked[0]).toContain("/now/site");
    expect(asked[0]).not.toContain("/before/");
    // One that fails is not left to that summarizer either.
    fails = true;
    expect(await run("/now/site")).toEqual({ kind: "decline" });
    expect(reported).toHaveLength(1);
  });
});
