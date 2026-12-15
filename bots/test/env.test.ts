import { existsSync } from "node:fs";
import { readFile, realpath, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { EnvTarget } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { LocalBotEnvironment } from "../src/env.ts";
import { tempDir } from "./helpers.ts";

const BOT = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
const ctx = BACKGROUND_CONTEXT;

describe("local channel environment", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(() => dir.cleanup());

  it("runs a channel's tools on this machine in its own folder", async () => {
    const env = new LocalBotEnvironment(join(dir.path, "files"));
    const exec = await env.harnessEnv(BOT)({ conversationId: 1 } as unknown as EnvTarget, ctx);
    let output = "";
    const result = await exec!.exec("pwd", { onOutput: (text) => void (output += text) }, ctx);
    expect(result.ok && result.value.exitCode).toBe(0);
    expect(output.trim()).toBe(await realpath(env.folder(BOT)));
  });

  it("writes a channel's files out and back, and purges them", async () => {
    const env = new LocalBotEnvironment(join(dir.path, "files"));
    const archive = join(dir.path, `${BOT}.tar`);
    expect(await env.exportFiles(BOT, archive)).toBe(false);

    await env.harnessEnv(BOT)({ conversationId: 1 } as unknown as EnvTarget, ctx);
    await writeFile(join(env.folder(BOT), "notes.md"), "kept");
    expect(await env.exportFiles(BOT, archive)).toBe(true);

    await writeFile(join(env.folder(BOT), "stray.txt"), "replaced");
    const other = new LocalBotEnvironment(join(dir.path, "elsewhere"));
    await other.importFiles(BOT, archive);
    await env.importFiles(BOT, archive);
    for (const folder of [env.folder(BOT), other.folder(BOT)]) {
      expect(await readFile(join(folder, "notes.md"), "utf8")).toBe("kept");
      expect(existsSync(join(folder, "stray.txt"))).toBe(false);
    }

    await env.purge(BOT);
    expect(existsSync(env.folder(BOT))).toBe(false);
  });
});
