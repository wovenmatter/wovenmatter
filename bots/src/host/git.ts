import { createHash } from "node:crypto";

import { HELPER_MOUNT } from "../environment/images.ts";
import type { GitSetup } from "../protocol.ts";

export type { GitSetup };

/**
 * Settings → GitHub for bots: the public half of the user's GitHub SSH key while the bot may use
 * it, token availability, and the commit identity (`git.setup`). SSH signatures and token requests
 * go through the in-container relay (helper/ssh-agent.mjs) to the server (`git.agent`).
 */
export const NO_GIT: GitSetup = { publicKey: null, hasToken: false, identity: null };

/**
 * The container's /dev/shm, a tmpfs for the socket and configuration. It is empty after a
 * container start and written again before the agent runs. Docker mounts it noexec, so its `bin`
 * (first on the image's PATH) is a link to the helper's launchers, which can run.
 */
export const CONTAINER_GIT_DIRECTORY = "/dev/shm/woven-github";

// GitHub's published SSH host keys (https://api.github.com/meta, `ssh_keys`).
export const GITHUB_KNOWN_HOSTS = `github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=
`;

const quoted = (path: string) => `"${path}"`;
// ASCII control characters (line breaks included) are dropped: a value never starts a new section.
const gitQuoted = (value: string) =>
  `"${value.replace(/[\u0000-\u001f\u007f]/g, "").replaceAll("\\", "\\\\").replaceAll('"', '\\"')}"`;
const join = (directory: string, name: string) => `${directory.replace(/\/$/, "")}/${name}`;

/** The relay's socket, which github.conf names as github.com's agent. */
export const gitAgentSocket = (directory = CONTAINER_GIT_DIRECTORY) => join(directory, "agent.sock");

/** The public halves of GitHub's host keys: the relay offers the key only to connections bound to these. */
export const GITHUB_HOST_KEYS = GITHUB_KNOWN_HOSTS.trim()
  .split("\n")
  .map((line) => line.split(" ")[2] ?? "");

/** The helper's `gh` and `ssh` launchers (helper/bin), which the container's `bin` links to. */
export const HELPER_BIN = `${HELPER_MOUNT}/bin`;

/** git's HTTPS credential helper: run from the helper, which can run. */
export const CREDENTIAL_HELPER = `!/usr/local/bin/node ${HELPER_MOUNT}/github-cli.mjs woven-git-credential`;

export type GitFile = string | { readonly link: string } | null;

/**
 * File name → contents, a link, or null to remove it. The files contain no private key or token.
 * `agent`: the relay listens. Without it nothing points at its socket, as if access were off.
 */
export function gitFiles(setup: GitSetup, agent: boolean, directory = CONTAINER_GIT_DIRECTORY): Record<string, GitFile> {
  const publicKey = agent ? setup.publicKey : null;
  const hasToken = agent && setup.hasToken;
  // With a key, github.com gets it alone; every other host keeps the user's own settings.
  const files: Record<string, GitFile> = {
    bin: publicKey || hasToken ? { link: HELPER_BIN } : null,
    ssh_config: publicKey
      ? `# Written by Woven Matter (Settings → GitHub).
Include ${quoted(join(directory, "github.conf"))}
Match host "!github.com,*"
  Include ~/.ssh/config
  Include /etc/ssh/ssh_config
`
      : `# Written by Woven Matter (Settings → GitHub). No key is set: your own SSH settings apply.
Include ~/.ssh/config
Include /etc/ssh/ssh_config
`,
    known_hosts: GITHUB_KNOWN_HOSTS,
    id_github: null,
    "id_github.pub": null,
    "github.conf": null,
    gitconfig: null,
  };
  if (publicKey) {
    files["id_github.pub"] = `${publicKey}\n`;
    files["github.conf"] = `Host github.com
  HostName github.com
  User git
  IdentityAgent ${quoted(gitAgentSocket(directory))}
  IdentityFile ${quoted(join(directory, "id_github.pub"))}
  IdentitiesOnly yes
  UserKnownHostsFile ${quoted(join(directory, "known_hosts"))}
  StrictHostKeyChecking yes
`;
  }
  const identity = setup.identity;
  let text = "";
  if (identity && (identity.name || identity.email)) {
    text += "[user]\n";
    if (identity.name) text += `\tname = ${gitQuoted(identity.name)}\n`;
    if (identity.email) text += `\temail = ${gitQuoted(identity.email)}\n`;
  }
  if (hasToken) {
    // Reset other helpers for this host so they cannot persist the Woven token.
    text += `[credential "https://github.com"]\n\thelper =\n\thelper = ${gitQuoted(CREDENTIAL_HELPER)}\n`;
  } else if (publicKey) {
    text += '[url "git@github.com:"]\n\tinsteadOf = https://github.com/\n';
  }
  if (text) files.gitconfig = text;
  return files;
}

/**
 * The variables every process in a bot's container starts with (the container's own `Env`, and
 * the agent's). Until the files are written (a container that just started), ssh runs as usual
 * rather than failing on a missing `-F` file. git appends ` "$@"` to a command with shell syntax.
 * `SSH_AUTH_SOCK` is the relay, which lists and uses the key only on connections to GitHub.
 */
