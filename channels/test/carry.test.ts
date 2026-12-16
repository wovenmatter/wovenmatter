import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { carryEngineFiles } from "../src/carry.ts";
import { socketDirectory, tempDir } from "./helpers.ts";

const ADA = "6f1d2c3b-4a59-4e8f-9a0b-1c2d3e4f5a6b";
const BO = "7a2e3d4c-5b6a-4f9e-8a1b-2c3d4e5f6a7b";

describe("an earlier engine's files", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  beforeEach(async () => {
    dir = await tempDir();
  });
  afterEach(() => dir.cleanup());

  it("are carried into each channel's folder, then the engine's own things go", async () => {
    const source = join(dir.path, "volume");
    await mkdir(join(source, "workspace"), { recursive: true });
    await writeFile(join(source, "workspace", "notes.md"), "kept");
    const archive = execFileSync("tar", ["-cf", "-", "-C", source, "workspace"]);
    const asked: string[] = [];
    let volumes = [`woven-bot-${ADA}-workspace`];
    const engine = createServer((request, reply) => {
      const call = `${request.method} ${request.url}`;
      asked.push(call);
      const send = (value: unknown) => reply.end(JSON.stringify(value));
      if (call === "GET /_ping") return reply.end("OK");
      if (call === "GET /images/json") return send([{ Id: "image" }]);
      if (call === `GET /volumes/woven-bot-${ADA}-workspace`) return send({ Name: "ada" });
      if (call.startsWith("GET /volumes/")) return reply.writeHead(404).end();
      if (call.startsWith("POST /containers/create")) return reply.writeHead(201).end("{}");
      if (call.includes("/archive?path=/workspace")) return reply.end(archive);
      if (call.startsWith("GET /containers/json?all=true&filters=")) return send([{ Id: "channel" }]);
      if (call === "GET /containers/json?all=true") return send([]);
      if (call === "GET /volumes") return send({ Volumes: volumes.map((Name) => ({ Name })) });
      if (call.startsWith("DELETE /volumes/")) volumes = volumes.filter((name) => !call.includes(name));
      if (call === "GET /images/json?all=true") return send([{ Id: "image" }]);
      if (request.method === "DELETE") return reply.writeHead(204).end();
      reply.writeHead(500).end();
    });
    const socket = join(socketDirectory(dir.path, "engine.sock"), "engine.sock");
    await new Promise<void>((resolve) => engine.listen(socket, resolve));
    try {
      const folder = join(dir.path, "Ada");
      const emptied = await carryEngineFiles({
        socket,
        channels: [ADA, BO],
        folder: async () => {
          await mkdir(folder);
          return folder;
        },
        log: () => {},
      });
      expect(emptied).toBe(true);
      expect(await readFile(join(folder, "notes.md"), "utf8")).toBe("kept");
      expect(asked.filter((call) => call.startsWith("DELETE"))).toEqual([
        expect.stringMatching(/^DELETE \/containers\/woven-carry-/),
        "DELETE /containers/channel?force=true&v=true",
        `DELETE /volumes/woven-bot-${ADA}-workspace?force=true`,
        "DELETE /images/image?force=true",
      ]);
    } finally {
      await new Promise((resolve) => engine.close(resolve));
    }
  });
});
