import { randomUUID } from "node:crypto";
import type { HostMethod, HostMethods, HostReply, HostRequest } from "../protocol.ts";

export const HOST_TIMEOUT_MS = 20_000;

export class HostError extends Error {
  override name = "HostError";
}

type Pending = {
  readonly resolve: (data: unknown) => void;
  readonly reject: (error: Error) => void;
  readonly timer: NodeJS.Timeout;
};

/** The host side of a calling module: one method of the server's host interface. */
export type HostCall = <M extends HostMethod>(
  method: M,
  params: HostMethods[M]["params"],
  options?: { readonly timeoutMs?: number },
) => Promise<HostMethods[M]["data"]>;

/**
 * The server's host interface, carried on the server's own connection to the runtime: a request
 * goes out as `{type: "host", id, method, params}` and its `host.result` or `host.error` comes back
 * on the same connection. With no server connected a call fails at once; a reply that does not
 * arrive in time fails the call, and a lost connection fails every call still waiting.
 */
export class HostLink {
  readonly #timeoutMs: number;
  readonly #pending = new Map<string, Pending>();
  readonly #connected = new Set<() => void>();
  readonly #loading = new Set<unknown>();
  readonly #waiting = new Set<() => void>();
  readonly #toolsChanged = new Set<() => void>();
  readonly #localServersChanged = new Set<() => void>();
  #send: ((request: HostRequest) => void) | undefined;

  constructor(options: { readonly timeoutMs?: number } = {}) {
    this.#timeoutMs = options.timeoutMs ?? HOST_TIMEOUT_MS;
  }

  get pending(): boolean {
    return this.#pending.size > 0;
  }

  get connected(): boolean {
    return this.#send !== undefined;
  }

  /**
   * The server connected: calls go out through `send` until the returned function says the
   * connection ended. A later connection replaces an earlier one.
   */
  attach(send: (request: HostRequest) => void): () => void {
    this.#send = send;
    for (const listener of this.#connected) listener();
    this.#checkReady();
    return () => {
      if (this.#send !== send) return;
      this.#send = undefined;
      for (const [id, pending] of this.#pending) {
        this.#pending.delete(id);
        clearTimeout(pending.timer);
        pending.reject(new HostError("The Woven server disconnected."));
      }
    };
  }

  /** `what` (tools, local models) is being asked for, until `loaded`: it is here, or given up on. */
  loading(what: unknown): void {
    this.#loading.add(what);
  }

  loaded(what: unknown): void {
    this.#loading.delete(what);
    this.#checkReady();
  }

  get #isReady(): boolean {
    return this.connected && this.#loading.size === 0;
  }

  #checkReady(): void {
    if (this.#isReady) for (const done of [...this.#waiting]) done();
  }

  /**
   * Resolves once the server is connected and nothing is `loading`, or after `limitMs`: a call made
   * before then fails, which must not pass for the server's answer.
   */
  async ready(limitMs = this.#timeoutMs): Promise<void> {
    if (this.#isReady) return;
    await new Promise<void>((resolve) => {
      const done = () => {
        clearTimeout(timer);
        this.#waiting.delete(done);
        resolve();
      };
      const timer = setTimeout(done, limitMs);
      timer.unref?.();
      this.#waiting.add(done);
    });
  }

  /** Called on every server connection (the mirror asks for its checkpoints again). */
  onConnected(listener: () => void): () => void {
    this.#connected.add(listener);
    return () => this.#connected.delete(listener);
  }

  /** Called when the server says which Woven tools channels may use changed (`tools.refresh`). */
  onToolsChanged(listener: () => void): () => void {
    this.#toolsChanged.add(listener);
    return () => this.#toolsChanged.delete(listener);
  }

  toolsChanged(): void {
    for (const listener of this.#toolsChanged) listener();
  }

  /** Called when the server says this machine's local model servers changed (`localServers.changed`). */
  onLocalServersChanged(listener: () => void): () => void {
    this.#localServersChanged.add(listener);
    return () => this.#localServersChanged.delete(listener);
  }

  localServersChanged(): void {
    for (const listener of this.#localServersChanged) listener();
  }

  /** A `host.result` or `host.error` from the server. */
  deliver(reply: HostReply): void {
    const pending = this.#pending.get(reply.id);
    if (!pending) return;
    this.#pending.delete(reply.id);
    clearTimeout(pending.timer);
    if (reply.type === "host.result") pending.resolve(reply.data);
    else pending.reject(new HostError(reply.message || "The Woven server refused the request."));
  }

  /** `timeoutMs` is for a call the server itself gives longer, so it gives up first. */
  readonly call: HostCall = (method, params, options) => {
    const send = this.#send;
    if (!send) return Promise.reject(new HostError("The Woven server is not connected."));
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#pending.delete(id);
        reject(new HostError(`The Woven server did not answer ${method} in time.`));
      }, options?.timeoutMs ?? this.#timeoutMs);
      timer.unref?.();
      this.#pending.set(id, { resolve: resolve as (data: unknown) => void, reject, timer });
      try {
        send({ type: "host", id, method, params } as HostRequest);
      } catch (error) {
        this.#pending.delete(id);
        clearTimeout(timer);
        reject(new HostError(`The Woven server is unreachable: ${(error as Error).message}`));
      }
    });
  };
}
