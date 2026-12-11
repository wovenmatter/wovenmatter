import type { HostCall } from "./host/channel.ts";

/** Longer than the server allows a title (`Titles.limit`, 90 seconds), so the server gives up first. */
const TITLE_TIMEOUT_MS = 120_000;

/** As much of the first message as the server needs to title it. */
const MAX_TEXT = 4000;

export class TitleError extends Error {
  override name = "TitleError";
}

/**
 * Thread titles, from the server: it titles a bot's thread or a Forum thread as it titles every
 * chat (Settings → General → Conversation titles), with a generated title or else the message's
 * first words. The runtime has no title model of its own.
 */
export class TitleGenerator {
  readonly #call: HostCall;

  constructor(call: HostCall) {
    this.#call = call;
  }

  /** The title of a thread that starts with `firstPrompt`. Fails without the server or a title. */
  async generate(firstPrompt: string, signal?: AbortSignal): Promise<string> {
    const aborted = new TitleError("title request aborted");
    if (signal?.aborted) throw aborted;
    const asked = this.#call("title", { text: firstPrompt.trim().slice(0, MAX_TEXT) }, { timeoutMs: TITLE_TIMEOUT_MS });
    let stop: (() => void) | undefined;
    const stopped = new Promise<never>((_resolve, reject) => {
      stop = () => reject(aborted);
      signal?.addEventListener("abort", stop, { once: true });
    });
    try {
      const { title } = await Promise.race([asked, stopped]);
      if (!title?.trim()) throw new TitleError("the server returned no title");
      return title.trim();
    } finally {
      // An abandoned answer must not surface as an unhandled rejection.
      asked.catch(() => {});
      if (stop) signal?.removeEventListener("abort", stop);
    }
  }
}
