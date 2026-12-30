import type { Credential, Models } from "@earendil-works/pi-ai";
// Shared with Pi Durable, whose chats offer and apply the same speeds. It ships beside the
// runtime (`<Resources>/default-agent`), as it sits beside it here.
import { chatgptAccount, codexProvider, type Speed, Speeds, standard } from "../../default-agent/src/speed.mjs";
import { parseModelRef } from "./config.ts";

/** How often requests may have the account's speeds checked again: the runtime runs for weeks. */
const CHECK_AFTER_MS = 5 * 60_000;

export type ChannelSpeedsOptions = {
  /** Where the account's speeds are kept between starts. */
  readonly directory: string;
  /** The models whose sign-ins say what is offered. */
  readonly models: Models;
  /** The ChatGPT sign-in as the runtime holds it now (`ServerCredentials.held`). */
  readonly signIn: () => Credential | undefined;
  /** Replaced in tests, which reach no provider. */
  readonly fetch?: typeof fetch;
  readonly codexRelease?: () => Promise<string>;
};

/**
 * The speeds this machine's sign-in offers each model, and requests at them. Profiles are every
 * machine's and sign-ins each machine's own, so a profile's speed is a wish: a model that does not
 * offer it here runs at Standard, and the profile keeps it.
 */
export class ChannelSpeeds {
  readonly #speeds: Speeds;
  readonly #signIn: ChannelSpeedsOptions["signIn"];
  #checkedAt = Number.NEGATIVE_INFINITY;

  constructor(options: ChannelSpeedsOptions) {
    this.#signIn = options.signIn;
    this.#speeds = new Speeds({
      dataDirectory: options.directory,
      runtime: { getAuth: (provider) => options.models.getAuth(provider) },
      ...(options.fetch ? { fetch: options.fetch } : {}),
      ...(options.codexRelease ? { codexRelease: options.codexRelease } : {}),
    });
  }

  /** Reads the account's speeds, for whoever opens a model list (never throws). */
  async refresh(): Promise<void> {
    this.#checkedAt = performance.now();
    await this.#speeds.refresh();
  }

  /** The speeds `model` offers as last read, Standard first. */
  offered(model: { readonly provider: string; readonly id: string }): readonly Speed[] {
    return this.#speeds.offered(model);
  }

  /**
   * The speeds `ref` offers, if the list of the account signed in now has been read; undefined: not
   * yet, and it is read in the background.
   */
  known(ref: string): readonly Speed[] | undefined {
    const { provider, modelId } = parseModelRef(ref);
    if (provider !== codexProvider) return [standard];
    const signIn = this.#signIn();
    const account = signIn?.type === "oauth" ? chatgptAccount(signIn.access) : undefined;
    const list = this.#speeds.codex;
    if (account && list?.account === account && !list.unavailable) {
      this.#check();
      return this.#speeds.offered({ provider, id: modelId });
    }
    void this.refresh();
    return undefined;
  }

  /** The speeds `ref` offers, read first when nothing is known yet. */
  async offeredFor(ref: string): Promise<readonly Speed[]> {
    const { provider, modelId } = parseModelRef(ref);
    if (provider !== codexProvider) return [standard];
    await this.#speeds.ready({ provider, id: modelId });
    // A read under way for the account signed in before brings that one's list: read this one's.
    if (!this.known(ref)) await this.refresh();
    return this.known(ref) ?? [standard];
  }

  /**
   * A request's body at `speed`, where its model offers it; undefined: the body stays as it is. What
   * the account offers is read here, just before the request leaves.
   */
  async payload(model: { readonly provider: string; readonly id: string }, speed: Speed, body: unknown): Promise<unknown> {
    // Another provider's request never waits on the ChatGPT sign-in.
    if (speed === standard || model.provider !== codexProvider) return undefined;
    await this.#speeds.ready(model);
    // The list may be another account's still: this request then runs at Standard.
    if (!this.known(`${model.provider}/${model.id}`)) return undefined;
    const none: { onPayload?: (body: unknown, requested: never) => unknown } = {};
    return this.#speeds.apply(model, speed, none)?.onPayload?.(body, model as never);
  }

  /** A changed plan is noticed while the runtime runs, without a request or an edit waiting for it. */
  #check(): void {
    if (performance.now() - this.#checkedAt < CHECK_AFTER_MS) return;
    void this.refresh();
  }
}
