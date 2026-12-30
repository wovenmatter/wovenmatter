import { randomUUID } from "node:crypto";
import type { CredentialStore, Message, Models } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import type { FileBlock } from "../src/attachments.ts";
import { NATIVE_COMPACTION_KIND, NativeCompaction } from "../src/compaction/context.ts";
import { compactNative, localWindow, type NativeWindow } from "../src/compaction/native.ts";
import { createChannelModels } from "../src/models.ts";

/** A message's file as the runtime saves it: a reference in the place of its path. */
const refTo = (digest: string) => `woven-file:${randomUUID()}:${digest}`;
const listed = (name: string, ref: string): FileBlock => ({ type: "text", text: `Attached files:\n- ${name}: ${ref}`, refs: [ref] });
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
    const ref = refTo(digest);
    const written = `/before/${digest} (${ref})`;
    const kept = (place: string) => ({ role: "user", content: [{ type: "input_text", text: "Open it" }, { type: "input_text", text: `- site.zip: ${place}` }] });
    const output = [kept(written), { type: "compaction", encrypted_content: "opaque" }];
    const files = { [ref]: written };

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
    expect(sent).toEqual({ input: [kept(`/now/${digest}`), output[1]] });
  });

  it("waits for no file once it is cancelled, for a provider's compaction or the window that one left", async () => {
    const [digest, other] = ["a".repeat(64), "b".repeat(64)];
    const model = { provider: "openai", id: "m", api: "openai-responses" };
    let asked = 0;
    const locateFile = () => {
      asked++;
      return new Promise<string>(() => {});
    };
    const stop = new Error("stopped");
    const compacting = new AbortController();
    const messages = [said(listed("one.pdf", refTo(digest)), listed("two.pdf", refTo(other)))];
    const compaction = compactNative({ models: {} as Models, model: model as never, messages, locateFile, signal: compacting.signal });
    expect(asked).toBe(2);
    compacting.abort(stop);
    await expect(compaction).rejects.toBe(stop);
    await expect(compactNative({ models: {} as Models, model: model as never, messages, locateFile, signal: compacting.signal })).rejects.toBe(stop);
    expect(asked).toBe(2);

    const native = new NativeCompaction(() => ({ getModel: () => model }) as unknown as Models, { locateFile });
    native.harness.attach({
      conversation: async () => ({ context: async () => ({ head: { kind: NATIVE_COMPACTION_KIND, data: { id: "1" } } }) }),
      // biome-ignore lint/suspicious/noExplicitAny: the harness, stood in for.
    } as any);
    const route = { provider: model.provider, modelId: model.id, api: model.api, strategy: "openai-responses-compact", endpoint: "" };
    const ref = refTo(digest);
    const state = { covered: [], active: { id: "1", route, window: { kind: "responses", output: [], files: { [ref]: `/before (${ref})` } } }, model };
    const answering = new AbortController();
    const request = native.beforeRequest(
      { messages: [{ role: "user", content: "Next", timestamp: 0 }] },
      // biome-ignore lint/suspicious/noExplicitAny: the hook's API and context, stood in for.
      { conversationId: 1, snapshot: async () => state } as any, { abortSignal: answering.signal } as any,
    );
    await expect.poll(() => asked).toBe(3);
    answering.abort(stop);
    await expect(request).rejects.toBe(stop);
  });

  it("names the right file in what a provider kept, whichever messages those are and however it put them", async () => {
    const [a, b] = ["a".repeat(64), "b".repeat(64)];
    // A person's own words that read just as the model reads the files.
    const typed = `Attached files:\n- same.pdf: /before/${a}`;
    const messages = [said(listed("same.pdf", refTo(a))), said(listed("same.pdf", refTo(b))), said({ type: "text", text: typed })];
    const credentials = { read: async () => ({ type: "api_key", key: "key" }) } as unknown as CredentialStore;
    const models = createChannelModels(credentials);
    const model = models.getModels("openai")[0]!;
    type Item = { role?: string; content: { type: string; text: string }[] };
    type Window = Extract<NativeWindow, { kind: "responses" }>;
    const compact = async (keep: (users: Item[]) => Item[], at: string | undefined, prior?: Window) => {
      const fetch = async (_url: unknown, init?: RequestInit) => {
        const users = (JSON.parse(String(init?.body)).input as Item[]).filter((item) => item.role === "user");
        return Response.json({ output: [...keep(users), { type: "compaction", encrypted_content: "opaque" }] });
      };
      const locateFile = async (digest: string) => at && `${at}/${digest}`;
      const outcome = await compactNative({
        models, model, messages: prior ? [] : messages, ...(prior ? { prior } : {}), locateFile, fetch: fetch as never,
      });
      if ("unsupported" in outcome || outcome.window.kind !== "responses") throw new Error("no window");
      return outcome.window;
    };
    /** What the model reads for a window on a machine that has the files, or has not yet. */
    const read = async (window: NativeWindow, at: string | undefined) => {
      const local = await localWindow(window, async (digest) => at && `${at}/${digest}`);
      return (local as Window).output.slice(0, -1).map((item) => (item as Item).content.map(({ text }) => text).join("|"));
    };
    const file = (place: string) => `Attached files:\n- same.pdf: ${place}`;
    const missing = file("not available on this machine yet");

    const all = await compact((users) => users, "/before");
    expect(await read(all, "/now")).toEqual([file(`/now/${a}`), file(`/now/${b}`), typed]);
    expect(await read(all, undefined)).toEqual([missing, missing, typed]);
    // Only the first of two that read the same but for the file, also when neither file was there yet.
    expect(await read(await compact(([first]) => [first!], "/before"), "/now")).toEqual([file(`/now/${a}`)]);
    expect(await read(await compact(([first]) => [first!], undefined), "/now")).toEqual([file(`/now/${a}`)]);
    expect(await read(await compact((users) => users.slice(2), "/before"), "/now")).toEqual([typed]);
    // Put in another order, as one message.
    const merged = await compact(([first, second, third]) => [{ role: "user", content: [third!, second!, first!].flatMap(({ content }) => content) }], "/before");
    expect(await read(merged, "/now")).toEqual([[typed, file(`/now/${b}`), file(`/now/${a}`)].join("|")]);
    // Compacted again after one move, and moved once more.
    const again = await compact((users) => users, "/now", all);
    expect(JSON.stringify(again).match(/\/before\//g)).toHaveLength(1);
    expect(await read(again, "/later")).toEqual([file(`/later/${a}`), file(`/later/${b}`), typed]);
  });
});
