import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { request } from "node:http";
import type { Readable } from "node:stream";

/** Written in the runtime's data folder once the earlier engine is empty. */
export const EARLIER_ENGINE_EMPTIED = "earlier-engine-emptied";

/**
 * Earlier releases ran each channel's tools in a container of Woven Matter's own Docker engine
 * (a dedicated dockerd on Linux, a Linux VM on a Mac), with its files in the volume
 * `woven-bot-<id>-workspace`. While that engine still answers, each channel's files are copied
 * into its folder here, then everything Woven Matter kept in the engine goes: its containers,
 * volumes and images. A channel whose files could not be copied keeps its volume and the rest of
 * the engine stays; the next start tries again. Returns whether the engine answered and is now empty.
 */
export async function carryEngineFiles(options: {
  /** The earlier engine's Docker socket. */
  readonly socket: string;
  /** Every channel here, live or deleted. */
  readonly channels: readonly string[];
  /** The channel's folder, made when it has none. */
  readonly folder: (channelId: string) => Promise<string>;
  readonly log: (message: string) => void;
}): Promise<boolean> {
  const engine = new Engine(options.socket);
  if (!(await engine.answers())) return false;
  const image = (await engine.json<{ Id: string }[]>("GET", "/images/json"))?.[0]?.Id;
  for (const channelId of options.channels) {
    const volume = `woven-bot-${channelId}-workspace`;
    if ((await engine.json("GET", `/volumes/${volume}`)) === undefined) continue;
    try {
      if (!image) throw new Error("the engine has no image to read the files with");
      const folder = await options.folder(channelId);
      const name = `woven-carry-${randomUUID().slice(0, 8)}`;
      await engine.json("POST", `/containers/create?name=${name}`, {
        Image: image,
        HostConfig: { Mounts: [{ Type: "volume", Source: volume, Target: "/workspace", ReadOnly: true }], NetworkMode: "none" },
      });
      try {
        // The archive's entries are under `workspace/`.
        await extract(await engine.stream(`/containers/${name}/archive?path=/workspace`), folder);
      } finally {
        await engine.json("DELETE", `/containers/${name}?force=true`).catch(() => undefined);
      }
      // Only what was carried goes: the channel's containers, then its volume.
      const filter = encodeURIComponent(JSON.stringify({ volume: [volume] }));
      for (const container of (await engine.json<{ Id: string }[]>("GET", `/containers/json?all=true&filters=${filter}`)) ?? []) {
        await engine.json("DELETE", `/containers/${container.Id}?force=true&v=true`);
      }
      await engine.json("DELETE", `/volumes/${volume}?force=true`);
      options.log(`channel ${channelId}: carried its files from the earlier engine`);
    } catch (error) {
      options.log(`channel ${channelId}: its files stay in the earlier engine for now: ${String(error)}`);
    }
  }
  // The rest goes once no channel's files are left in it, including a channel another store lists.
  const volumes = (await engine.json<{ Volumes: { Name: string }[] | null }>("GET", "/volumes"))?.Volumes ?? [];
  if (volumes.some((volume) => /^woven-bot-.+-workspace$/.test(volume.Name))) return false;
  for (const container of (await engine.json<{ Id: string }[]>("GET", "/containers/json?all=true")) ?? []) {
    await engine.json("DELETE", `/containers/${container.Id}?force=true&v=true`).catch(() => undefined);
  }
  for (const volume of volumes) {
    await engine.json("DELETE", `/volumes/${encodeURIComponent(volume.Name)}?force=true`).catch(() => undefined);
  }
  for (const found of (await engine.json<{ Id: string }[]>("GET", "/images/json?all=true")) ?? []) {
    await engine.json("DELETE", `/images/${found.Id}?force=true`).catch(() => undefined);
  }
  options.log("the earlier engine's containers, volumes and images are removed");
  return true;
}

/** Writes a tar stream of `workspace/…` entries into `folder`. */
function extract(archive: Readable, folder: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const tar = spawn("tar", ["-xf", "-", "-C", folder, "--strip-components=1"], { stdio: ["pipe", "ignore", "pipe"] });
    let errors = "";
    tar.stderr.on("data", (chunk) => void (errors += String(chunk)));
    tar.on("error", reject);
    tar.on("close", (code) => (code === 0 ? resolve() : reject(new Error(`tar exited ${code}: ${errors.trim()}`))));
    tar.stdin.on("error", () => undefined);
    archive.on("error", (error) => {
      tar.kill();
      reject(error);
    });
    archive.pipe(tar.stdin);
  });
}

/** The few Docker Engine API calls the carry makes, over its Unix socket. */
class Engine {
  readonly #socket: string;

  constructor(socket: string) {
    this.#socket = socket;
  }

  async answers(): Promise<boolean> {
    return (await this.json("GET", "/_ping", undefined, 5_000).catch(() => undefined)) !== undefined;
  }

  /** The reply's JSON; undefined for a 404. */
  async json<T = unknown>(method: string, path: string, body?: unknown, timeoutMs = 120_000): Promise<T | undefined> {
    const reply = await this.#send(method, path, body, timeoutMs);
    const chunks: Buffer[] = [];
    for await (const chunk of reply) chunks.push(chunk as Buffer);
    const text = Buffer.concat(chunks).toString("utf8");
    if (reply.statusCode === 404) return undefined;
    if ((reply.statusCode ?? 500) >= 300) throw new Error(`${method} ${path}: ${reply.statusCode} ${text.trim()}`);
    if (!text) return {} as T;
    try {
      return JSON.parse(text) as T;
    } catch {
      return text as T;
    }
  }

  async stream(path: string): Promise<Readable> {
    // A stream that stalls this long ends the copy; the next start tries again.
    const reply = await this.#send("GET", path, undefined, 300_000);
    if (reply.statusCode !== 200) {
      reply.resume();
      throw new Error(`GET ${path}: ${reply.statusCode}`);
    }
    return reply;
  }

  #send(method: string, path: string, body: unknown, timeoutMs: number) {
    return new Promise<import("node:http").IncomingMessage>((resolve, reject) => {
      const payload = body === undefined ? undefined : JSON.stringify(body);
      const sent = request(
        {
          socketPath: this.#socket,
          path,
          method,
          headers: payload ? { "content-type": "application/json", "content-length": Buffer.byteLength(payload) } : {},
        },
        resolve,
      );
      sent.on("error", reject);
      if (timeoutMs > 0) sent.setTimeout(timeoutMs, () => sent.destroy(new Error(`${method} ${path} timed out`)));
      sent.end(payload);
    });
  }
}
