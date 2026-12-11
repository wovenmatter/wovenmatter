import { type ChildProcess, spawn, spawnSync } from "node:child_process";
import { once, EventEmitter } from "node:events";
import { chmod, cp, lstat, mkdir, readdir, readFile, readlink, rm, stat, symlink, writeFile } from "node:fs/promises";
import { createConnection, createServer } from "node:net";
import { join, posix } from "node:path";
import { PassThrough } from "node:stream";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { ContainerGitHub } from "../src/environment/github.ts";
import { HELPER_MOUNT, helperArchive } from "../src/environment/images.ts";
import { readTar } from "../src/environment/tar.ts";
import {
  AGENT_NOT_LISTENING,
  CONTAINER_GIT_DIRECTORY,
  GITHUB_HOST_KEYS,
  type GitSetup,
  gitAgentSocket,
  gitEnvironment,
  gitFiles,
  HELPER_BIN,
  NO_GIT,
  WRITE_GIT_FILES,
} from "../src/host/git.ts";
import { socketDirectory, tempDir } from "./helpers.ts";

const HELPER = fileURLToPath(new URL("../helper/", import.meta.url));
const KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl ada";
const WITH_KEY: GitSetup = { publicKey: KEY, hasToken: false, identity: null };
const WITH_BOTH: GitSetup = { publicKey: KEY, hasToken: true, identity: { name: "Sam", email: "sam@example.com" } };

type Result = { code: number | null; stdout: string; stderr: string };

function run(file: string, args: readonly string[], options: { env?: NodeJS.ProcessEnv; input?: string } = {}): Promise<Result> {
  return new Promise((resolve, reject) => {
    const child = spawn(file, args, { env: options.env ?? process.env, timeout: 15_000 });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (data) => (stdout += data));
    child.stderr.on("data", (data) => (stderr += data));
    child.on("error", reject);
    child.on("close", (code) => resolve({ code, stdout, stderr }));
    child.stdin.on("error", () => {});
    child.stdin.end(options.input ?? "");
  });
}

const write = (directory: string, files: object, socket?: string) =>
  run(process.execPath, WRITE_GIT_FILES.slice(1), { input: JSON.stringify({ directory, files, ...(socket ? { socket } : {}) }) });

const string = (value: Buffer | string) => {
  const data = Buffer.from(value);
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  return Buffer.concat([length, data]);
};
const frame = (body: Buffer) => string(body);

/** An SSH agent client on `path`: one request at a time, replies without their length. */
async function agentClient(path: string) {
  const socket = createConnection(path);
  await once(socket, "connect");
  let pending = Buffer.alloc(0);
  const waiting: ((reply: Buffer) => void)[] = [];
  socket.on("data", (chunk: Buffer) => {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length >= 4 && pending.length >= 4 + pending.readUInt32BE(0)) {
      const length = pending.readUInt32BE(0);
      waiting.shift()?.(Buffer.from(pending.subarray(4, 4 + length)));
      pending = pending.subarray(4 + length);
    }
  });
  return {
    request: (body: Buffer) =>
      new Promise<Buffer>((resolve) => {
        waiting.push(resolve);
        socket.write(frame(body));
      }),
    close: () => socket.destroy(),
  };
}

const sessionBind = (hostKey: Buffer, forwarding = false) =>
  Buffer.concat([
    Buffer.from([27]),
    string("session-bind@openssh.com"),
    string(hostKey),
    string("session"),
    string("signature"),
    Buffer.from([forwarding ? 1 : 0]),
  ]);
const IDENTITY = Buffer.concat([Buffer.from([12, 0, 0, 0, 1]), string("key"), string("comment")]);

let dir: Awaited<ReturnType<typeof tempDir>>;
let sockets: string;
beforeEach(async () => {
  dir = await tempDir();
  sockets = socketDirectory(dir.path, "woven-github/agent.sock");
});
afterEach(async () => {
  if (sockets !== dir.path) await rm(sockets, { recursive: true, force: true });
  await dir.cleanup();
});

