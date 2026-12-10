import { spawn } from "node:child_process";
import { chmod, mkdir, readdir, readFile, stat, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { join, posix } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { HELPER_MOUNT, helperArchive } from "../src/environment/images.ts";
import { readTar } from "../src/environment/tar.ts";
import { CONTAINER_GIT_DIRECTORY, gitEnvironment, gitFiles, type GitSetup, NO_GIT, WRITE_GIT_FILES } from "../src/host/git.ts";
import { tempDir } from "./helpers.ts";

const HELPER = fileURLToPath(new URL("../helper/", import.meta.url));
const KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl ada";
const SETUPS: GitSetup[] = [
  NO_GIT,
  { publicKey: KEY, hasToken: false, identity: null },
  { publicKey: null, hasToken: true, identity: null },
  { publicKey: KEY, hasToken: true, identity: { name: "Sam", email: "sam@example.com" } },
];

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

let dir: Awaited<ReturnType<typeof tempDir>>;
beforeEach(async () => {
  dir = await tempDir();
});
afterEach(() => dir.cleanup());

// Docker mounts a container's /dev/shm noexec: whatever is there can be read but never run.
describe("the container's GitHub files", () => {
  it("has nothing to run in the git directory", async () => {
    for (const [index, setup] of SETUPS.entries()) {
      const directory = join(dir.path, String(index));
      const files = gitFiles(setup, directory);
      const [, ...args] = WRITE_GIT_FILES;
      const written = await run(process.execPath, args, { input: JSON.stringify({ directory, files }) });
      expect(written).toMatchObject({ code: 0, stderr: "" });
      for (const name of await readdir(directory)) {
        const info = await stat(join(directory, name));
        expect(info.isFile(), name).toBe(true);
        expect(info.mode & 0o111, name).toBe(0);
      }
    }
  });

  it("runs git's credential helper from the helper", async () => {
    for (const setup of SETUPS) {
      const command = /helper = "!(.+)"/.exec(gitFiles(setup).gitconfig ?? "")?.[1];
      expect(command !== undefined).toBe(setup.hasToken);
      if (!command) continue;
      expect(command).not.toContain(CONTAINER_GIT_DIRECTORY);
      expect(command).toBe(`/usr/local/bin/node ${HELPER_MOUNT}/github-cli.mjs woven-git-credential`);
    }
    for (const value of Object.values(gitEnvironment())) expect(value).not.toContain(`${CONTAINER_GIT_DIRECTORY}/bin`);
  });

  it("puts the helper's gh first for everything the bot runs", async () => {
    const entries = new Map(readTar((await helperArchive()).tar).map((entry) => [entry.path, entry]));
    const gh = entries.get("bin/gh");
    expect((gh?.mode ?? 0) & 0o111).toBe(0o111);
    const script = /node (\S+) "\$@"/.exec(gh?.data?.toString() ?? "")?.[1] ?? "";
    expect(posix.dirname(script)).toBe(HELPER_MOUNT);
    expect(entries.has(posix.basename(script))).toBe(true);

    for (const name of ["agent.mjs", "supervisor.mjs"]) {
      expect(await readFile(join(HELPER, name), "utf8")).toContain('import "./github-path.mjs";');
    }
    const show = `await import(${JSON.stringify(join(HELPER, "github-path.mjs"))}); console.log(process.env.PATH); console.log(process.env.WOVEN_GITHUB_BIN)`;
    const { stdout } = await run(process.execPath, ["--input-type=module", "--eval", show], {
      env: { PATH: "/home/bot/.local/bin:/usr/bin", WOVEN_GITHUB_BIN: `${CONTAINER_GIT_DIRECTORY}/bin` },
    });
    expect(stdout).toBe(`${HELPER_MOUNT}/bin:/home/bot/.local/bin:/usr/bin\n${HELPER_MOUNT}/bin\n`);
  });
});

describe("the gh launcher", () => {
  const SIGNED_OUT = 'if [ "$1 $2" = "auth token" ]; then echo "no oauth token found for github.com" >&2; exit 1; fi';

  /** Runs the launcher with a stand-in gh, and Woven's own gh directory before it on PATH. */
  async function launch(args: string[], options: { gh?: string; env?: NodeJS.ProcessEnv; input?: string } = {}): Promise<Result> {
    const woven = join(dir.path, "woven");
    const bin = join(dir.path, "bin");
    for (const [folder, body] of [
      [woven, "echo launched itself; exit 9"],
      [bin, `${options.gh ?? SIGNED_OUT}\necho "gh $* token=$GH_TOKEN"`],
    ] as const) {
      await mkdir(folder, { recursive: true });
      await writeFile(join(folder, "gh"), `#!/bin/sh\n${body}\n`);
      await chmod(join(folder, "gh"), 0o755);
    }
    return run(process.execPath, [join(HELPER, "github-cli.mjs"), ...args], {
      env: { PATH: `${woven}:${bin}:/usr/bin:/bin`, HOME: dir.path, WOVEN_GITHUB_BIN: woven, ...options.env },
      ...(options.input === undefined ? {} : { input: options.input }),
    });
  }

  /** A socket that answers every request with `reply`. */
  async function serve(reply: Buffer): Promise<{ path: string; close: () => void }> {
    const path = `/tmp/wvgh-${process.pid}-${Date.now().toString(36)}.sock`;
    const length = Buffer.alloc(4);
    length.writeUInt32BE(reply.length);
    const server = createServer((socket) => {
      socket.on("error", () => {});
      socket.once("data", () => socket.write(Buffer.concat([length, reply])));
    });
    await new Promise<void>((resolve) => server.listen(path, resolve));
    return { path, close: () => server.close() };
  }

  const tokenReply = (token: string) => {
    const header = Buffer.alloc(5);
    header[0] = 6;
    header.writeUInt32BE(token.length, 1);
    return Buffer.concat([header, Buffer.from(token)]);
  };

  it("says what is missing instead of gh asking for a sign-in", async () => {
    const refusing = await serve(Buffer.from([5]));
    try {
      for (const socket of [undefined, join(dir.path, "missing.sock"), refusing.path]) {
        const env = socket ? { WOVEN_GITHUB_SOCKET: socket } : {};
        for (const args of [["pr", "list"], ["auth", "status"], ["auth", "login"]]) {
          const result = await launch(args, { env });
          expect(result).toMatchObject({ code: 4, stdout: "" });
          expect(result.stderr).toContain("Settings → GitHub");
          expect(result.stderr).not.toContain("gh auth login");
        }
      }
    } finally {
      refusing.close();
    }
    expect((await launch(["pr", "list"])).stderr).toContain("for this machine.");
    expect((await launch(["pr", "list"], { env: { WOVEN_BOT_ID: "ada" } })).stderr).toContain("for this bot and the machine its bots run on.");
  });

  it("runs gh as it is when it needs no account or has its own", async () => {
    expect(await launch(["--version"])).toMatchObject({ code: 0, stdout: "gh --version token=\n" });
    expect(await launch(["pr", "list"], { gh: '[ "$1" = auth ] && exit 0' })).toMatchObject({ code: 0, stdout: "gh pr list token=\n" });
    expect(await launch(["pr", "list"], { env: { GH_TOKEN: "own" } })).toMatchObject({ code: 0, stdout: "gh pr list token=own\n" });
    // A gh from before `gh auth token`.
    const old = 'if [ "$1" = auth ]; then echo \'unknown command "token" for "gh auth"\' >&2; exit 1; fi';
    expect(await launch(["pr", "list"], { gh: old })).toMatchObject({ code: 0, stdout: "gh pr list token=\n" });
  });

  it("gives gh and git the Woven token, and never signs gh in", async () => {
    const server = await serve(tokenReply("woven-token"));
    const env = { WOVEN_GITHUB_SOCKET: server.path };
    try {
      expect(await launch(["pr", "list"], { env })).toMatchObject({ code: 0, stdout: "gh pr list token=woven-token\n" });
      expect(await launch(["auth", "login"], { env })).toMatchObject({ code: 1, stdout: "" });
      const input = "protocol=https\nhost=github.com\n\n";
      expect((await launch(["woven-git-credential", "get"], { env, input })).stdout).toBe(
        "username=x-access-token\npassword=woven-token\n\n",
      );
    } finally {
      server.close();
    }
  });

  it("tells git's user what is missing when the token is gone", async () => {
    const result = await launch(["woven-git-credential", "get"], { input: "protocol=https\nhost=github.com\n\n" });
    expect(result.stdout).toBe("");
    expect(result.stderr).toContain("Settings → GitHub");
  });
});