export function gitEnvironment(directory = CONTAINER_GIT_DIRECTORY): Record<string, string> {
  return {
    GIT_SSH_COMMAND: `f='${join(directory, "ssh_config")}'; [ -f "$f" ] && set -- -F "$f" "$@"; exec ssh`,
    GIT_SSH_VARIANT: "ssh",
    WOVEN_GITHUB_SOCKET: gitAgentSocket(directory),
    SSH_AUTH_SOCK: gitAgentSocket(directory),
    WOVEN_GITHUB_BIN: join(directory, "bin"),
    GIT_CONFIG_COUNT: "1",
    GIT_CONFIG_KEY_0: "include.path",
    GIT_CONFIG_VALUE_0: join(directory, "gitconfig"),
  };
}

/** The writer's exit code when the relay's socket does not answer: nothing was written. */
export const AGENT_NOT_LISTENING = 3;

/**
 * Run as the bot user with the JSON `{directory, files, socket?}` on stdin; writes privately,
 * atomically. With `socket`, it first connects to it, and writes nothing if nobody listens there.
 */
export const WRITE_GIT_FILES = [
  "node",
  "-e",
  [
    "const fs=require('fs'),path=require('path'),net=require('net');let input='';",
    "const listening=(socket)=>new Promise((resolve)=>{const c=net.connect(socket,()=>{c.destroy();resolve(true)});",
    "c.on('error',()=>resolve(false));c.setTimeout(5000,()=>{c.destroy();resolve(false)})});",
    "process.stdin.on('data',d=>input+=d).on('end',async()=>{",
    "const {directory,files,socket}=JSON.parse(input);",
    `if(socket&&!(await listening(socket))){process.exitCode=${AGENT_NOT_LISTENING};return}`,
    "fs.mkdirSync(directory,{recursive:true,mode:0o700});fs.chmodSync(directory,0o700);",
    "for(const [name,value] of Object.entries(files)){const file=path.join(directory,name);",
    "if(value===null){fs.rmSync(file,{recursive:true,force:true});continue}",
    "const temporary=file+'.'+process.pid+'.tmp';",
    "if(typeof value==='object'){fs.rmSync(temporary,{force:true});fs.symlinkSync(value.link,temporary);",
    "try{if(!fs.lstatSync(file).isSymbolicLink())fs.rmSync(file,{recursive:true,force:true})}catch{}",
    "fs.renameSync(temporary,file);continue}",
    "fs.writeFileSync(temporary,value,{mode:0o600});fs.renameSync(temporary,file)}})",
  ].join(""),
] as const;

export function validGitSetup(value: unknown): GitSetup {
  if (!value || typeof value !== "object") return NO_GIT;
  const record = value as Record<string, unknown>;
  const identity = record.identity as Record<string, unknown> | null | undefined;
  const key = typeof record.publicKey === "string" ? record.publicKey.trim() : "";
  // One `<type> <base64> [comment]` line: never a second line in github.conf's files.
  const publicKey = /^[a-z0-9@.-]+ [A-Za-z0-9+/=]+( [^\r\n]*)?$/.test(key) && key.length <= 16_384 ? key : null;
  const name = typeof identity?.name === "string" ? identity.name : "";
  const email = typeof identity?.email === "string" ? identity.email : "";
  const control = /[\u0000-\u001f\u007f]/;
  return {
    publicKey,
    hasToken: record.hasToken === true,
    identity: (name || email) && !control.test(name) && !control.test(email) ? { name, email } : null,
  };
}

export const gitDigest = (setup: GitSetup) => createHash("sha256").update(JSON.stringify(setup)).digest("hex");

/**
 * Each bot's setup, asked of the server at most once a minute per bot, failures included (like
 * credentials, it is kept in memory only). The server answers without the key for a bot the
 * user keeps it from. A failed request keeps the last answer, so a server restart never strips
 * a bot's key; with no answer yet it is undefined and nothing is written.
 */
export class HostGitSource {
  readonly #fetch: (botId: string) => Promise<GitSetup>;
  readonly #ttlMs: number;
  readonly #bots = new Map<string, { value: GitSetup | undefined; at: number; pending?: Promise<GitSetup | undefined> }>();

  constructor(fetch: (botId: string) => Promise<GitSetup>, ttlMs = 60_000) {
    this.#fetch = fetch;
    this.#ttlMs = ttlMs;
  }

  current(botId: string): Promise<GitSetup | undefined> {
    let entry = this.#bots.get(botId);
    if (!entry) this.#bots.set(botId, (entry = { value: undefined, at: 0 }));
    const bot = entry;
    if (bot.at && Date.now() - bot.at < this.#ttlMs) return Promise.resolve(bot.value);
    bot.pending ??= this.#fetch(botId)
      .then((value) => {
        bot.value = value;
        bot.at = Date.now();
        return value;
      })
      .catch(() => {
        bot.at = Date.now();
        return bot.value;
      })
      .finally(() => {
        bot.pending = undefined;
      });
    return bot.pending;
  }
}
