import { existsSync } from "node:fs";
import { mkdir, readFile, realpath, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { EnvTarget } from "@earendil-works/pi-durable";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { LocalChannelEnvironment } from "../src/env.ts";
import { tempDir } from "./helpers.ts";

const ctx = BACKGROUND_CONTEXT;

describe("local channel environment", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(() => dir.cleanup());

  it("makes each channel a folder named after it and runs its tools there", async () => {
    const root = join(dir.path, "Woven Matter");
    const env = new LocalChannelEnvironment(root);
    const folder = await env.make("Notes: home/work");
    expect(folder).toBe(join(root, "Notes- home-work"));
    expect(await env.make("Notes: home/work")).toBe(join(root, "Notes- home-work 2"));

    const exec = await env.harnessEnv(folder)({ conversationId: 1 } as unknown as EnvTarget, ctx);
    let output = "";
    const result = await exec!.exec("pwd", { onOutput: (text) => void (output += text) }, ctx);
    expect(result.ok && result.value.exitCode).toBe(0);
    expect(output.trim()).toBe(await realpath(folder));
  });

  it("writes a folder's files out and back, and removes only folders it made", async () => {
    const env = new LocalChannelEnvironment(join(dir.path, "here"));
    const archive = join(dir.path, "files.tar");
    const folder = await env.make("Helper");
    expect(await env.exportFiles(folder, archive)).toBe(false);
    await writeFile(join(folder, "notes.md"), "kept");
    expect(await env.exportFiles(folder, archive)).toBe(true);

    const other = new LocalChannelEnvironment(join(dir.path, "there"));
    const moved = await other.make("Helper");
    await other.importFiles(moved, archive);
    expect(await readFile(join(moved, "notes.md"), "utf8")).toBe("kept");

    const outside = join(dir.path, "mine");
    await mkdir(outside);
    await env.remove(outside);
    expect(existsSync(outside)).toBe(true);
    await env.remove(folder);
    expect(existsSync(folder)).toBe(false);
  });
});