// Docker mounts a container's /dev/shm noexec. Its bin links to the helper, which can run.
describe("the container's GitHub files", () => {
  it("links bin to the helper's launchers and has nothing else to run", async () => {
    const directory = join(dir.path, "github");
    // A folder the previous runtime wrote, with gh inside it, becomes the link.
    await mkdir(join(directory, "bin"), { recursive: true });
    await writeFile(join(directory, "bin/gh"), "old");
    expect(await write(directory, gitFiles(WITH_BOTH, true, directory))).toMatchObject({ code: 0, stderr: "" });
    expect(await readlink(join(directory, "bin"))).toBe(HELPER_BIN);
    for (const name of await readdir(directory)) {
      const info = await lstat(join(directory, name));
      if (name === "bin") continue;
      expect(info.isFile(), name).toBe(true);
      expect(info.mode & 0o111, name).toBe(0);
    }
    const gitconfig = await readFile(join(directory, "gitconfig"), "utf8");
    expect(gitconfig).toContain(`helper = "!/usr/local/bin/node ${HELPER_MOUNT}/github-cli.mjs woven-git-credential"`);
    expect(gitconfig).not.toContain(directory);

    const archive = new Map(readTar((await helperArchive()).tar).map((entry) => [entry.path, entry]));
    for (const name of ["gh", "ssh"]) expect((archive.get(`bin/${name}`)?.mode ?? 0) & 0o111, name).toBe(0o111);
    const script = /node (\S+) "\$@"/.exec(archive.get("bin/gh")?.data?.toString() ?? "")?.[1] ?? "";
    expect(posix.dirname(script)).toBe(HELPER_MOUNT);
    expect(archive.has(posix.basename(script))).toBe(true);
  });

  it("removes everything when access is off", async () => {
    const directory = join(dir.path, "github");
    await write(directory, gitFiles(WITH_BOTH, true, directory));
    expect(await write(directory, gitFiles({ ...NO_GIT, identity: WITH_BOTH.identity }, false, directory))).toMatchObject({ code: 0 });
    expect((await readdir(directory)).sort()).toEqual(["gitconfig", "known_hosts", "ssh_config"]);
    expect(await readFile(join(directory, "gitconfig"), "utf8")).toBe('[user]\n\tname = "Sam"\n\temail = "sam@example.com"\n');
    expect(await readFile(join(directory, "ssh_config"), "utf8")).not.toContain("github.conf");
  });

  it("never names a socket nobody listens on", async () => {
    // Without the relay the files are as if access were off, whatever the setup.
    const files = gitFiles(WITH_BOTH, false);
    expect(JSON.stringify(files)).not.toContain(gitAgentSocket());
    expect(files["github.conf"]).toBeNull();
    expect(files.bin).toBeNull();

    // The writer connects first, and writes nothing when that fails.
    const directory = join(sockets, "woven-github");
    const socket = gitAgentSocket(directory);
    expect(await write(directory, gitFiles(WITH_KEY, true, directory), socket)).toMatchObject({ code: AGENT_NOT_LISTENING });
    await expect(stat(directory)).rejects.toThrow();
    const server = createServer((connection) => connection.destroy());
    await mkdir(directory, { recursive: true });
    await new Promise<void>((resolve) => server.listen(socket, resolve));
    try {
      expect(await write(directory, gitFiles(WITH_KEY, true, directory), socket)).toMatchObject({ code: 0 });
      expect(await readFile(join(directory, "github.conf"), "utf8")).toContain(`IdentityAgent "${socket}"`);
    } finally {
      server.close();
    }
  });

  it("gives every process the relay as its agent", () => {
    const environment = gitEnvironment();
    expect(environment.SSH_AUTH_SOCK).toBe(`${CONTAINER_GIT_DIRECTORY}/agent.sock`);
    expect(environment.WOVEN_GITHUB_BIN).toBe(`${CONTAINER_GIT_DIRECTORY}/bin`);
  });
});

/** A stand-in engine: relays run here from the helper, the writer runs here too. */
class Engine {
  readonly spawned: string[][] = [];
  readonly relays: ChildProcess[] = [];
  /** Relays that say they listen but do not (one from before the container restarted). */
  stale = 0;
  /** Relays that never listen. */
  broken = false;

