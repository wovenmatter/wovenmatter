import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";
import { PI_DURABLE_SDK_PACKAGES } from "../src/pi-durable-sdk.ts";

// Packaged channels carry no SDK of their own: the CLI switches to Pi Durable's copy after reading its
// config, so config.ts and what it imports stay SDK-free (types only).
it("starts the CLI without importing the SDK before it switches to Pi Durable's copy", () => {
  const refuseSDK = `import { registerHooks } from "node:module";
registerHooks({ resolve(specifier, context, next) {
  if (/^@(earendil-works|anthropic-ai)\\//.test(specifier)) throw new Error("SDK imported early: " + specifier);
  return next(specifier, context);
} });`;
  const cli = fileURLToPath(new URL("../src/cli.ts", import.meta.url));
  const output = execFileSync(
    process.execPath,
    ["--import", `data:text/javascript,${encodeURIComponent(refuseSDK)}`, cli, "--help"],
    { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
  );
  expect(output).toMatch(/^Usage: /);
});

// As packaged: channels beside Pi Durable, without the SDK. An update that an earlier release
// downloaded is still in the data folder.
it("loads every SDK package from Pi Durable's bundle and none from an earlier update", () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "channels-sdk-")));
  try {
    const bundle = join(root, "default-agent");
    const write = (folder: string, name: string, from: string) => {
      mkdirSync(join(folder, "node_modules", name), { recursive: true });
      writeFileSync(join(folder, "node_modules", name, "package.json"), JSON.stringify({ name, version: "1.0.0", type: "module", exports: { ".": "./index.js", "./lazy": "./index.js", "./package.json": "./package.json" } }));
      writeFileSync(join(folder, "node_modules", name, "index.js"), `export default ${JSON.stringify(from)};`);
    };
    for (const name of PI_DURABLE_SDK_PACKAGES) {
      write(bundle, name, "bundle");
      write(join(root, "data/pi-durable/sdk/update"), name, "update");
    }
    symlinkSync("update", join(root, "data/pi-durable/sdk/current"));
    cpSync(fileURLToPath(new URL("../src/pi-durable-sdk.ts", import.meta.url)), join(root, "channels/src/pi-durable-sdk.ts"));
    writeFileSync(join(root, "channels/package.json"), JSON.stringify({ type: "module" }));
    writeFileSync(join(root, "channels/src/load.ts"), `import { usePiDurableSDK, PI_DURABLE_SDK_PACKAGES } from "./pi-durable-sdk.ts";
usePiDurableSDK({ piDurable: { bundle: ${JSON.stringify(bundle)} } } as never, () => {});
const from = [];
for (const name of PI_DURABLE_SDK_PACKAGES) for (const path of [name, name + "/lazy"]) from.push((await import(path)).default);
console.log(JSON.stringify(from));`);
    const load = () => execFileSync(process.execPath, [join(root, "channels/src/load.ts")], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    expect(JSON.parse(load())).toEqual(PI_DURABLE_SDK_PACKAGES.flatMap(() => ["bundle", "bundle"]));
    // A bundle short of one package is refused, rather than run with a mix.
    rmSync(join(bundle, "node_modules", PI_DURABLE_SDK_PACKAGES[3]), { recursive: true });
    expect(load).toThrow(/Pi Durable's SDK could not be found/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
