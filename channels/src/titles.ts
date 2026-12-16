/**
 * Titles a channel's threads from their first message the way Woven Matter titles every chat:
 * the server makes the title with the title setup in Settings → General (`titles.generate`).
 */
export class TitleGenerator {
  readonly #ask: (text: string) => Promise<string | undefined>;

  constructor(ask: (text: string) => Promise<string | undefined>) {
    this.#ask = ask;
  }

  /** The title for a thread that starts with `firstPrompt`; none when titles are off or failed. */
  async generate(firstPrompt: string, signal?: AbortSignal): Promise<string | undefined> {
    if (signal?.aborted) return undefined;
    const title = (await this.#ask(firstPrompt.trim().slice(0, 4000)))?.trim();
    return signal?.aborted || !title ? undefined : title;
  }
}
