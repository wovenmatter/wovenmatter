/**
 * Writes `earlier-store.sql`: a channel store as releases before the channels rename wrote it,
 * made by this release's own runtime code with faux models (no provider is called). The
 * conversion tests read it; nothing writes this format any more once the rename lands, so the
 * dump is kept and this script goes with the rename.
 *
 *   node test/fixtures/earlier-store.generate.ts
 */
import { execFileSync } from "node:child_process";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { BACKGROUND_CONTEXT as ctx } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { createBotHarnessOptions } from "../../src/agent.ts";
import { BotManager } from "../../src/bots.ts";
import { CLAUDE_AGENT_API } from "../../src/compaction/native.ts";
import { openSharedDatabase } from "../../src/storage/database.ts";
import { profileOf } from "../helpers.ts";

type Context = { messages?: readonly { role: string; content: unknown }[] };

function lastUserText(context: Context): string {
  const content = (context.messages ?? []).filter((message) => message.role === "user").at(-1)?.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((block) => (block?.type === "text" ? block.text : "")).join("");
}

function answer(context: Context, options: unknown) {
  // Claude Code's `/compact`, as the Claude provider answers it.
  if (options && typeof options === "object" && "botCompact" in options) {
    return Object.assign(fauxAssistantMessage("", { stopReason: "stop" }), {
      usage: { input: 40, output: 8, cacheRead: 0, cacheWrite: 0, totalTokens: 48, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
      botCompaction: { summary: "Summary: the person asked about message_bot and botID." },
    });
  }
  const messages = context.messages ?? [];
  const last = messages.at(-1);
  const text = lastUserText(context);
  if (last?.role === "user" && text.includes("Delegate")) {
    return fauxAssistantMessage([
      fauxToolCall("run_subagent", { model: "self", reasoning: "low", task: "Count the bot: ids." }, { id: "call_sub" }),
    ], { stopReason: "toolUse" });
  }
  if (last?.role === "user" && text.includes("Hit the limit")) {
    return Object.assign(fauxAssistantMessage("", { stopReason: "error", errorMessage: "You've hit your session limit" }), {
      botLimit: { kind: "five_hour", resetsAt: 1_767_700_000_000 },
    });
  }
  return fauxAssistantMessage([fauxText(`echo: ${text}`)], { responseId: `msg_${messages.length}Bot` });
}

const here = dirname(fileURLToPath(import.meta.url));
const dir = await mkdtemp(join(tmpdir(), "earlier-store-"));
const path = join(dir, "bots.sqlite");
try {
  const models = createModels();
  for (const provider of [
    fauxProvider({ provider: "faux", models: [{ id: "faux-1" }], tokensPerSecond: 4000 }),
    fauxProvider({ provider: "claude-subscription", api: CLAUDE_AGENT_API, models: [{ id: "opus" }], tokensPerSecond: 4000 }),
  ]) {
    provider.setResponses(Array.from({ length: 400 }, () => (context: unknown, options: unknown) => answer(context as Context, options)));
    models.setProvider(provider.provider);
  }
  const db = await openSharedDatabase(path);
  const manager = await BotManager.open({
    db,
    harnessOptions: (bot, self) =>
      createBotHarnessOptions({
        bot,
        models,
        profile: () => self.profiles?.resolve(self.assignedProfile(bot.id)) ?? profileOf({ provider: "faux", modelId: "faux-1" }),
        // Everything but the newest message is compacted, so a short chat compacts.
        compaction: { enabled: true, reserve_tokens: 0, keep_recent_tokens: 1, background_tokens: 0, native: "auto", models: {} },
        recordUsage: (conversationId, purpose, usage) => {
          void self.registry.recordUsage(bot.id, conversationId, purpose, usage);
        },
      }),
  });
  const ada = await manager.get((await manager.create("Ada", { first: true })).id);
  const bea = await manager.get((await manager.create("Bea")).id);
  const cy = await manager.create("Cy");

  // A message that mentions the old names in its text, which must survive as written.
  await (await ada.send("Hello. Earlier tools were message_bot and create_bot, with botID and bot:ids; the api was bot-claude-agent.")).submission.wait(ctx);
  // A message from another channel, with the chat it came from.
  const beaMain = await bea.main();
  await (await ada.send("A note from Bea.", undefined, 1, undefined, {
    routing: "reply",
    fromBot: { botId: bea.id, conversationId: beaMain.id },
  })).submission.wait(ctx);
  // A subagent: its conversation's agent document removes the channel's own extensions.
  await (await ada.send("Delegate this, please.")).submission.wait(ctx);
  await ada.main().then((main) => main.waitForIdle(ctx));

  // A thread, and a thread deleted since.
  const [last] = (await (await ada.main()).entries({ order: "descending" }, 1, undefined, ctx)).items;
  if (!last) throw new Error("Ada has no entries");
  const thread = await ada.fork({ entryId: Number(last.id) });
  await (await ada.send("In the thread.", thread.conversationId)).submission.wait(ctx);
  const gone = await ada.fork({ entryId: Number(last.id) });
  await ada.deleteThread(gone.conversationId);

  // Bea runs on the Claude subscription: its replies carry that api, a limit, and two native
  // compactions, the second written as a delta of the first.
  await bea.applyModel({ provider: "claude-subscription", modelId: "opus" }, "low");
  await (await bea.send("Hello from the person.")).submission.wait(ctx);
  await (await bea.send("Hit the limit.")).submission.wait(ctx).catch(() => undefined);
  for (const words of ["Before the first compaction.", "Before the second compaction."]) {
    await (await bea.send(words)).submission.wait(ctx);
    const main = await bea.main();
    await main.compact(undefined, ctx);
    await main.waitForIdle(ctx);
  }

  // A queued message and an answer being written when the runtime stopped: a slow reply, a
  // second message behind it, and a close mid-stream.
  const slow = fauxProvider({ provider: "claude-slow", api: CLAUDE_AGENT_API, models: [{ id: "slow" }], tokensPerSecond: 4 });
  slow.setResponses(Array.from({ length: 4 }, () => fauxAssistantMessage([fauxText("A long answer, written slowly, ".repeat(20))])));
  models.setProvider(slow.provider);
  await bea.applyModel({ provider: "claude-slow", modelId: "slow" }, "low");
  await bea.send("Start a long answer.");
  await new Promise((resolve) => setTimeout(resolve, 1500));
  await bea.send("Queued while it answers.", undefined, 1, undefined, {
    fromBot: { botId: ada.id, conversationId: (await ada.main()).id },
  });
  await new Promise((resolve) => setTimeout(resolve, 500));

  // Memory, limits, notes, deliveries and usage.
  await manager.registry.updateMemory(ada.id, () => ({ facts: ["Prefers short answers."], checkpoint: 3 }));
  await manager.registry.saveLimit("claude-subscription/opus", {
    model: "claude-subscription/opus", provider: "claude-subscription", account: "Claude", kind: "five_hour",
    resetsAt: 1_767_700_000_000, retryAt: 1_767_700_000_000, at: 1_767_690_000_000,
  } as never);
  if (await manager.registry.claimDelivery("delivery-1")) await manager.registry.acceptDelivery("delivery-1");
  await manager.registry.recordUsage(ada.id, 1, "memory", {
    provider: "faux", model: "faux-1", at: 1_767_690_000_000, input: 12, output: 3, cacheRead: 0, cacheWrite: 0, cost: 0.01,
  });
  await manager.registry.usageSaved();

  // A deleted channel, kept for restore.
  await manager.delete(cy.id);
  await manager.close();
  // The sidebar's groups and order, as releases before the library kept them were left on a
  // machine that has not carried them over yet.
  await db.exec(`
    CREATE TABLE bot_groups (id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL) STRICT;
    CREATE TABLE bot_order (bot_id TEXT PRIMARY KEY, position INTEGER NOT NULL) STRICT;
    CREATE INDEX bot_order_by_position ON bot_order (position);
    INSERT INTO bot_groups VALUES ('g1', 'Helpers', 0);
    INSERT INTO bot_order VALUES ('${bea.id}', 0), ('${ada.id}', 1);
  `);
  await db.close();

  const dump = execFileSync("sqlite3", [path, ".dump"], { encoding: "utf8", maxBuffer: 64 << 20 });
  await writeFile(join(here, "earlier-store.sql"), dump);
  console.log(`wrote earlier-store.sql (${dump.length} bytes)`);
} finally {
  await rm(dir, { recursive: true, force: true });
}
