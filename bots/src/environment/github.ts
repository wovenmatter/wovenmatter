import { createInterface } from "node:readline";

import {
  AGENT_NOT_LISTENING,
  CONTAINER_GIT_DIRECTORY,
  GITHUB_HOST_KEYS,
  type GitSetup,
  gitAgentSocket,
  gitDigest,
  gitFiles,
  WRITE_GIT_FILES,
} from "../host/git.ts";
import type { DockerEngineAPI } from "./engine-api.ts";
import { HELPER_MOUNT } from "./images.ts";
import type { AgentProcess } from "./remote.ts";

export type ContainerGitHubOptions = {
  readonly engine: Pick<DockerEngineAPI, "spawn" | "run">;
  /** The container of a bot. */
  readonly container: (botId: string) => string;
  readonly user: string;
  /** Settings → GitHub for one bot, from the host (undefined: no answer yet). */
  readonly git: (botId: string) => Promise<GitSetup | undefined>;
  /** One SSH agent request from a bot's relay, answered by the machine's signing agent. */
  readonly sshAgent?: (botId: string, message: Buffer) => Promise<Buffer>;
  /** Where in the container the files go (tests use a host path). */
  readonly directory?: string;
  /** How long a relay that failed to start is left alone. */
  readonly retryMs?: number;
  readonly log: (message: string) => void;
};

/**
 * Settings → GitHub inside bots' containers: each bot's SSH agent relay (helper/ssh-agent.mjs)
 * and the files that point ssh, git and gh at it. The files name the relay's socket only after
 * the container itself has connected to it, so ssh never asks a socket nobody listens on.
 */
export class ContainerGitHub {
  readonly #options: ContainerGitHubOptions;
  /** Each bot's relay and whether it is listening. */
  readonly #relays = new Map<string, { readonly process: AgentProcess; readonly ready: Promise<boolean> }>();
  /** When a bot's relay last failed to start: it is not tried again for a while. */
  readonly #relayFailed = new Map<string, number>();
  /** What was last written into each running bot's container. */
  readonly #written = new Map<string, string>();

  constructor(options: ContainerGitHubOptions) {
    this.#options = options;
  }

  get #directory(): string {
    return this.#options.directory ?? CONTAINER_GIT_DIRECTORY;
  }

  /**
   * Writes Settings → GitHub into the bot's container when it changed (the host is asked at most
   * once a minute). `force` after a (re)start: the container's /dev/shm may be new. Never fails a
   * tool call: a bot without the files just uses its own git setup.
   */
  async sync(botId: string, force = false): Promise<void> {
    if (force) this.#written.delete(botId);
    try {
      const setup = await this.#options.git(botId);
      if (!setup) return;
      if (!setup.publicKey && !setup.hasToken) {
        // Access is off: nothing may ask the relay, so it stops.
        this.#stopRelay(botId);
        await this.#write(botId, setup, false);
        return;
      }
      let written = await this.#write(botId, setup, await this.#relay(botId));
      if (written === "not listening") {
        // The relay was taken for listening, but its socket is gone (its container restarted
        // under it): start one in this container.
        this.#stopRelay(botId);
        written = await this.#write(botId, setup, await this.#relay(botId));
        if (written === "not listening") await this.#write(botId, setup, false);
      }
    } catch (error) {
      this.#log(botId, error);
    }
  }

  /** The bot's container stopped or is about to: its relay and files go with it. */
  forget(botId: string): void {
    this.#stopRelay(botId);
    this.#written.delete(botId);
  }

  close(): void {
    for (const relay of this.#relays.values()) relay.process.kill();
    this.#relays.clear();
  }

  async #write(botId: string, setup: GitSetup, agent: boolean): Promise<"written" | "unchanged" | "not listening"> {
    const digest = `${gitDigest(setup)}:${agent}`;
    if (this.#written.get(botId) === digest) return "unchanged";
    const directory = this.#directory;
    const input = JSON.stringify({
      directory,
      files: gitFiles(setup, agent, directory),
      ...(agent ? { socket: gitAgentSocket(directory) } : {}),
    });
    const result = await this.#options.engine.run(this.#options.container(botId), WRITE_GIT_FILES, {
      user: this.#options.user,
      input,
      timeoutMs: 20_000,
    });
    if (agent && result.code === AGENT_NOT_LISTENING) return "not listening";
    if (result.code !== 0) throw new Error(result.stderr.trim() || `exit ${result.code}`);
    this.#written.set(botId, digest);
    return "written";
  }

  #stopRelay(botId: string): void {
    const relay = this.#relays.get(botId);
    this.#relays.delete(botId);
    this.#relayFailed.delete(botId);
    relay?.process.kill();
  }

  /**
   * The bot's relay, started if needed; true once it listens. ssh in the container asks it, it
   * asks here, and the machine's signing agent answers (the key never enters the container).
   */
  #relay(botId: string): Promise<boolean> {
    const answer = this.#options.sshAgent;
    if (!answer) return Promise.resolve(false);
    const current = this.#relays.get(botId);
    if (current) return current.ready;
    if (Date.now() - (this.#relayFailed.get(botId) ?? 0) < (this.#options.retryMs ?? 60_000)) return Promise.resolve(false);
    let relay: AgentProcess;
    try {
      relay = this.#options.engine.spawn(
        this.#options.container(botId),
        ["node", `${HELPER_MOUNT}/ssh-agent.mjs`, gitAgentSocket(this.#directory), ...GITHUB_HOST_KEYS],
        { user: this.#options.user },
      ) as unknown as AgentProcess;
    } catch {
      this.#relayFailed.set(botId, Date.now());
      return Promise.resolve(false);
    }
    let settle: (ready: boolean) => void = () => {};
    const ready = new Promise<boolean>((resolve) => {
      settle = resolve;
    });
    let listening = false;
    const mine = () => this.#relays.get(botId)?.process === relay;
    // Not listening in time: stop it and try again later, rather than keep a relay that may
    // start listening after its answer was already "no".
    const timeout = setTimeout(() => {
      if (listening) return;
      this.#relayFailed.set(botId, Date.now());
      settle(false);
      if (mine()) this.#relays.delete(botId);
      relay.kill();
    }, 20_000);
    timeout.unref?.();
    this.#relays.set(botId, { process: relay, ready });
    const ended = () => {
      clearTimeout(timeout);
      settle(false);
      if (!mine()) return;
      if (!listening) this.#relayFailed.set(botId, Date.now());
      this.#relays.delete(botId);
      // The files name a socket nobody answers now: write them again before the next command.
      this.#written.delete(botId);
    };
    relay.once("exit", ended);
    relay.once("error", ended);
    createInterface({ input: relay.stdout }).on("line", (line) => {
      let request: { id?: unknown; m?: unknown; ready?: unknown };
      try {
        request = JSON.parse(line) as { id?: unknown; m?: unknown; ready?: unknown };
      } catch {
        return;
      }
      if (request.ready === true) {
        listening = true;
        clearTimeout(timeout);
        this.#relayFailed.delete(botId);
        settle(true);
        return;
      }
      if (typeof request.id !== "number" || typeof request.m !== "string") return;
      const id = request.id;
      answer(botId, Buffer.from(request.m, "base64"))
        .catch(() => Buffer.from([5]))
        .then((reply) => relay.stdin.write(`${JSON.stringify({ id, m: reply.toString("base64") })}\n`))
        .catch(() => {});
    });
    return ready;
  }

  #log(botId: string, error: unknown): void {
    this.#options.log(`bot ${botId}: GitHub settings not written: ${error instanceof Error ? error.message : String(error)}`);
  }
}
