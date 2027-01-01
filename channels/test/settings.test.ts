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
  const settings = (input: unknown) => JSON.parse(JSON.stringify(parseSettings(input))) as Record<string, unknown>;
  const open = (library: Library, start: unknown) =>
    new SettingsStore(parseSettings(start), async (value, replacing) => library.write({ settings: value, replacing }).settings, library.value);

  it("gives up on settings that never stop changing", async () => {
    const busy = new SettingsStore(parseSettings({}), async () => ({ userName: `${Math.random()}` }));
    await expect(busy.update((current) => ({ ...current, accountNotes: "Mine" }))).rejects.toThrow("kept changing");
    expect(busy.current.accountNotes).toBe("");
  });

  it("never saves over another machine's edit after a save that failed on it", async () => {
    for (const failure of ["the change", "the library", "the attempts"]) {
      const library = new Library();
      library.value = settings({ userName: "Sam" });
      let fails = false;
      const store = new SettingsStore(
        parseSettings(library.value),
        async (value, replacing) => {
          if (fails && failure === "the library" && isDeepStrictEqual(replacing, library.value)) throw new Error("away");
          const held = library.write({ settings: value, replacing }).settings;
          if (fails && failure === "the attempts") library.edit((value) => { value.accountNotes = `${library.writes}`; });
          return held;
        },
        library.value,
      );
      const heard: string[] = [];
      store.onReplace((next) => void heard.push(next.userName));
      library.edit((value) => { value.userName = "Alex"; });
      fails = true;
      await expect(
        store.update((current) => {
          if (failure === "the change" && current.userName === "Alex") throw new Error("not on these");
          return { ...current, accountNotes: "One plan" };
        }),
        failure,
      ).rejects.toThrow();
      fails = false;
      // What it found applies here, as if it had been told.
      expect(store.current.userName, failure).toBe("Alex");
      expect(heard[0], failure).toBe("Alex");
      await store.update((current) => ({ ...current, accountNotes: "Two plans" }));
      expect(library.value, failure).toMatchObject({ userName: "Alex", accountNotes: "Two plans" });
    }
  });

  it("saves a choice that is the same here but not in the library", async () => {
    const library = new Library();
    library.value = settings({ userName: "Sam" });
    const store = open(library, library.value);
    library.edit((value) => { value.userName = "Alex"; });
    await store.update((current) => ({ ...current, userName: "Sam" }));
    expect(library.value).toMatchObject({ userName: "Sam" });
    expect(store.current.userName).toBe("Sam");
  });

  it("carries an earlier release's settings over only where the library has none", async () => {
    const library = new Library();
    await open(library, { userName: "Sam" }).update((current) => current);
    expect(library.value).toMatchObject({ userName: "Sam" });

    library.value = settings({ userName: "Alex" });
    const late = new SettingsStore(parseSettings({ userName: "Sam" }), async (value, replacing) =>
      library.write({ settings: value, replacing }).settings);
    await late.update((current) => current);
    expect(library.value).toMatchObject({ userName: "Alex" });
    expect(late.current.userName).toBe("Alex");
  });
});
