import { describe, expect, it } from "vitest";
import { EXPIRY_MARGIN_MS, ServerCredentials } from "../src/host/credentials.ts";
import type { HostCredential } from "../src/protocol.ts";

// The server hands out the access token Codex or Grok Build holds now. Channels never renew
// one: pi-ai's renewal path asks the server again instead.

const minutes = (n: number) => n * 60_000;
const borrowed = (access: string, expires: number): HostCredential => ({ type: "oauth", access, expires });

function server(answers: (HostCredential | null)[]) {
  let asked = 0;
  const credentials = new ServerCredentials((async () => ({
    credential: answers[Math.min(asked++, answers.length - 1)] ?? null,
  })) as never);
  return { credentials, asked: () => asked };
}

describe("a borrowed subscription token", () => {
  it("is never renewed here: pi-ai's renewal asks the server for its current token", async () => {
    const fresh = borrowed("fresh", Date.now() + minutes(600));
    const stand = server([borrowed("old", Date.now() + minutes(2)), fresh]);
    expect(await stand.credentials.read("openai-codex")).toMatchObject({ access: "old" });
    const renewed = await stand.credentials.modify("openai-codex", async () => {
      throw new Error("pi-ai's renewal ran.");
    });
    expect(renewed).toMatchObject({ type: "oauth", access: "fresh" });
    expect(stand.asked()).toBe(2);
  });

  it("asks for a new sign-in when the server's token has ended too", async () => {
    const stand = server([borrowed("ended", Date.now() - 1000)]);
    await expect(
      stand.credentials.modify("xai", async () => {
        throw new Error("pi-ai's renewal ran.");
      }),
    ).rejects.toThrow(/Grok sign-in has ended\. Sign in again/);
  });

  it("is asked for again within ten minutes of its end, before pi-ai would renew it", async () => {
    expect(EXPIRY_MARGIN_MS).toBeGreaterThan(minutes(5));
    const stand = server([borrowed("ending", Date.now() + minutes(8)), borrowed("fresh", Date.now() + minutes(600))]);
    expect(await stand.credentials.read("openai-codex")).toMatchObject({ access: "ending" });
    await new Promise((resolve) => setTimeout(resolve, 2_100));
    expect(await stand.credentials.read("openai-codex")).toMatchObject({ access: "fresh" });
    // A token with longer left is kept for a minute.
    expect(await stand.credentials.read("openai-codex")).toMatchObject({ access: "fresh" });
    expect(stand.asked()).toBe(2);
  });
});
