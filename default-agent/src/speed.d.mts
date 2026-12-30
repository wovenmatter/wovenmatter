// Types of speed.mjs for the channels runtime (channels/src/speeds.ts), which imports it.
// No package is imported here: each runtime checks it against its own pi-ai.

export type Speed = "standard" | "fast" | "ultrafast";

type RequestOptions = {
  onPayload?: (body: unknown, requested: never) => unknown;
};

export declare const standard: "standard";
/** The only provider whose models have speeds. */
export declare const codexProvider: "openai-codex";
/** Every speed's name, slowest first. */
export declare const speedNames: Readonly<Record<Speed, string>>;

export declare class Speeds {
  constructor(options: {
    dataDirectory: string;
    runtime: { getAuth(provider: string): Promise<{ auth: { apiKey?: string } } | undefined> };
    fetch?: typeof globalThis.fetch;
    codexRelease?: () => Promise<string>;
  });
  get known(): boolean;
  offered(model: { provider: string; id: string } | undefined): Speed[];
  ready(model: { provider: string; id: string } | undefined): Promise<void>;
  refresh(): Promise<boolean>;
  apply<T extends RequestOptions>(model: { provider: string; id: string }, speed: Speed, options: T | undefined): T | undefined;
}