  spawn(_container: string, cmd: readonly string[]) {
    this.spawned.push([...cmd]);
    if (this.stale > 0 || this.broken) {
      const stale = this.stale-- > 0;
      const relay = Object.assign(new EventEmitter(), {
        stdin: new PassThrough(),
        stdout: new PassThrough(),
        kill: () => relay.emit("exit", null),
      });
      if (stale) relay.stdout.write('{"ready":true}\n');
      else setImmediate(() => relay.emit("exit", 1));
      return relay;
    }
    const [, script, ...args] = cmd;
    const relay = spawn(process.execPath, [join(HELPER, posix.basename(script ?? "")), ...args], { stdio: "pipe" });
    this.relays.push(relay);
    return relay;
  }

  run(_container: string, cmd: readonly string[], options: { input?: string | Buffer }) {
    return run(process.execPath, cmd.slice(1), { input: String(options.input ?? "") });
  }

  close() {
    for (const relay of this.relays) relay.kill();
  }
}

describe("a bot's relay and files", () => {
  async function setUp(setup: () => GitSetup) {
    const engine = new Engine();
    const directory = join(sockets, "woven-github");
    const logs: string[] = [];
    const github = new ContainerGitHub({
      engine: engine as never,
      container: (botId) => `woven-bot-${botId}`,
      user: "bot",
      git: async () => setup(),
      sshAgent: async () => Buffer.from([5]),
      directory,
      retryMs: 0,
      log: (message) => logs.push(message),
    });
    return { engine, github, directory, logs };
  }

  const listening = (socket: string) =>
    new Promise<boolean>((resolve) => {
      const client = createConnection(socket, () => {
        client.destroy();
        resolve(true);
      });
      client.on("error", () => resolve(false));
    });

  it("starts a relay in the restarted container before naming it", async () => {
    const { engine, github, directory } = await setUp(() => WITH_KEY);
    try {
      // The relay from before the restart still says it listens.
      engine.stale = 1;
      await github.sync("ada", true);
      expect(engine.spawned).toHaveLength(2);
      expect(engine.spawned[1]?.slice(3)).toEqual(GITHUB_HOST_KEYS);
      expect(await readFile(join(directory, "github.conf"), "utf8")).toContain(gitAgentSocket(directory));
      expect(await listening(gitAgentSocket(directory))).toBe(true);
    } finally {
      github.close();
      engine.close();
    }
  });

  it("leaves the agent out while no relay listens, and stops the relay when access goes off", async () => {
    let setup = WITH_BOTH;
    const { engine, github, directory } = await setUp(() => setup);
    try {
      engine.broken = true;
      await github.sync("ada", true);
      await expect(stat(join(directory, "github.conf"))).rejects.toThrow();
      expect(await readFile(join(directory, "gitconfig"), "utf8")).not.toContain("credential");

      engine.broken = false;
      await github.sync("ada");
      expect(await readFile(join(directory, "github.conf"), "utf8")).toContain("IdentityAgent");
      const relay = engine.relays[0];

      setup = NO_GIT;
      await github.sync("ada");
      await expect(stat(join(directory, "github.conf"))).rejects.toThrow();
      await expect(lstat(join(directory, "bin"))).rejects.toThrow();
      if (relay?.exitCode === null && relay.signalCode === null) await once(relay, "exit");
      expect(await listening(gitAgentSocket(directory))).toBe(false);
    } finally {
      github.close();
      engine.close();
    }
  });
});

