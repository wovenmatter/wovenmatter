// GitHub CLI and git's HTTPS helper fetch the token through the same private
// socket as SSH. Only the command that consumes it receives the bearer token.
import { accessSync, constants } from "node:fs";
import { createConnection } from "node:net";
import { resolve } from "node:path";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);

function githubToken() {
  const path = process.env.WOVEN_GITHUB_SOCKET;
  if (!path) return Promise.resolve();
  return new Promise((resolveToken) => {
    const request = Buffer.from("github-token@wovenmatter");
    const frame = Buffer.alloc(9 + request.length);
    frame.writeUInt32BE(frame.length - 4);
    frame[4] = 27; // SSH_AGENTC_EXTENSION
    frame.writeUInt32BE(request.length, 5);
    request.copy(frame, 9);
    const socket = createConnection(path, () => socket.write(frame));
    let reply = Buffer.alloc(0);
    socket.setTimeout(5000, () => socket.destroy());
    socket.on("error", () => socket.destroy());
    socket.on("close", () => resolveToken());
    socket.on("data", (chunk) => {
      reply = Buffer.concat([reply, chunk]);
      if (reply.length < 4) return;
      const size = reply.readUInt32BE(0);
      if (size < 6 || size > 4101) return socket.destroy();
      if (reply.length < size + 4) return;
      if (reply[4] === 6 && reply.readUInt32BE(5) === size - 5) {
        const token = reply.toString("utf8", 9, size + 4);
        if (/^[!-~]+$/.test(token)) resolveToken(token);
      }
      socket.destroy();
    });
  });
}

async function gitCredential(operation) {
  // Git sends store and erase requests too. Drain their input without retaining
  // it so git never sees a broken pipe. Only answer a get for GitHub over HTTPS.
  const input = createInterface({ input: process.stdin });
  let protocol;
  let host;
  for await (const line of input) {
    if (!line) break;
    if (operation === "get") {
      if (line.startsWith("protocol=")) protocol = line.slice(9);
      if (line.startsWith("host=")) host = line.slice(5);
    }
  }
  if (operation !== "get" || protocol !== "https" || host !== "github.com") return;
  const token = await githubToken();
  if (token) process.stdout.write(`username=x-access-token\npassword=${token}\n\n`);
}

function realGh() {
  const shim = resolve(process.env.WOVEN_GITHUB_BIN ?? "");
  for (const directory of (process.env.PATH ?? "").split(":")) {
    if (resolve(directory) === shim) continue;
    const file = resolve(directory, "gh");
    try {
      accessSync(file, constants.X_OK);
      return file;
    } catch {}
  }
}

if (args[0] === "woven-git-credential") {
  await gitCredential(args[1]);
} else {
  const gh = realGh();
  if (!gh) {
    process.stderr.write("GitHub CLI (gh) is not installed on this machine.\n");
    process.exitCode = 127;
  } else {
    const env = { ...process.env };
    if (!env.GH_TOKEN && !env.GITHUB_TOKEN) {
      const token = await githubToken();
      if (token) {
        // Some gh releases expose token material through auth commands.
        // Woven manages this credential in Settings.
        if (args[0] === "auth") {
          process.stderr.write("Manage the Woven GitHub token in Settings → GitHub. To check access, run gh api user.\n");
          process.exit(1);
        }
        env.GH_TOKEN = token;
      }
    }
    process.execve(gh, [gh, ...args], env);
  }
}
