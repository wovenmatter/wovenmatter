import type { Api, Model, Models } from "@earendil-works/pi-ai";
// Shared with Pi Durable, whose chats offer and apply the same speeds. It ships beside the
// runtime (`<Resources>/default-agent`), as it sits beside it here.
import { type Speed, Speeds, standard } from "../../default-agent/src/speed.mjs";
import { parseModelRef } from "./config.ts";

type Payload = { onPayload?: (body: unknown, requested: never) => unknown } | undefined;

/** How often requests may have the account's speeds checked again: the runtime runs for weeks. */
const CHECK_AFTER_MS = 5 * 60_000;

export type ChannelSpeedsOptions = {
  /** Where the account's speeds are kept between starts. */
  readonly directory: string;
  /** The models whose sign-ins say what is offered. */
  readonly models: Models;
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
  #checkedAt = Number.NEGATIVE_INFINITY;

  constructor(options: ChannelSpeedsOptions) {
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

  /** The speeds `ref` offers, read first when nothing is known yet. */
  async offeredFor(ref: string): Promise<readonly Speed[]> {
    const { provider, modelId } = parseModelRef(ref);
    const model = { provider, id: modelId };
    await this.#speeds.ready(model);
    return this.#speeds.offered(model);
  }

  /**
   * `models` with each streamed request at the speed `speed` gives its model, where that model
   * offers it. Compaction summaries are not streamed: they stay at Standard, as in chats.
   */
  at(models: Models, speed: (ref: string) => Speed): Models {
    return new Proxy(models, {
      get: (target, key, receiver) => {
        const value = Reflect.get(target, key, receiver);
        if (key !== "streamSimple") return value;
        return (model: Model<Api>, input: unknown, options?: Record<string, unknown>) => {
          const stream = (given: Record<string, unknown> | undefined) =>
            (value as (...args: unknown[]) => unknown).call(target, model, input, given);
          const wanted = speed(`${model.provider}/${model.id}`);
          if (wanted === standard) return stream(options);
          return stream({
            ...options,
            // What the account offers is read here, just before the request leaves.
            onPayload: async (body: unknown, requested: never) => {
              await this.#speeds.ready(model);
              this.#check();
              return this.#speeds.apply(model, wanted, options as Payload)?.onPayload?.(body, requested);
            },
          });
        };
      },
    });
  }

  /** A changed plan is noticed while the runtime runs, without a request waiting for it. */
  #check(): void {
    if (performance.now() - this.#checkedAt < CHECK_AFTER_MS) return;
    void this.refresh();
  }
}