describe("the relay as SSH_AUTH_SOCK", () => {
  it("lists and uses the key only on connections to GitHub", async () => {
    const socket = join(sockets, "agent.sock");
    const relay = spawn(process.execPath, [join(HELPER, "ssh-agent.mjs"), socket, ...GITHUB_HOST_KEYS], { stdio: "pipe" });
    const forwarded: number[] = [];
    try {
      const lines = relay.stdout.setEncoding("utf8");
      let buffered = "";
      const ready = new Promise<void>((resolve) => {
        lines.on("data", (chunk: string) => {
          buffered += chunk;
          for (let end = buffered.indexOf("\n"); end >= 0; end = buffered.indexOf("\n")) {
            const line = JSON.parse(buffered.slice(0, end)) as { ready?: boolean; id?: number; m?: string };
            buffered = buffered.slice(end + 1);
            if (line.ready) resolve();
            if (line.id === undefined) continue;
            const kind = Buffer.from(line.m ?? "", "base64")[0] ?? 0;
            forwarded.push(kind);
            const reply = kind === 11 ? IDENTITY : kind === 13 ? Buffer.concat([Buffer.from([14]), string("signed")]) : Buffer.from([5]);
            relay.stdin.write(`${JSON.stringify({ id: line.id, m: reply.toString("base64") })}\n`);
          }
        });
      });
      await ready;
      const github = Buffer.from(GITHUB_HOST_KEYS[0] ?? "", "base64");
      const sign = Buffer.concat([Buffer.from([13]), string("key"), string("data"), Buffer.alloc(4)]);

      // ssh-add -l: no binding.
      const listing = await agentClient(socket);
      expect(await listing.request(Buffer.from([11]))).toEqual(IDENTITY);
      listing.close();

      const toGitHub = await agentClient(socket);
      expect(await toGitHub.request(sessionBind(github))).toEqual(Buffer.from([6]));
      expect(await toGitHub.request(Buffer.from([11]))).toEqual(IDENTITY);
      expect((await toGitHub.request(sign))[0]).toBe(14);
      toGitHub.close();
      expect(forwarded).toEqual([11, 11, 13]);

      for (const bind of [sessionBind(Buffer.from("another host's key")), sessionBind(github, true)]) {
        const elsewhere = await agentClient(socket);
        expect(await elsewhere.request(bind)).toEqual(Buffer.from([6]));
        expect(await elsewhere.request(Buffer.from([11]))).toEqual(Buffer.from([12, 0, 0, 0, 0]));
        expect(await elsewhere.request(sign)).toEqual(Buffer.from([5]));
        elsewhere.close();
      }
      expect(forwarded).toEqual([11, 11, 13]);
    } finally {
      relay.kill();
    }
  });
});

describe("plain ssh", () => {
  /** The container's layout: bin links to the helper's launchers, the files beside it. */
  async function layout(setup: GitSetup) {
    const directory = join(dir.path, "github");
    const files = gitFiles(setup, true, directory);
    files.bin = { link: join(HELPER, "bin") };
    expect(await write(directory, files)).toMatchObject({ code: 0 });
    const real = join(dir.path, "real");
    await mkdir(real);
    await writeFile(join(real, "ssh"), '#!/bin/sh\necho "ssh $*"\n');
    await chmod(join(real, "ssh"), 0o755);
    return { directory, path: `${join(directory, "bin")}:${real}:/usr/bin:/bin` };
  }
  const shell = (command: string, path: string) => run("/bin/sh", ["-c", command], { env: { PATH: path, HOME: dir.path } });

  it("reads Woven's settings while the key is on, and runs the next ssh", async () => {
    const on = await layout(WITH_KEY);
    expect(await shell("ssh -T git@github.com", on.path)).toMatchObject({
      code: 0,
      stdout: `ssh -F ${join(on.directory, "ssh_config")} -T git@github.com\n`,
    });
    await write(on.directory, { "github.conf": null });
    expect((await shell("ssh -T git@github.com", on.path)).stdout).toBe("ssh -T git@github.com\n");

    // Another Woven launcher folder first (a dev build's session inside the app's): no loop.
    const other = join(dir.path, "other");
    await mkdir(join(other, "bin"), { recursive: true });
    await cp(join(HELPER, "bin/ssh"), join(other, "bin/ssh"));
    await writeFile(join(other, "ssh_config"), "");
    expect((await shell("ssh -V", `${join(other, "bin")}:${on.path}`)).stdout).toBe("ssh -V\n");
    expect(await shell("ssh -V", `${join(on.directory, "bin")}:/nowhere`)).toMatchObject({ code: 127 });
  });

  const openssh = spawnSync("ssh", ["-V"]).status === 0;
  it.skipIf(!openssh)("sends github.com to the relay and leaves other hosts to the user's settings", async () => {
    const { directory } = await layout(WITH_KEY);
    const resolved = async (host: string) =>
      (await run("ssh", ["-F", join(directory, "ssh_config"), "-G", host], { env: { ...process.env, HOME: dir.path } })).stdout;
    const github = await resolved("github.com");
    expect(github).toContain(`identityagent ${gitAgentSocket(directory)}`);
    expect(github).toContain("user git");
    expect(github).toContain(`userknownhostsfile ${join(directory, "known_hosts")}`);
    expect(await resolved("example.com")).not.toContain(directory);
  });
});

