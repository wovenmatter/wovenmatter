// Types of local-servers.mjs for the channels runtime (channels/src/local-servers.ts), which imports it.
// No package is imported here: each runtime checks it against its own pi-ai.

/** One model's reasoning as its server reported it. */
export type LocalReasoning = {
  efforts: string[];
  defaultEffort?: string;
  defaultEnabled?: boolean;
  mandatory?: boolean;
};

/** One saved server as the server describes it (`Secrets.piLocalServers`), without its key. */
export type LocalServerSettings = {
  id: string;
  url: string;
  models: string[];
  contextWindows?: Record<string, number | null>;
  maxOutputTokens?: Record<string, number | null>;
  names?: Record<string, string>;
  reasoning?: Record<string, LocalReasoning>;
};

export type LocalModel = {
  id: string;
  name: string;
  reasoning: boolean;
  thinkingLevelMap?: Record<string, string | null>;
  defaultThinkingLevel?: string;
  input: ["text"];
  cost: { input: 0; output: 0; cacheRead: 0; cacheWrite: 0 };
  contextWindow: number | undefined;
  maxTokens: number | undefined;
};

export type LocalServer = { id: string; name: string; baseUrl: string; models: LocalModel[] };

/** Stream functions with pi-ai's `ProviderStreams` shape. */
type Streams = {
  streamSimple(model: never, context: never, options?: never): unknown;
  stream(model: never, context: never, options?: never): unknown;
};

export declare function tokenLimit(value: unknown): number | undefined;
export declare function isLocalServer(provider: unknown): boolean;
export declare function localLimitError(model: {
  provider: string;
  name: string;
  contextWindow?: number;
  maxTokens?: number;
}): string | undefined;
export declare function localStreams(api: {
  responses: Streams;
  estimateContextTokens(context: never): { tokens: number };
}): Streams;
export declare function localThinking(
  reported: LocalReasoning | undefined,
): { thinkingLevelMap: Record<string, string | null>; defaultThinkingLevel: string } | undefined;
export declare function localServer(server: unknown): LocalServer | undefined;
