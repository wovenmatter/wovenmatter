import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { BACKGROUND_CONTEXT, type Context, withAbortSignal } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  type FauxResponseStep,
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import type { EntryRecord } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { LocalChannelEnvironment } from "../src/env.ts";
import { HostLink } from "../src/host/link.ts";
import { mirrorItems } from "../src/mirror.ts";
import type {
  AccountsSummary,
  ChannelSummary,
  HostMethods,
  HostRequest,
  MirrorChannel,
  Replies,
} from "../src/protocol.ts";
import { type DisplayEntry, displayEntry } from "../src/transcript.ts";
import { fileRefs } from "../src/attachments.ts";
import { wovenTools } from "../src/woven-tools.ts";
import { echoModels, tempDir } from "./helpers.ts";
import { startTestRuntime, testSettings, type TestRuntime } from "./runtime.ts";
import { FakeServer, type HostHandlers } from "./ws-client.ts";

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
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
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

  it("replies to the sending channel's thread by default and can explicitly choose its main chat", async () => {
    const { models, faux } = echoModels();
    app = await startTestRuntime(dir.path, { models });
    const ada = await app.manager.get((await app.manager.create("Ada")).id);
    const grace = await app.manager.get((await app.manager.create("Grace")).id);
    const ctx = BACKGROUND_CONTEXT;
    const fork = async (channel: typeof ada) => {
      const { conversation, submission } = await channel.send("Start here.");
      await submission.wait(ctx);
      const entry = (await conversation.entries({ order: "descending" }, 1, undefined, ctx)).items[0];
      if (!entry) throw new Error("no message to fork from");
      return channel.fork({ entryId: entry.id });
    };
    const thread = await fork(ada);
    const graceThread = await fork(grace);
    await app.manager.registry.setThreadTitle(ada.id, thread.conversationId, "Build changes");

    faux.setResponses(Array.from({ length: 16 }, () => (context) => {
      const last = context.messages.at(-1);
      if (last?.role === "user") {
        const text = JSON.stringify(last.content);
        if (text.includes("Ask Grace.")) {
          return fauxAssistantMessage([fauxToolCall("message_channel", {
            channelID: grace.id, threadID: graceThread.conversationId, text: "Check the build.",
          })], { stopReason: "toolUse" });
        }
        if (text.includes("Check the build.")) {
          return fauxAssistantMessage([fauxToolCall("message_channel", {
            channelID: ada.id, text: "The build passed.",
          })], { stopReason: "toolUse" });
        }
        if (text.includes("Update Ada's main chat.")) {
          return fauxAssistantMessage([fauxToolCall("message_channel", {
            channelID: ada.id, mainChat: true, text: "Available for review.",
          })], { stopReason: "toolUse" });
        }
      }
      return fauxAssistantMessage([fauxText("OK")]);
    }));

    await (await ada.send("Ask Grace.", thread.conversationId)).submission.wait(ctx);
    await (await grace.conversation(graceThread.conversationId)).waitForIdle(ctx);
    await (await ada.conversation(thread.conversationId)).waitForIdle(ctx);
    const inputs = async (channel: typeof ada, id: number) => {
      const messages: string[] = [];
      for await (const entry of channel.ownEntries(id)) {
        const shown = displayEntry(entry);
        if (shown?.role === "user") messages.push(shown.text);
      }
      return messages;
    };
    expect((await inputs(grace, graceThread.conversationId)).at(-1)).toContain(
      `in its thread “Build changes” (conversation ${thread.conversationId})`,
    );
    expect((await inputs(ada, thread.conversationId)).at(-1)).toContain("The build passed.");
    // The chat and the library copy say which channel's chat it came from.
    const received: EntryRecord[] = [];
    for await (const entry of grace.ownEntries(graceThread.conversationId)) {
      if (entry.kind === "channel.input") received.push(entry);
    }
    const from = { name: "Ada", channelId: ada.id, conversationId: thread.conversationId };
    expect(received.map((entry) => displayEntry(entry)?.from)).toEqual([from]);
    expect(mirrorItems(received).items.map(({ item }) => item.from)).toEqual([from]);
    const adaMain = await ada.main();
    expect(await inputs(ada, adaMain.id)).toEqual(["Start here."]);

    await (await grace.send("Update Ada's main chat.", graceThread.conversationId)).submission.wait(ctx);
    await adaMain.waitForIdle(ctx);
    expect((await inputs(ada, adaMain.id)).at(-1)).toContain("Available for review.");
    expect((await inputs(ada, thread.conversationId)).at(-1)).toContain("The build passed.");

    // The Woven MCP's runtime request uses the same destination validation.
    const server = await FakeServer.open(app.socket);
    try {
      await server.request("thread.delete", { channelId: ada.id, conversationId: thread.conversationId });
      // Nothing is left to read or export.
      await expect(server.request("conversation.history", {
        channelId: ada.id, conversationId: thread.conversationId, beforeEntryId: Number.MAX_SAFE_INTEGER,
      })).rejects.toThrow(/no thread/);
      const request = { channelId: ada.id, conversationId: thread.conversationId, text: "Session report." };
      await expect(server.request("message.send", { ...request, routing: "thread" })).rejects.toThrow(/no thread/);
      await expect(server.request<Replies["message.send"]>("message.send", { ...request, routing: "reply" }))
        .resolves.toMatchObject({ conversationId: (await ada.main()).id });
    } finally {
      await server.close();
    }
  });

  it("shows a channel the images attached to a chat message, read from the server's content", async () => {
    // A 1×1 PNG, kept where the server would keep content.
    const png = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
      "base64",
    );
    const digest = createHash("sha256").update(png).digest("hex");
    const file = join(dir.path, digest);
    await writeFile(file, png);
    const attachment = { name: "Pasted Image.png", mimeType: "image/png", digest, size: png.length };
    const seen: { text: string; images: string[] }[] = [];
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 20 }, () => (context) => {
      const last = context.messages.at(-1);
      if (last?.role === "user" && Array.isArray(last.content)) {
        seen.push({
          text: last.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join(""),
          images: last.content.flatMap((block) => (block.type === "image" ? [block.data] : [])),
        });
      }
      return fauxAssistantMessage([fauxText("I see it.")]);
    }));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    const channels: MirrorChannel[] = [];
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "content.file": ({ digest: asked }) => {
        if (asked !== digest) throw new Error("That attachment is not on this machine.");
        return { path: file };
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": (push) => (channels.push(push), {}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      // An image alone is a message; the model gets the image itself.
      await server.request("message.send", { channelId: channel.id, text: "", attachments: [attachment] });
      await vi.waitFor(() => expect(seen).toHaveLength(1), { timeout: 5000 });
      expect(seen[0]?.images).toEqual([png.toString("base64")]);
      const ada = await app.manager.get(channel.id);
      const shown: DisplayEntry[] = [];
      for await (const entry of ada.ownEntries((await ada.main()).id)) {
        const display = displayEntry(entry);
        if (display?.role === "user") shown.push(display);
      }
      expect(shown.map((entry) => entry.attachments)).toEqual([[attachment]]);
      await vi.waitFor(() =>
        expect(channels.flatMap((push) => push.items).find((item) => item.kind === "user")?.attachments).toEqual([attachment]),
      { timeout: 5000 });

      await expect(server.request("message.send", { channelId: channel.id, text: " " })).rejects.toThrow(/text or a file/);
    } finally {
      await server.close();
    }
  });

  /** Where a machine's server keeps `files`, by digest, as its content store does. */
  const contentStore = async (folder: string, files: readonly Buffer[]) => {
    const paths = new Map<string, string>();
    for (const bytes of files) {
      const digest = createHash("sha256").update(bytes).digest("hex");
      const path = join(folder, "files", digest.slice(0, 2), digest);
      await mkdir(dirname(path), { recursive: true });
      await writeFile(path, bytes);
      paths.set(digest, path);
    }
    const handler = ({ digest }: { digest: string }) => {
      const path = paths.get(digest);
      if (!path) throw new Error("That attachment is not on this machine.");
      return { path };
    };
    return { handler, path: (digest: string) => paths.get(digest) ?? "" };
  };
  const attached = (name: string, mimeType: string, bytes: Buffer) => ({
    name, mimeType, digest: createHash("sha256").update(bytes).digest("hex"), size: bytes.length,
  });
  /** Models that keep the text blocks of each request's user messages: the latest one's, and all of them. */
  const watching = () => {
    const seen: string[][] = [];
    const all: string[][] = [];
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 20 }, () => (context) => {
      const said = context.messages.flatMap((message) => {
        if (message.role !== "user") return [];
        const { content } = message;
        return [typeof content === "string" ? [content] : content.flatMap((block) => (block.type === "text" ? [block.text] : []))];
      });
      seen.push(said.at(-1) ?? []);
      all.push(said.flat());
      return fauxAssistantMessage([fauxText("Read.")]);
    }));
    const models = createModels();
    models.setProvider(faux.provider);
    return { seen, all, models };
  };

  it("gives a channel a text file as its text and any other file by its path, and shows only the person's words", async () => {
    const pdf = Buffer.from([0x25, 0x50, 0x44, 0x46, 0xff, 0x00]);
    const csv = Buffer.from("a,b\n1,2");
    const store = await contentStore(dir.path, [pdf, csv]);
    const files = [attached("Q3 report.pdf", "application/pdf", pdf), attached("rows.csv", "text/csv", csv)];
    const [report, rows] = files as [(typeof files)[0], (typeof files)[0]];
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models });
    const pushes: MirrorChannel[] = [];
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "content.file": store.handler,
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": (push) => (pushes.push(push), {}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const send = (fields: object) => server.request("message.send", { channelId: channel.id, ...fields });
      await send({ text: "Compare these", context: "a note", attachments: files, deliveryId: "one" });
      // A retry is the same message, not another.
      await send({ text: "Compare these", context: "a note", attachments: files, deliveryId: "one" });
      await vi.waitFor(() => expect(seen).toHaveLength(1), { timeout: 5000 });
      const notes = [
        `<file name="rows.csv" path="${store.path(rows.digest)}">\na,b\n1,2\n</file>`,
        `Attached files:\n- Q3 report.pdf: ${store.path(report.digest)}`,
      ];
      expect(seen[0]?.[0]).toContain("Compare these");
      expect(seen[0]?.slice(1)).toEqual(notes);

      // A file alone is a message, and the notes the person has open stay the model's.
      await send({ text: "", context: "a note", attachments: [report] });
      await vi.waitFor(() => expect(seen).toHaveLength(2), { timeout: 5000 });
      expect(seen[1]).toEqual(['[Woven Matter context: "a note"]\n\n', notes[1]]);

      const ada = await app.manager.get(channel.id);
      const shown: DisplayEntry[] = [];
      for await (const entry of ada.ownEntries((await ada.main()).id)) {
        const display = displayEntry(entry);
        if (display?.role === "user") shown.push(display);
      }
      const expected = [["Compare these", files], ["", [report]]];
      expect(shown.map((entry) => [entry.text, entry.attachments])).toEqual(expected);
      await vi.waitFor(() =>
        expect(pushes.flatMap((push) => push.items).filter((item) => item.kind === "user").map((item) => [item.text, item.attachments]))
          .toEqual(expected),
      { timeout: 5000 });
      // An export reads the chat's history or its saved copy: a file's name, type and size, never what it holds or where it is.
      const history = await server.request("conversation.history", { channelId: channel.id, beforeEntryId: Number.MAX_SAFE_INTEGER });
      for (const read of [history, pushes].map((value) => JSON.stringify(value))) {
        expect(read).toContain("rows.csv");
        for (const hidden of ["a,b", "1,2", "a note", "woven-file:", dir.path]) expect(read).not.toContain(hidden);
      }

      // Past the limits nothing is sent.
      const large = { ...report, size: 25 * 1024 * 1024 };
      await expect(send({ text: "", attachments: [large, large, large] })).rejects.toThrow(/too large together/);
      await expect(send({ text: "", attachments: Array.from({ length: 9 }, () => report) })).rejects.toThrow(/invalid request/);
      // Nor when a file is not the size the message says, or an image holds nothing.
      await expect(send({ text: "", attachments: [{ ...report, size: 1 }] })).rejects.toThrow(/not the file that was attached/);
      const empty = { ...report, mimeType: "image/png", size: 0 };
      await expect(send({ text: "", attachments: [empty] })).rejects.toThrow(/an image is empty/);
      expect(seen).toHaveLength(2);
    } finally {
      await server.close();
    }
  });

  it("gives a channel a message's text files whole only as far as they leave room to go on", async () => {
    const [small, large] = [Buffer.from("a,b\n".repeat(15_000)), Buffer.from("c,d\n".repeat(15_000))];
    const store = await contentStore(dir.path, [small, large]);
    const files = [attached("one.csv", "text/csv", small), attached("two.csv", "text/csv", large)];
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models });
    const server = await FakeServer.open(app.socket, {
      "content.file": store.handler,
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      await server.request("message.send", { channelId: channel.id, text: "", attachments: files });
      await vi.waitFor(() => expect(seen).toHaveLength(1), { timeout: 5000 });
      const [one, two] = files.map((file) => store.path(file.digest));
      expect(seen[0]).toEqual([`<file name="one.csv" path="${one}">\n${small}\n</file>`, `Attached files:\n- two.csv: ${two}`]);
    } finally {
      await server.close();
    }
  });

  it("ends a send at once when it is stopped while its file is still being read", async () => {
    const zip = Buffer.from([0x50, 0x4b, 0x03, 0x04]);
    const store = await contentStore(dir.path, [zip]);
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models });
    let lookups = 0;
    const asked = Promise.withResolvers<void>();
    const server = await FakeServer.open(app.socket, {
      "content.file": async (params) => {
        if (lookups++) return store.handler(params);
        asked.resolve();
        return new Promise(() => {});
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const fields = { channelId: channel.id, text: "Open it", attachments: [attached("site.zip", "application/zip", zip)] };
      const sent = expect(server.request("message.send", fields)).rejects.toThrow(/Stopped before/);
      await asked.promise;
      await server.request("conversation.abort", { channelId: channel.id });
      await sent;
      const main = await (await app.manager.get(channel.id)).main();
      await main.waitForIdle(BACKGROUND_CONTEXT);
      expect(seen).toEqual([]);

      // The next one goes.
      await server.request("message.send", fields);
      await vi.waitFor(() => expect(seen).toHaveLength(1), { timeout: 5000 });
      await main.waitForIdle(BACKGROUND_CONTEXT);
      expect(seen).toHaveLength(1);
    } finally {
      await server.close();
    }
  });

  it("lets go of the files a request looks up at once when it is stopped or its channel closes", async () => {
    const pdfs = ["one", "two", "three"].map((words) => Buffer.from(`%PDF ${words}`));
    const files = pdfs.map((pdf, index) => attached(`${index}.pdf`, "application/pdf", pdf));
    const store = await contentStore(dir.path, pdfs);
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models, settings: testSettings(undefined, { compaction: { keep_recent_tokens: 1 } }) });
    let hanging = false;
    let lookups = 0;
    const server = await FakeServer.open(app.socket, {
      "content.file": async (params) => {
        lookups++;
        if (hanging) await new Promise(() => {});
        // Here as the message is sent, and gone by its first request.
        if (lookups <= files.length) return store.handler(params);
        throw new Error("That attachment is not on this machine.");
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    const prompt = async (work: Promise<unknown>) => {
      const since = Date.now();
      await work;
      expect(Date.now() - since).toBeLessThan(1000);
    };
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const main = await (await app.manager.get(channel.id)).main();
      await server.request("message.send", { channelId: channel.id, text: "Read these", attachments: files });
      await main.waitForIdle(BACKGROUND_CONTEXT);
      expect(seen).toHaveLength(1);

      // Every file is asked for at once, and Stop waits for none of them.
      hanging = true;
      lookups = 0;
      await server.request("message.send", { channelId: channel.id, text: "And now?" });
      await vi.waitFor(() => expect(lookups).toBe(files.length));
      await prompt(server.request("conversation.abort", { channelId: channel.id }));
      await main.waitForIdle(BACKGROUND_CONTEXT);

      // Nor does closing the channel, for a summary being prepared.
      const compacting = main.compact(undefined, BACKGROUND_CONTEXT).catch(() => {});
      await vi.waitFor(() => expect(lookups).toBe(2 * files.length));
      await prompt(app.manager.suspend(channel.id));
      await compacting;
      expect(lookups).toBe(2 * files.length);
      expect(seen).toHaveLength(1);
    } finally {
      await server.close();
    }
  });

  it("takes a timer's message in time whatever files a send or request still waits for, and Stop ends only those", async () => {
    const pdf = Buffer.from("%PDF");
    const file = attached("report.pdf", "application/pdf", pdf);
    const store = await contentStore(dir.path, [pdf]);
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models });
    let lookups = 0;
    // Found as the first message is sent, then never answered.
    const server = await FakeServer.open(app.socket, {
      "content.file": (params) => {
        if (lookups++) return new Promise(() => {});
        return store.handler(params);
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const ada = await app.manager.get(channel.id);
      const main = await ada.main();
      const timer = (time: number, expiresAt = Date.now() + 1000) => ({
        channelId: channel.id, conversationId: main.id, text: `Timer ${time}`, from: { name: "Build check", source: "timer" },
        whenBusy: "reject", deliveryId: `timer:t-1@${time}`, expiresAt,
      });
      const person = { channelId: channel.id, text: "Read it", attachments: [file] };
      const stop = () => server.request("conversation.abort", { channelId: channel.id });
      // The request of the person's turn looks the file up, so the chat is in a turn until it is stopped.
      await server.request("message.send", person);
      await vi.waitFor(() => expect(lookups).toBe(2));
      expect(await server.request("message.send", timer(1))).toEqual({ busy: true });
      await stop();
      await main.waitForIdle(BACKGROUND_CONTEXT);

      // The person's next message still reads its file, before its turn: the timer's does not wait for it, and
      // has its answer before its own request looks the file up.
      const stopped = expect(server.request("message.send", person)).rejects.toThrow(/Stopped before/);
      await vi.waitFor(() => expect(lookups).toBe(3));
      const taken = await server.request<{ acceptedAt: number }>("message.send", timer(1));
      expect(taken).toMatchObject({ conversationId: main.id, acceptedAt: expect.any(Number) });
      await vi.waitFor(() => expect(lookups).toBe(4));
      expect(await server.request("message.send", timer(2))).toEqual({ busy: true });

      // Stop ends the person's send and the timer's turn. The timer's message stays the one that came.
      await stop();
      await stopped;
      await main.waitForIdle(BACKGROUND_CONTEXT);
      expect(await server.request("message.send", timer(1))).toEqual({ duplicate: true, acceptedAt: taken.acceptedAt });
      // Neither a late one is taken for the stop, nor is the next one stopped by it.
      expect(await server.request("message.send", timer(2, Date.now() - 1))).toEqual({ expired: true });
      expect(await server.request("message.send", timer(2))).toMatchObject({ conversationId: main.id });
      await stop();
      await main.waitForIdle(BACKGROUND_CONTEXT);
      const said: string[] = [];
      for await (const entry of ada.ownEntries(main.id)) {
        const shown = displayEntry(entry);
        if (shown?.role === "user") said.push(shown.text);
      }
      expect(said).toEqual(["Read it", "Timer 1", "Timer 2"]);
      expect(seen).toEqual([]);
    } finally {
      await server.close();
    }
  });

  it("asks again for a file that came while a request since stopped still waited for it", async () => {
    const pdf = Buffer.from("%PDF");
    const file = attached("report.pdf", "application/pdf", pdf);
    const store = await contentStore(dir.path, [pdf]);
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models });
    const answers = ["here", "missing", "never"];
    const server = await FakeServer.open(app.socket, {
      "content.file": async (params) => {
        const answer = answers.shift() ?? "here";
        if (answer === "never") await new Promise(() => {});
        if (answer === "missing") throw new Error("That attachment is not on this machine.");
        return store.handler(params);
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const main = await (await app.manager.get(channel.id)).main();
      await server.request("message.send", { channelId: channel.id, text: "Read it", attachments: [file] });
      await main.waitForIdle(BACKGROUND_CONTEXT);
      expect(seen.at(-1)).toContain("Attached files:\n- report.pdf: not available on this machine yet");
      await server.request("message.send", { channelId: channel.id, text: "And now?" });
      await vi.waitFor(() => expect(answers).toEqual([]));
      await server.request("conversation.abort", { channelId: channel.id });

      await server.request("message.send", { channelId: channel.id, text: "Here it is", attachments: [file] });
      await vi.waitFor(() => expect(seen).toHaveLength(2), { timeout: 5000 });
      expect(seen.at(-1)).toContain(`Attached files:\n- report.pdf: ${store.path(file.digest)}`);
    } finally {
      await server.close();
    }
  });

  it("does not send a message whose thread was deleted while its file was still being read", async () => {
    const zip = Buffer.from([0x50, 0x4b, 0x03, 0x04]);
    const store = await contentStore(dir.path, [zip]);
    const { seen, models } = watching();
    app = await startTestRuntime(dir.path, { models });
    const asked = Promise.withResolvers<void>();
    const found = Promise.withResolvers<void>();
    const server = await FakeServer.open(app.socket, {
      "content.file": async (params) => {
        asked.resolve();
        await found.promise;
        return store.handler(params);
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const ada = await app.manager.get(channel.id);
      const main = await ada.main();
      await server.request("message.send", { channelId: channel.id, text: "Hello" });
      await main.waitForIdle(BACKGROUND_CONTEXT);
      const { conversationId } = await ada.fork({ entryId: await ada.latestEntryId() });
      const sent = expect(server.request("message.send", {
        channelId: channel.id, conversationId, text: "Open it", attachments: [attached("site.zip", "application/zip", zip)],
      })).rejects.toThrow(/no thread/);
      await asked.promise;
      // The deletion does not wait for the file.
      await server.request("thread.delete", { channelId: channel.id, conversationId });
      found.resolve();
      await sent;
      await main.waitForIdle(BACKGROUND_CONTEXT);
      expect(seen).toHaveLength(1);
    } finally {
      await server.close();
    }
  });

  it("names an attached file where it is on the machine a channel moved to", async () => {
    const zip = Buffer.from([0x50, 0x4b, 0x03, 0x04]);
    const file = attached("site: draft.zip", "application/zip", zip);
    const stores = { here: await contentStore(join(dir.path, "Application Support"), [zip]), away: await contentStore(join(dir.path, "b"), [zip]) };
    let arrived = false;
    const handlers = (store: typeof stores.here): HostHandlers => ({
      "content.file": (params) => {
        if (store === stores.away && !arrived) throw new Error("That attachment is not on this machine.");
        return store.handler(params);
      },
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
      "mirror.purge": () => ({}),
    });
    const [first, second] = [watching(), watching()];
    app = await startTestRuntime(join(dir.path, "a"), { models: first.models });
    const there = await startTestRuntime(join(dir.path, "b"), { models: second.models });
    const here = await FakeServer.open(app.socket, handlers(stores.here));
    const away = await FakeServer.open(there.socket, handlers(stores.away));
    try {
      const { channel } = await here.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      await here.request("message.send", { channelId: channel.id, text: "", attachments: [file] });
      await vi.waitFor(() => expect(first.seen).toEqual([[`Attached files:\n- site: draft.zip: ${stores.here.path(file.digest)}`]]), { timeout: 5000 });
      // A person's own words can look like the list, and stay as they are.
      const typed = `Attached files:\n- mine.zip: ${stores.here.path(file.digest)}`;
      await here.request("message.send", { channelId: channel.id, text: typed });
      await vi.waitFor(() => expect(first.seen).toHaveLength(2), { timeout: 5000 });
      await (await (await app.manager.get(channel.id)).main()).waitForIdle(BACKGROUND_CONTEXT);

      const out = join(dir.path, "move");
      await mkdir(out);
      await here.request("channels.suspend", { channelId: channel.id });
      await here.request("channels.export", { channelId: channel.id, dir: out });
      await away.request("channels.import", { dir: out });

      // Until the file has followed, the model is told so and never where it was.
      await away.request("message.send", { channelId: channel.id, text: "Open it again" });
      await vi.waitFor(() => expect(second.all).toHaveLength(1), { timeout: 5000 });
      expect(second.all[0]).toEqual(["Attached files:\n- site: draft.zip: not available on this machine yet", typed, "Open it again"]);
      await (await (await there.manager.get(channel.id)).main()).waitForIdle(BACKGROUND_CONTEXT);

      // The next request after it arrives says where it is now.
      arrived = true;
      await away.request("message.send", { channelId: channel.id, text: "And now?" });
      await vi.waitFor(() => expect(second.all).toHaveLength(2), { timeout: 5000 });
      expect(second.all[1]?.slice(0, 2)).toEqual([`Attached files:\n- site: draft.zip: ${stores.away.path(file.digest)}`, typed]);
    } finally {
      await here.close();
      await away.close();
      await there.close();
    }
  });

  it("summarizes a moved channel's files where they are now, without its pictures", async () => {
    const [zip, png] = [Buffer.from([0x50, 0x4b, 0x03, 0x04]), Buffer.from("a picture")];
    const files = [attached("site.zip", "application/zip", zip), attached("blue.png", "image/png", png)];
    const stores = [await contentStore(join(dir.path, "a"), [zip, png]), await contentStore(join(dir.path, "b"), [zip, png])];
    const handlers = (store: (typeof stores)[number]): HostHandlers => ({
      "content.file": store.handler,
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
      "mirror.purge": () => ({}),
    });
    const asked: string[] = [];
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 20 }, () => (context) => {
      asked.push(JSON.stringify(context.messages));
      return fauxAssistantMessage([fauxText("They sent a site.")]);
    }));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(join(dir.path, "a"), { models: watching().models });
    const there = await startTestRuntime(join(dir.path, "b"), {
      models, settings: testSettings(undefined, { compaction: { keep_recent_tokens: 1 } }),
    });
    const here = await FakeServer.open(app.socket, handlers(stores[0]!));
    const away = await FakeServer.open(there.socket, handlers(stores[1]!));
    try {
      const { channel } = await here.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const chat = await (await app.manager.get(channel.id)).main();
      await here.request("message.send", { channelId: channel.id, text: "Look", attachments: files });
      await chat.waitForIdle(BACKGROUND_CONTEXT);
      await here.request("message.send", { channelId: channel.id, text: "Thanks" });
      await chat.waitForIdle(BACKGROUND_CONTEXT);
      const out = join(dir.path, "move");
      await mkdir(out);
      await here.request("channels.suspend", { channelId: channel.id });
      await here.request("channels.export", { channelId: channel.id, dir: out });
      await away.request("channels.import", { dir: out });

      const moved = await (await there.manager.get(channel.id)).main();
      await moved.compact(undefined, BACKGROUND_CONTEXT);
      await vi.waitFor(() => expect(asked).toHaveLength(1), { timeout: 5000 });
      expect(asked[0]).toContain(`- site.zip: ${stores[1]!.path(files[0]!.digest)}`);
      expect(asked[0]).not.toContain(stores[0]!.path(files[0]!.digest));
      expect(asked[0]).not.toContain("woven-file:");
      expect(asked[0]).not.toContain(png.toString("base64"));
    } finally {
      await here.close();
      await away.close();
      await there.close();
    }
  });

  it("gives a summarizer the paths of its own conversation's files only, whatever anyone quotes", async () => {
    const names = ["own", "thread", "other"] as const;
    const bytes = names.map((name) => Buffer.from(`PK ${name}`));
    const [own, inThread, other] = names.map((name, index) => attached(`${name}.zip`, "application/zip", bytes[index]!));
    const store = await contentStore(dir.path, bytes);
    const asked: string[] = [];
    let reply = "Thanks.";
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 40 }, () => (context) => {
      asked.push(JSON.stringify(context.messages));
      return fauxAssistantMessage([fauxText(reply)]);
    }));
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models, settings: testSettings(undefined, { compaction: { keep_recent_tokens: 1 } }) });
    const server = await FakeServer.open(app.socket, {
      "content.file": store.handler,
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    try {
      const open = async (name: string) => {
        const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name });
        return app!.manager.get(channel.id);
      };
      const [ada, bo] = [await open("Ada"), await open("Bo")];
      const [main, bos] = [await ada.main(), await bo.main()];
      const say = async (channel: typeof ada, chat: typeof main, text: string, attachments: unknown[] = []) => {
        await server.request("message.send", { channelId: channel.id, conversationId: chat.id, text, attachments });
        await chat.waitForIdle(BACKGROUND_CONTEXT);
      };
      const refs = async (chat: typeof main) => fileRefs((await chat.context(BACKGROUND_CONTEXT)).messages);
      const summarized = async (chat: typeof main) => {
        const before = asked.length;
        await chat.compact(undefined, BACKGROUND_CONTEXT);
        await vi.waitFor(() => expect(asked).toHaveLength(before + 1), { timeout: 5000 });
        await chat.waitForIdle(BACKGROUND_CONTEXT);
        return asked.at(-1)!;
      };

      await say(bo, bos, "Bo's", [other]);
      await say(ada, main, "Mine", [own]);
      const last = (await main.entries({ order: "descending" }, 1, undefined, BACKGROUND_CONTEXT)).items[0]!;
      const { conversationId } = await ada.fork({ entryId: last.id });
      const thread = await ada.conversation(conversationId);
      await say(ada, thread, "The thread's", [inThread]);
      const [[others], [threads]] = [await refs(bos), (await refs(thread)).slice(1)];

      // Quoted by the person and by the agent: another channel's file, and one only a thread has.
      reply = `I know ${others} and ${threads}`;
      for (const chat of [main, thread]) {
        await say(ada, chat, `See ${others} and ${threads}`);
        await say(ada, chat, "Go on");
      }

      const ofMain = await summarized(main);
      expect(ofMain).toContain(`- own.zip: ${store.path(own!.digest)}`);
      for (const ref of [others!, threads!]) expect(ofMain.split(ref)).toHaveLength(3);
      for (const file of [other!, inThread!]) expect(ofMain).not.toContain(store.path(file.digest));

      const ofThread = await summarized(thread);
      expect(ofThread).toContain(`- own.zip: ${store.path(own!.digest)}`);
      expect(ofThread).toContain(`- thread.zip: ${store.path(inThread!.digest)}`);
      expect(ofThread.split(others!)).toHaveLength(3);
      expect(ofThread).not.toContain(store.path(other!.digest));
      // Nor does any other request name them.
      const ofMains = asked.filter((request) => request.includes("own.zip") && !request.includes("thread.zip"));
      for (const request of ofMains) expect(request).not.toContain(store.path(inThread!.digest));
      const ofAda = asked.filter((request) => request.includes("own.zip"));
      for (const request of ofAda) expect(request).not.toContain(store.path(other!.digest));
    } finally {
      await server.close();
    }
  });

  it("goes on with interrupted work once the server is there, or after a while without one", async () => {
    const zip = Buffer.from([0x50, 0x4b, 0x03, 0x04]);
    const file = attached("site.zip", "application/zip", zip);
    const store = await contentStore(dir.path, [zip]);
    let hold = false;
    const asked: string[] = [];
    const start = async (hostTimeoutMs = 5000) => {
      const faux = fauxProvider({ tokensPerSecond: 2000 });
      faux.setResponses(Array.from({ length: 10 }, () => async (context, options) => {
        asked.push(JSON.stringify(context.messages));
        const { signal } = options ?? {};
        if (hold) await new Promise((_, reject) => signal?.addEventListener("abort", () => reject(new Error("aborted"))));
        return fauxAssistantMessage([fauxText("They sent a site.")]);
      }));
      const models = createModels();
      models.setProvider(faux.provider);
      app = await startTestRuntime(dir.path, {
        models, hostTimeoutMs, settings: testSettings(undefined, { compaction: { keep_recent_tokens: 1 } }),
      });
      return app;
    };
    const connect = (runtime: TestRuntime) => FakeServer.open(runtime.socket, {
      "content.file": store.handler,
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
    const summaries = (count: number) =>
      vi.waitFor(() => expect(asked.filter((request) => request.includes("<conversation>"))).toHaveLength(count), { timeout: 5000 });

    const first = await start();
    let server = await connect(first);
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const chat = await (await first.manager.get(channel.id)).main();
    await server.request("message.send", { channelId: channel.id, text: "Look", attachments: [file] });
    await chat.waitForIdle(BACKGROUND_CONTEXT);
    await server.request("message.send", { channelId: channel.id, text: "Thanks" });
    await chat.waitForIdle(BACKGROUND_CONTEXT);
    hold = true;
    // One thread's deletion is cut short too: stopping its work must not set the rest going early.
    const ada = await first.manager.get(channel.id);
    const { conversationId } = await ada.fork({ entryId: await ada.latestEntryId() });
    await ada.send("A side note", conversationId);
    const sideNotes = () => asked.filter((request) => request.includes("A side note"));
    await vi.waitFor(() => expect(sideNotes()).toHaveLength(1), { timeout: 5000 });
    void chat.compact(undefined, BACKGROUND_CONTEXT).catch(() => {});
    await summaries(1);
    expect(await first.manager.registry.deleteThread(channel.id, conversationId)).toBe(true);
    await server.close();
    await first.close();

    // The server connects a while after the runtime started.
    const second = await start();
    await new Promise((resolve) => setTimeout(resolve, 200));
    await summaries(1);
    server = await connect(second);
    await summaries(2);
    expect(asked.at(-1)).toContain(`- site.zip: ${store.path(file.digest)}`);
    await server.close();
    await second.close();

    // No server ever connects.
    await start(200);
    await summaries(3);
    expect(asked.at(-1)).toContain("- site.zip: not available on this machine yet");
    expect(sideNotes()).toHaveLength(1);
  });

  it("moves one channel to another machine's runtime and leaves the others", async () => {
    const handlers = {
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
      "mirror.purge": () => ({}),
    };
    const arrivals: MirrorChannel[] = [];
    const folders = { a: join(dir.path, "a-folders"), b: join(dir.path, "b-folders") };
    app = await startTestRuntime(join(dir.path, "a"), { models: echoModels().models, env: new LocalChannelEnvironment(folders.a) });
    const there = await startTestRuntime(join(dir.path, "b"), {
      models: echoModels().models,
      env: new LocalChannelEnvironment(folders.b),
    });
    const here = await FakeServer.open(app.socket, handlers);
    const away = await FakeServer.open(there.socket, {
      ...handlers,
      "mirror.channel": (push) => {
        arrivals.push(push);
        return {};
      },
    });
    type Channel = { channel: ChannelSummary };
    const names = async (server: FakeServer) =>
      (await server.request<{ channels: ChannelSummary[] }>("channels.list")).channels.map((channel) => channel.name);
    try {
      const ada = (await here.request<Channel>("channels.create", { name: "Ada" })).channel;
      await here.request<Channel>("channels.create", { name: "Bo" });
      // Each channel has a folder of its own, named after it.
      const folder = join(folders.a, "Ada");
      expect((await app.manager.record(ada.id)).folder).toBe(folder);
      await writeFile(join(folder, "notes.md"), "kept");
      const sent = await (await app.manager.get(ada.id)).send("remember me");
      await expect(sent.submission.wait(BACKGROUND_CONTEXT)).resolves.toMatchObject({ status: "done" });

      // Its newest entries are in a thread deleted before the move.
      const source = await app.manager.get(ada.id);
      const thread = await source.fork({ entryId: await source.latestEntryId() });
      await (await source.send("in the thread", thread.conversationId)).submission.wait(BACKGROUND_CONTEXT);
      const saved = await source.latestEntryId();
      await here.request("thread.delete", { channelId: ada.id, conversationId: thread.conversationId });

      // Stopped here while it moves: listed as moving, never opened.
      await here.request("channels.suspend", { channelId: ada.id });
      const moving = (await here.request<{ channels: ChannelSummary[] }>("channels.list")).channels.find((channel) => channel.id === ada.id);
      expect(moving?.moving).toBe(true);
      await expect(here.request("message.send", { channelId: ada.id, text: "hi" })).rejects.toThrow(/moving/);

      const out = join(dir.path, "move");
      await mkdir(out);
      await here.request("channels.export", { channelId: ada.id, dir: out });
      expect(await away.request("channels.import", { dir: out })).toEqual({ channelId: ada.id });
      await here.request("channels.remove", { channelId: ada.id });

      expect(await names(here)).toEqual(["Bo"]);
      expect(await names(away)).toEqual(["Ada"]);
      // The new machine's copy reaches as far as the old one's had, and names the deleted thread.
      await vi.waitFor(() => expect(arrivals.at(-1)?.upTo).toBeGreaterThanOrEqual(saved), { timeout: 5000 });
      expect(arrivals.flatMap((push) => push.deletedThreads ?? [])[0]?.conversationId).toBe(thread.conversationId);
      expect(arrivals.at(-1)?.conversations.map((chat) => chat.kind)).toEqual(["main"]);
      // Its folder went with it.
      expect(existsSync(folder)).toBe(false);
      const arrived = join(folders.b, "Ada");
      expect((await there.manager.record(ada.id)).folder).toBe(arrived);
      expect(await readFile(join(arrived, "notes.md"), "utf8")).toBe("kept");
      const moved = await there.manager.get(ada.id);
      const shown: string[] = [];
      for await (const entry of moved.ownEntries((await moved.main()).id)) {
        const display = displayEntry(entry);
        if (display?.role === "user") shown.push(display.text);
      }
      expect(shown).toEqual(["remember me"]);
      const again = await moved.send("still you?");
      await expect(again.submission.wait(BACKGROUND_CONTEXT)).resolves.toMatchObject({ status: "done" });
    } finally {
      await here.close();
      await away.close();
      await there.close();
    }
  });

  /** Two runtimes, and a channel that moves between them by `move`. */
  const twoRuntimes = async (tokensPerSecond?: number) => {
    const pushes: MirrorChannel[] = [];
    const handlers: HostHandlers = {
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": (push) => {
        pushes.push(push);
        return {};
      },
      "mirror.purge": () => ({}),
    };
    const here = (app = await startTestRuntime(join(dir.path, "a"), { models: echoModels(tokensPerSecond).models }));
    const other = await startTestRuntime(join(dir.path, "b"), { models: echoModels().models });
    const servers = [await FakeServer.open(here.socket, handlers), await FakeServer.open(other.socket, handlers)] as const;
    let moves = 0;
    const move = async (channelId: string, from: FakeServer, to: FakeServer) => {
      const out = join(dir.path, `move-${++moves}`);
      await mkdir(out);
      await from.request("channels.suspend", { channelId });
      await from.request("channels.export", { channelId, dir: out });
      await to.request("channels.import", { dir: out });
      await from.request("channels.remove", { channelId });
    };
    const close = async () => {
      for (const server of servers) await server.close();
      await other.close();
    };
    return { a: servers[0], b: servers[1], here, there: other, pushes, move, close };
  };

  it("deletes a thread at once while its work is slow or fails to stop, and stops it where the channel moves", async () => {
    const { a, b, here, there, pushes, move, close } = await twoRuntimes(2);
    try {
      const { channel } = await a.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const source = await here.manager.get(channel.id);
      await source.send("hello");
      await source.abort();
      const entryId = await source.latestEntryId();
      const threads = [await source.fork({ entryId }), await source.fork({ entryId })].map((thread) => thread.conversationId);
      for (const id of threads) await source.send("side note", id);
      // One never finishes stopping and one fails to.
      const find = source.harness.conversation.bind(source.harness);
      vi.spyOn(source.harness, "conversation").mockImplementation(async (id, context) => {
        const found = await find(id, context);
        const at = threads.indexOf(Number(id));
        if (found && at === 0) vi.spyOn(found, "abort").mockImplementation(() => new Promise(() => {}));
        if (found && at === 1) vi.spyOn(found, "abort").mockRejectedValue(new Error("not now"));
        return found;
      });
      for (const conversationId of threads) {
        expect(await a.request("thread.delete", { channelId: channel.id, conversationId })).toEqual({ deleted: true });
      }
      await a.until(() => pushes.some((push) => push.deletedThreads?.length === 2));
      await expect(a.request("message.send", { channelId: channel.id, conversationId: threads[0], text: "hi" })).rejects.toThrow(/no thread/);

      await move(channel.id, a, b);
      const moved = await there.manager.get(channel.id);
      await vi.waitFor(async () => {
        const live = await moved.harness.inspect(BACKGROUND_CONTEXT);
        expect([...live.tasks, ...live.submissions]).toEqual([]);
      }, { timeout: 5000 });
      expect(await moved.threads()).toEqual([]);
      for (const id of threads) {
        for await (const entry of moved.ownEntries(id)) expect(displayEntry(entry)?.text ?? "").not.toContain("echo: side note");
      }
    } finally {
      await close();
    }
  });

  it("never loses a deletion asked for as the channel moves", async () => {
    const { a, here, close } = await twoRuntimes();
    try {
      const { channel } = await a.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const source = await here.manager.get(channel.id);
      await (await source.send("hello")).submission.wait(BACKGROUND_CONTEXT);
      const entryId = await source.latestEntryId();
      const [first, second] = [await source.fork({ entryId }), await source.fork({ entryId })];
      // Either recorded before the channel is copied, however slowly, or refused.
      const steps: string[] = [];
      const record = here.manager.registry.deleteThread.bind(here.manager.registry);
      vi.spyOn(here.manager.registry, "deleteThread").mockImplementationOnce(async (...thread) => {
        await new Promise((resolve) => setTimeout(resolve, 100));
        const recorded = await record(...thread);
        steps.push("recorded");
        return recorded;
      });
      const before = source.deleteThread(first.conversationId).then(({ stopped }) => stopped.catch(() => {}));
      await here.manager.suspend(channel.id);
      steps.push("suspended");
      expect(steps).toEqual(["recorded", "suspended"]);
      const after = source.deleteThread(second.conversationId);
      await before;
      await expect(after).rejects.toThrow();
      expect([...(await here.manager.registry.deletedThreads(channel.id)).keys()]).toEqual([first.conversationId]);
    } finally {
      await close();
    }
  });

  it("carries deletions, their times and the reports it has had through two moves, and nothing else goes", async () => {
    const { a, b, here, pushes, move, close } = await twoRuntimes();
    try {
      const { channel } = await a.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const source = await here.manager.get(channel.id);
      await (await source.send("hello")).submission.wait(BACKGROUND_CONTEXT);
      const entryId = await source.latestEntryId();
      const [gone, kept] = [await source.fork({ entryId }), await source.fork({ entryId })];
      const report = { channelId: channel.id, text: "Done.", deliveryId: "report:1", conversationId: gone.conversationId, routing: "reply" };
      await a.request("message.send", report);
      await a.request("thread.delete", { channelId: channel.id, conversationId: gone.conversationId });
      const deleted = await here.manager.registry.deletedThreads(channel.id);

      await move(channel.id, a, b);
      expect(await b.request("message.send", report)).toEqual({ duplicate: true });
      await move(channel.id, b, a);
      expect(await a.request("message.send", report)).toEqual({ duplicate: true });
      const back = await here.manager.get(channel.id);
      expect((await back.threads()).map((thread) => thread.conversationId)).toEqual([kept.conversationId]);
      expect(await here.manager.registry.deletedThreads(channel.id)).toEqual(deleted);
      const begun = await back.fork({ entryId });
      expect(deleted.has(begun.conversationId)).toBe(false);
      await a.until(() => pushes.at(-1)?.conversations.length === 3);
      const told = new Set(pushes.flatMap((push) => push.deletedThreads ?? []).map((thread) => JSON.stringify(thread)));
      expect([...told]).toEqual([JSON.stringify({ conversationId: gone.conversationId, deletedAt: deleted.get(gone.conversationId) })]);
    } finally {
      await close();
    }
  });

  type Listing = HostMethods["tools.list"]["data"];
  const tool = (name: string) => ({ name, description: name, inputSchema: { type: "object", properties: {} } });

  /**
   * A runtime whose server lists Woven tools with `list`, and one channel, Ada: how often the channel has
   * asked, and a check that its next turn offers the Woven tools expected.
   */
  const withWovenTools = async (list: () => Listing, extra: HostHandlers = {}) => {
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
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
      "mirror.purge": () => ({}),
      "tools.list": () => list(),
      ...extra,
    });
    const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
    const asked = () => server.calls("tools.list").filter((call) => call.channelId === channel.id).length;
    const turn = async () => {
      const before = offered.length;
      await server.request("message.send", { channelId: channel.id, text: "again" });
      await vi.waitFor(() => expect(offered.length).toBeGreaterThan(before), { timeout: 5000 });
      // The Woven tools, and the gateway's (`<server>__<tool>`).
      return (offered.at(-1) ?? []).filter((name) => name.startsWith("woven_") || name.includes("__"));
    };
    // The list is installed once its reply arrives, so a turn may start just before.
    const offers = (expected: string[]) =>
      vi.waitFor(async () => expect(await turn()).toEqual(expected), { timeout: 5000, interval: 50 });
    return { server, channel, asked, offers };
  };

  it("offers a channel the Woven tools the server lists, again when the server says they changed", async () => {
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

  it("offers every channel the MCP gateway's tools, again when the server says they changed", async () => {
    let servers = [{ server: "lookup", tools: [tool("find")] }];
    const { server, offers } = await withWovenTools(() => ({ allowed: false }), {
      "gateway.list": () => ({ servers }),
    });
    try {
      await offers(["lookup__find"]);
      servers = [];
      await server.request("tools.refresh");
      await offers([]);
    } finally {
      await server.close();
    }
  });

  it("asks again after a failed list, and a closed harness asks for nothing more", async () => {
    let failing = true;
    const { server, channel, asked, offers } = await withWovenTools(() => {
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

      // Deleting the channel closes its harness; restoring and using it opens a new one.
      await server.request("channels.delete", { channelId: channel.id });
      await server.request("channels.restore", { channelId: channel.id });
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

  it("sends the server no Woven call of a turn stopped meanwhile", async () => {
    const link = new HostLink();
    const sent: HostRequest[] = [];
    const extensions: Parameters<Parameters<typeof wovenTools>[2]>[0][] = [];
    link.attach((request) => {
      sent.push(request);
      const data =
        request.method === "tools.list"
          ? { allowed: true, instructions: "", tools: [tool("request_secret")] }
          : { content: [{ type: "text", text: "asked" }], isError: false };
      queueMicrotask(() => link.deliver({ type: "host.result", id: request.id, data }));
    });
    const stopped = new AbortController();
    let stops = false;
    const close = wovenTools("ada", link, (extension) => void extensions.push(extension), {
      chat: async (id) => ({ id }),
      sendingMachine: async () => {
        if (stops) stopped.abort();
        return undefined;
      },
    });
    try {
      await vi.waitFor(() => expect(extensions.at(-1)?.tools?.length).toBe(1));
      const registration = extensions.at(-1)!.tools![0] as unknown as {
        execute(args: object, api: object, ctx: Context): Promise<{ isError?: boolean }>;
      };
      const api = { conversationId: 1, snapshot: async () => ({ run: { first: 4 } }) };
      const run = () => registration.execute({}, api, withAbortSignal(stopped.signal, BACKGROUND_CONTEXT));
      const calls = () => sent.filter((request) => request.method === "tools.call").length;
      expect((await run()).isError).toBe(false);
      expect(calls()).toBe(1);
      stops = true;
      expect((await run()).isError).toBe(true);
      expect(calls()).toBe(1);
    } finally {
      close();
    }
  });

  it("names the turn on each Woven call and says each turn's end, also of turns that run together", async () => {
    // Each turn calls the tool twice, then answers once it is let go.
    let held: Promise<void> = Promise.resolve();
    let letGo = () => {};
    const hold = () => {
      held = new Promise((resolve) => (letGo = resolve));
    };
    const call = async () =>
      fauxAssistantMessage([fauxToolCall("woven_request_secret", {})], { stopReason: "toolUse" });
    let answering = 0;
    const answer: FauxResponseStep = async (_context, options) => {
      answering += 1;
      await Promise.race([held, new Promise<void>((stop) => options?.signal?.addEventListener("abort", () => stop()))]);
      return fauxAssistantMessage([fauxText("ok")]);
    };
    const faux = fauxProvider({ tokensPerSecond: 2000 });
    faux.setResponses(Array.from({ length: 5 }, () => [call, call, answer]).flat());
    const models = createModels();
    models.setProvider(faux.provider);
    app = await startTestRuntime(dir.path, { models });
    const server = await FakeServer.open(app.socket, {
      credentials: () => ({ credential: null }),
      "tools.list": () => ({ allowed: true, instructions: "", tools: [tool("request_secret")] }),
      "tools.call": () => ({ content: [{ type: "text", text: "pending" }], isError: false }),
      "turn.ended": () => ({}),
    });
    // What the server hears of the main chat's turns, in order.
    const heard = () =>
      server.hostCalls.flatMap((request) =>
        request.method === "tools.call"
          ? [`call ${request.params.turn}`]
          : request.method === "turn.ended"
            ? [`end ${request.params.turn?.id ?? "all"}`]
            : [],
      );
    const ends = () => heard().filter((entry) => entry.startsWith("end")).length;
    let release = () => {};
    try {
      const { channel } = await server.request<{ channel: ChannelSummary }>("channels.create", { name: "Ada" });
      const send = (text: string) => server.request("message.send", { channelId: channel.id, text });
      await server.until(() => server.calls("tools.list").length > 0);
      const live = await app.manager.get(channel.id);
      // From here every look at the channel's chats waits, so the running chats merge into one.
      const slow = new Promise<void>((resolve) => (release = resolve));
      const conversations = live.conversations.bind(live);
      vi.spyOn(live, "conversations").mockImplementation(async () => {
        await slow;
        return conversations();
      });

      hold();
      await send("one");
      await vi.waitFor(() => expect(answering).toBe(1));
      // Sent as the first turn answers: the second starts as the first ends, in one step.
      await send("two");
      letGo();
      await server.until(() => ends() === 2);
      // The third comes a moment after.
      await send("three");
      await server.until(() => ends() === 3);
      expect(server.messages.filter((message) => message.type === "runs.changed")).toEqual([]);

      // Stopped before it answers, and closed with the channel.
      hold();
      await send("four");
      await vi.waitFor(() => expect(answering).toBe(4));
      await server.request("conversation.abort", { channelId: channel.id });
      await server.until(() => ends() === 4);
      await send("five");
      await vi.waitFor(() => expect(answering).toBe(5));
      await live.harness.close(BACKGROUND_CONTEXT);
      await server.until(() => ends() === 5);

      const turns = [...new Set(heard().flatMap((entry) => /^call (\d+)$/.exec(entry)?.[1] ?? []))];
      expect(turns.length).toBe(5);
      expect(heard()).toEqual(
        turns.flatMap((turn, n) => [`call ${turn}`, `call ${turn}`, `end ${n === 4 ? "all" : turn}`]),
      );
    } finally {
      release();
      letGo();
      await server.close();
    }
  });

  it("fails a request the server refuses, with the server's message", async () => {
    const link = new HostLink();
    link.attach((request) =>
      queueMicrotask(() => link.deliver({ type: "host.error", id: request.id, message: "No such channel." })),
    );
    await expect(link.call("mirror.purge", { channelId: "x" })).rejects.toThrow("No such channel.");
  });

  it("fails plainly with no server, without an answer in time, and when the server goes away", async () => {
    const link = new HostLink({ timeoutMs: 50 });
    await expect(link.call("mirror.purge", { channelId: "x" })).rejects.toThrow(
      "The Woven server is not connected.",
    );
    const sent: HostRequest[] = [];
    const detach = link.attach((request) => sent.push(request));
    await expect(link.call("mirror.purge", { channelId: "x" })).rejects.toThrow(/did not answer mirror.purge in time/);
    const waiting = link.call("mirror.purge", { channelId: "y" });
    detach();
    await expect(waiting).rejects.toThrow("The Woven server disconnected.");
    expect(sent.map((request) => request.method)).toEqual(["mirror.purge", "mirror.purge"]);
  });
});
