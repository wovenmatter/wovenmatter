// Channels run on the SDK Pi Durable bundles, never on a copy of their own: every SDK package
// resolves from there, so chats and channels always run the same release.
import { realpathSync } from "node:fs";
import { registerHooks } from "node:module";
import { isAbsolute, join, sep } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import type { RuntimeConfig } from "./config.ts";

/** The SDK's packages; the channels runtime loads each from Pi Durable's copy. */
export const PI_DURABLE_SDK_PACKAGES = [
  "@earendil-works/pi-durable",
  "@earendil-works/pi-ai",
  "@earendil-works/pi-coding-agent",
  "@earendil-works/chord",
  "@anthropic-ai/claude-agent-sdk",
] as const;

export class PiDurableSDKError extends Error {}

/** The SDK package a bare specifier names, if it names one. */
export function sdkPackage(specifier: string): string | undefined {
  return PI_DURABLE_SDK_PACKAGES.find((name) => specifier === name || specifier.startsWith(name + "/"));
}

/** The SDK in `bundle`, Pi Durable as Woven Matter ships it, if channels can run on it: every SDK package. */
export function piDurableSDKAt(bundle: string): string {
  if (!isAbsolute(bundle)) throw new PiDurableSDKError("The Pi Durable location must be absolute.");
  try {
    const root = realpathSync(bundle);
    // Every package must be in this copy, or channels would not run what Pi Durable runs.
    for (const name of PI_DURABLE_SDK_PACKAGES) inside(root, join(root, "node_modules", name, "package.json"), name);
    return root;
  } catch (error) {
    throw new PiDurableSDKError(`Pi Durable's SDK could not be found in ${bundle}: ${(error as Error).message}`);
  }
}

let installed: string | undefined;

/**
 * From now on, every import of an SDK package in this process (the runtime's own code and its other
 * dependencies alike) resolves from `root`, as if Pi Durable had imported it. A resolution that
 * lands outside `root` fails rather than loading another copy.
 */
export function loadSDKFrom(root: string): void {
  if (installed !== undefined) {
    if (installed === root) return;
    throw new PiDurableSDKError("This process already loads another Pi Durable SDK copy.");
  }
  installed = root;
  const parentURL = pathToFileURL(join(root, "package.json")).href;
  registerHooks({
    resolve(specifier, context, nextResolve) {
      const name = sdkPackage(specifier);
      if (!name) return nextResolve(specifier, context);
      const resolved = nextResolve(specifier, { ...context, parentURL });
      if (resolved.url.startsWith("file:")) inside(root, fileURLToPath(resolved.url), name);
      return resolved;
    },
  });
}

function inside(root: string, path: string, name: string): string {
  const real = realpathSync(path);
  if (!real.startsWith(join(root, "node_modules") + sep)) {
    throw new PiDurableSDKError(`${name} resolved outside Pi Durable's SDK (${real}).`);
  }
  return real;
}

/**
 * Before the runtime is imported: with `piDurable` (always, from the server), this process loads
 * the SDK Pi Durable bundles. Without it (tests, a checkout), channels keep their own
 * development dependencies. Claude subscriptions run the installed Claude Code either way.
 */
export function usePiDurableSDK(
  config: RuntimeConfig,
  log: (line: string) => void = (line) => console.error(line),
): RuntimeConfig {
  if (!config.piDurable) return config;
  const root = piDurableSDKAt(config.piDurable.bundle);
  loadSDKFrom(root);
  log(`Pi Durable SDK: ${root}`);
  return config;
}
