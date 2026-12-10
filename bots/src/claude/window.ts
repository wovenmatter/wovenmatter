import { ANTHROPIC_MODELS } from "@earendil-works/pi-ai/providers/anthropic.models";
import type { Api, Model } from "@earendil-works/pi-ai";

/** The context windows a model with room for both can run with; the first is Claude Code's own choice. */
const CHOICES = [400_000, 1_000_000] as const;

type Listed = Pick<Model<Api>, "contextWindow" | "maxTokens" | "cost">;

/** Opus 4.6 and Sonnet 4.6 have their larger window only as `[1m]`. */
const ASKED_FOR = /^claude-(?:opus|sonnet)-4-6$/;

/** What Claude Code's model list leaves out, from pi-ai's catalog of Claude's models. */
export function claudeFacts(model: { readonly value: string; readonly resolvedModel?: string }): Listed & {
  /** The windows a person may choose between; none when there is only one. */
  readonly contextWindows: readonly number[];
} {
  const id = (model.resolvedModel ?? model.value).replace(/\[1m\]$/, "");
  const catalog = ANTHROPIC_MODELS as unknown as Readonly<Record<string, Listed>>;
  const known = catalog[id] ?? catalog[id.replace(/-\d{8}$/, "")];
  if (!known) {
    return {
      contextWindow: 200_000,
      maxTokens: 32_000,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindows: [],
    };
  }
  const asked = [model.value, model.resolvedModel].some((name) => name?.endsWith("[1m]"));
  const contextWindow = ASKED_FOR.test(id) && !asked ? 200_000 : known.contextWindow;
  return {
    contextWindow: contextWindow >= CHOICES[1] ? CHOICES[0] : contextWindow,
    maxTokens: known.maxTokens,
    cost: known.cost,
    contextWindows: contextWindow >= CHOICES[1] ? CHOICES : [],
  };
}
