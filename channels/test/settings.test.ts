import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { type ChannelsRuntime, startRuntime } from "../src/app.ts";
import type { ProfilesList } from "../src/protocol.ts";
import { parseSettings, SettingsStore } from "../src/settings/store.ts";
import { echoModels, FAUX_MODEL, socketDirectory, tempDir } from "./helpers.ts";
import { testConfig } from "./runtime.ts";
import { FakeServer } from "./ws-client.ts";

const MODEL = `${FAUX_MODEL.provider}/${FAUX_MODEL.modelId}`;

/** The library's `channels.settings`, which another machine's edit can reach at any time. */
class Library {
  value: unknown = null;
  writes = 0;
  write = ({ settings, replacing }: { settings: unknown; replacing?: unknown }) => {
    this.writes++;
    if (replacing === undefined || isDeepStrictEqual(this.value, replacing)) this.value = JSON.parse(JSON.stringify(settings));
    return { settings: this.value };
  };
  /** Another machine's edit, which this runtime has not been told of. */
  edit(change: (value: any) => void): void {
    const next = structuredClone(this.value);
    change(next);
    this.value = next;
  }
}

describe("the settings every machine's channels share", () => {
  let dir: Awaited<ReturnType<typeof tempDir>>;
  let app: ChannelsRuntime;
  let server: FakeServer;
  let library: Library;

  beforeEach(async () => {
    dir = await tempDir();
    library = new Library();
    library.value = JSON.parse(JSON.stringify(parseSettings({
      defaultProfile: "a",
      profiles: { a: { name: "A", main: MODEL }, b: { name: "B", main: MODEL } },
    })));
    const socket = join(socketDirectory(dir.path, "runtime.sock"), "runtime.sock");
    const config = { ...testConfig(join(dir.path, "channels"), socket), settings: library.value };
    app = await startRuntime(config, { models: echoModels().models, env: null, log: () => {} });
    server = await FakeServer.open(socket, {
      "settings.write": library.write,
      credentials: () => ({ credential: null }),
      "mirror.checkpoints": () => ({ channels: {} }),
      "mirror.channel": () => ({}),
    });
  });

  afterEach(async () => {
    await server.close();
    await app.close();
    await dir.cleanup();
  });

  const names = async () =>
    Object.fromEntries((await server.request<ProfilesList>("profiles.list")).profiles.map(({ id, name }) => [id, name]));
  const shared = () => library.value as { userName: string; accountNotes: string; defaultProfile: string; profiles: Record<string, { name: string }> };

  it("keeps another machine's profile edit through every kind of save", async () => {
    library.edit((value) => { value.profiles.b.name = "B there"; });
    await server.request("account.setNotes", { notes: "Two plans" });
    library.edit((value) => { value.profiles.c = { ...value.profiles.b, name: "C there" }; });
    await server.request("user.setName", { name: "Sam" });
    library.edit((value) => { value.accountNotes = "Three plans"; });
    await server.request("profiles.save", { profile: { id: "a", name: "A here", main: MODEL, pool: [] } });
    library.edit((value) => { value.profiles.b.name = "B again"; });
    await server.request("profiles.setDefault", { profileId: "b" });
    library.edit((value) => { value.userName = "Alex"; });
    await server.request("profiles.delete", { profileId: "a" });

    expect(shared()).toMatchObject({ userName: "Alex", accountNotes: "Three plans", defaultProfile: "b" });
    const saved = { b: "B again", c: "C there" };
    expect(Object.fromEntries(Object.entries(shared().profiles).map(([id, { name }]) => [id, name]))).toEqual(saved);
    // What it runs on is what it saved, before the library tells it of anything.
    await expect.poll(names).toEqual(saved);
    expect((await server.request<{ name: string }>("user.get")).name).toBe("Alex");
  });
});

describe("SettingsStore", () => {
  it("writes nothing when nothing changes, and gives up on settings that never stop changing", async () => {
    const library = new Library();
    const store = new SettingsStore(parseSettings({ userName: "Sam" }), async (settings, replacing) =>
      library.write({ settings, replacing }).settings);
    // What an earlier release kept here is saved once, and never over what the library has.
    await store.update((current) => current);
    expect(library.value).toMatchObject({ userName: "Sam" });
    await store.update((current) => current);
    expect(library.writes).toBe(1);

    const busy = new SettingsStore(parseSettings({}), async () => ({ userName: `${Math.random()}` }));
    await expect(busy.update((current) => ({ ...current, accountNotes: "Mine" }))).rejects.toThrow("kept changing");
    expect(busy.current.accountNotes).toBe("");
  });

  it("carries an earlier release's settings over only where the library has none", async () => {
    const library = new Library();
    library.value = JSON.parse(JSON.stringify(parseSettings({ userName: "Alex" })));
    const store = new SettingsStore(parseSettings({ userName: "Sam" }), async (settings, replacing) =>
      library.write({ settings, replacing }).settings);
    await store.update((current) => current);
    expect(library.value).toMatchObject({ userName: "Alex" });
    expect(store.current.userName).toBe("Alex");
  });
});
