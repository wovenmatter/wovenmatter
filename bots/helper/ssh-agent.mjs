// Woven SSH agent relay (Settings → GitHub). Runs inside a bot's container (as the `bot` user)
// over a long-lived Docker exec and listens on the socket that SSH and the GitHub CLI launcher use. Each request
// goes to the runtime over stdio and from there to the server, which checks the bot's
// access each time. The relay writes no credentials. Mounted read-only from the runtime's
// shared volume.
//
// It is also the container's SSH_AUTH_SOCK, so ssh offers the key only where it belongs: ssh binds
// each connection to the server's host key first (session-bind@openssh.com), and a connection
// bound to any host but GitHub (argv: GitHub's host keys, base64), or forwarded, gets no key.
// Unbound connections (ssh-add -l, other clients) are answered as before.
//
// Out: { ready: true }   listening (the runtime then writes github.conf)
//      { id, m }   one agent request (base64, without its length prefix)
// In:  { id, m }   its reply
import { chmodSync, mkdirSync, rmSync, statSync } from "node:fs";
import { createServer } from "node:net";
import { dirname } from "node:path";
import { createInterface } from "node:readline";

const [path, ...githubHostKeys] = process.argv.slice(2);
if (!path) {
  process.stderr.write("usage: ssh-agent.mjs <socket> [github-host-key...]\n");
  process.exit(2);
}
const GITHUB = new Set(githubHostKeys);
const FAILURE = Buffer.from([5]);
const SUCCESS = Buffer.from([6]);
const NO_IDENTITIES = Buffer.from([12, 0, 0, 0, 0]);
const MAXIMUM = 256 * 1024;
const waiting = new Map();
let next = 1;
let listening;

/** Removes the socket only if it is still this relay's: a replacement may already listen there. */
function removeOwnSocket() {
  try {
    if (listening && statSync(path).ino === listening) rmSync(path, { force: true });
  } catch {}
}

createInterface({ input: process.stdin })
  .on("line", (line) => {
    try {
      const { id, m } = JSON.parse(line);
      waiting.get(id)?.(Buffer.from(String(m), "base64"));
      waiting.delete(id);
    } catch {}
  })
  // The runtime went away: nobody can answer, so stop listening.
  .on("close", () => {
    removeOwnSocket();
    process.exit(0);
  });

function ask(message) {
  return new Promise((resolve) => {
    const id = next++;
    waiting.set(id, resolve);
    process.stdout.write(`${JSON.stringify({ id, m: message.toString("base64") })}\n`);
    setTimeout(() => {
      if (waiting.delete(id)) resolve(FAILURE);
    }, 30_000).unref();
  });
}

/** The strings of an extension request, or undefined when it is malformed. */
function strings(message, offset, count) {
  const out = [];
  for (let index = 0; index < count; index++) {
    if (offset + 4 > message.length) return undefined;
    const length = message.readUInt32BE(offset);
    if (offset + 4 + length > message.length) return undefined;
    out.push(message.subarray(offset + 4, offset + 4 + length));
    offset += 4 + length;
  }
  return { out, offset };
}

/**
 * One request on a connection: answered here when it is a session binding or the connection is
 * bound elsewhere, otherwise by the runtime.
 */
function handle(connection, message) {
  const kind = message[0];
  if (kind === 27) {
    const name = strings(message, 1, 1);
    if (name?.out[0].toString() === "session-bind@openssh.com") {
      // host key, session id, signature, then whether the connection is being forwarded.
      const bind = strings(message, name.offset, 3);
      if (!bind || bind.offset + 1 !== message.length) return Promise.resolve(FAILURE);
      const github = GITHUB.has(bind.out[0].toString("base64")) && message[bind.offset] === 0;
      if (!github) connection.elsewhere = true;
      return Promise.resolve(SUCCESS);
    }
  }
  if (connection.elsewhere && kind === 11) return Promise.resolve(NO_IDENTITIES);
  if (connection.elsewhere && kind === 13) return Promise.resolve(FAILURE);
  return ask(message);
}

const frame = (body) => {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(body.length);
  return Buffer.concat([length, body]);
};

mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
rmSync(path, { force: true });
const server = createServer((socket) => {
  const connection = { elsewhere: false };
  let pending = Buffer.alloc(0);
  let replies = Promise.resolve();
  socket.on("data", (chunk) => {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length >= 4) {
      const length = pending.readUInt32BE(0);
      if (length === 0 || length > MAXIMUM) return socket.destroy();
      if (pending.length < 4 + length) return;
      const message = Buffer.from(pending.subarray(4, 4 + length));
      pending = pending.subarray(4 + length);
      // Replies go back in request order.
      replies = replies.then(async () => {
        const answer = await handle(connection, message);
        if (!socket.destroyed) socket.write(frame(answer));
      });
    }
  });
  socket.on("error", () => {});
});
server.listen(path, () => {
  chmodSync(path, 0o600);
  listening = statSync(path).ino;
  process.stdout.write(`${JSON.stringify({ ready: true })}\n`);
});
