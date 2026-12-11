import { ANTHROPIC_MODELS } from "@earendil-works/pi-ai/providers/anthropic.models";
import type { Api, Model } from "@earendil-works/pi-ai";

/** The context window Claude Code runs a model with room for a million tokens at. */
const DEFAULT = 400_000;
const MILLION = 1_000_000;
/** The windows such a model can run with. */
const CHOICES = [DEFAULT, MILLION] as const;

type Listed = Pick<Model<Api>, "contextWindow" | "maxTokens" | "cost">;

/** Opus 4.6 and Sonnet 4.6 run at 200,000 unless Claude Code is asked for their million as `[1m]`. */
const ASKED_FOR = /^claude-(?:opus|sonnet)-4-6$/;
const SMALL = 200_000;

const reported = new Map<string, { readonly contextWindow: number; readonly maxTokens: number }>();

/** Keep the window and output limit Claude Code reported running a model with (`ModelUsage`). */
export function noteReportedModel(id: string, usage: { readonly contextWindow?: unknown; readonly maxOutputTokens?: unknown }): void {
  const { contextWindow, maxOutputTokens } = usage;
  if (typeof contextWindow !== "number" || contextWindow <= 0) return;
  reported.set(id.replace(/\[1m\]$/, ""), {
    contextWindow,
    maxTokens: typeof maxOutputTokens === "number" && maxOutputTokens > 0 ? maxOutputTokens : 32_000,
  });
}

/** What Claude Code's model list leaves out, from pi-ai's catalog of Claude's models. */
export function claudeFacts(model: { readonly value: string; readonly resolvedModel?: string }): Listed & {
  /** The windows a person may choose between; none when there is only one. */
  readonly contextWindows: readonly number[];
} {
  const id = (model.resolvedModel ?? model.value).replace(/\[1m\]$/, "");
  const catalog = ANTHROPIC_MODELS as unknown as Readonly<Record<string, Listed>>;
  const known = catalog[id] ?? catalog[id.replace(/-\d{8}$/, "")];
  if (!known) {
    // A model newer than the catalog: what Claude Code reported for it once it ran, until then the
    // smallest window Claude has.
    const seen = reported.get(id);
    const window = seen?.contextWindow ?? SMALL;
    return {
      contextWindow: window >= MILLION ? DEFAULT : window,
      maxTokens: seen?.maxTokens ?? 32_000,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindows: window >= MILLION ? CHOICES : [],
    };
  }
  const asked = [model.value, model.resolvedModel].some((name) => name?.endsWith("[1m]"));
  const choices: readonly number[] = ASKED_FOR.test(id) && !asked ? [SMALL, MILLION] : known.contextWindow >= MILLION ? CHOICES : [];
  return {
    contextWindow: choices[0] ?? known.contextWindow,
    maxTokens: known.maxTokens,
    cost: known.cost,
    contextWindows: choices,
  };
}

/** The model name Claude Code runs a model by at a context window: `[1m]` where the million is asked for. */
export function claudeModelName(model: { readonly id: string; readonly contextWindow: number }): string {
  const id = model.id.replace(/-\d{8}$/, "");
  return ASKED_FOR.test(id) && model.contextWindow >= MILLION ? `${model.id}[1m]` : model.id;
}