describe("the gh launcher", () => {
  const SIGNED_OUT = 'if [ "$1 $2" = "auth token" ]; then echo "no oauth token found for github.com" >&2; exit 1; fi';

  /** Runs the launcher with a stand-in gh, and Woven's own gh folder before it on PATH. */
  async function launch(args: string[], options: { gh?: string; env?: NodeJS.ProcessEnv; input?: string } = {}): Promise<Result> {
    const woven = join(dir.path, "woven", "bin");
    const bin = join(dir.path, "bin");
    for (const [folder, body] of [
      [woven, "echo launched itself; exit 9"],
      [bin, `${options.gh ?? SIGNED_OUT}\necho "gh $* token=$GH_TOKEN"`],
    ] as const) {
      await mkdir(folder, { recursive: true });
      await writeFile(join(folder, "gh"), `#!/bin/sh\n${body}\n`);
      await chmod(join(folder, "gh"), 0o755);
    }
    await writeFile(join(dir.path, "woven", "ssh_config"), "");
    return run(process.execPath, [join(HELPER, "github-cli.mjs"), ...args], {
      env: { PATH: `${woven}:${bin}:/usr/bin:/bin`, HOME: dir.path, ...options.env },
      ...(options.input === undefined ? {} : { input: options.input }),
    });
  }

  /** A socket that answers every request with `reply`. */
  async function serve(reply: Buffer): Promise<{ path: string; close: () => void }> {
    const path = join(sockets, "token.sock");
    const server = createServer((socket) => {
      socket.on("error", () => {});
      socket.once("data", () => socket.write(frame(reply)));
    });
    await new Promise<void>((resolve) => server.listen(path, resolve));
    return { path, close: () => server.close() };
  }

  it("says to add a token in Settings instead of gh asking for a sign-in", async () => {
    for (const args of [["pr", "list"], ["auth", "status"], ["auth", "login"]]) {
      const result = await launch(args);
      expect(result).toMatchObject({ code: 4, stdout: "" });
      expect(result.stderr).toBe("No GitHub token is set. Add one in Woven Matter, in Settings → GitHub.\n");
    }
    expect(await launch(["--version"])).toMatchObject({ code: 0, stdout: "gh --version token=\n" });
    expect(await launch(["pr", "list"], { gh: '[ "$1" = auth ] && exit 0' })).toMatchObject({ stdout: "gh pr list token=\n" });
    expect(await launch(["pr", "list"], { env: { GH_TOKEN: "own" } })).toMatchObject({ stdout: "gh pr list token=own\n" });
    const credential = await launch(["woven-git-credential", "get"], { input: "protocol=https\nhost=github.com\n\n" });
    expect(credential).toMatchObject({ stdout: "", stderr: expect.stringContaining("Settings → GitHub") });
  });

  it("gives gh and git the Woven token, and reports it in gh auth status", async () => {
    const token = Buffer.from("woven-token");
    const server = await serve(Buffer.concat([Buffer.from([6]), string(token)]));
    const env = { WOVEN_GITHUB_SOCKET: server.path };
    try {
      expect(await launch(["pr", "list"], { env })).toMatchObject({ code: 0, stdout: "gh pr list token=woven-token\n" });
      expect(await launch(["auth", "status"], { env })).toMatchObject({ code: 0, stdout: "gh auth status token=woven-token\n" });
      for (const args of [["auth", "status", "--show-token"], ["auth", "token"], ["auth", "login"]]) {
        expect(await launch(args, { env })).toMatchObject({ code: 1, stdout: "" });
      }
      const input = "protocol=https\nhost=github.com\n\n";
      expect((await launch(["woven-git-credential", "get"], { env, input })).stdout).toBe(
        "username=x-access-token\npassword=woven-token\n\n",
      );
    } finally {
      server.close();
    }
  });
});

it("links a container's bin to a folder that exists in the helper", async () => {
  expect(HELPER_BIN).toBe(`${HELPER_MOUNT}/bin`);
  await symlink(join(HELPER, "bin"), join(dir.path, "bin"));
  expect((await stat(join(dir.path, "bin", "gh"))).mode & 0o111).toBe(0o111);
});
