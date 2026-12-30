import type { Models } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import { type FileBlock, windowFiles } from "../src/attachments.ts";
import { NATIVE_COMPACTION_KIND, NativeCompaction } from "../src/compaction/context.ts";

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
    const text = `Attached files:\n- site.zip: /before/${digest}`;
    const block: FileBlock = { type: "text", text, source: { files: [{ name: "site.zip", digest }] } };
    const kept = (words: string) => ({ role: "user", content: [{ type: "input_text", text: "Open it" }, { type: "input_text", text: words }] });
    const output = [kept(text), { type: "compaction", encrypted_content: "opaque" }];
    const files = windowFiles(output, [block]);
    expect(files).toEqual([{ item: 0, part: 1, source: block.source }]);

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
});
