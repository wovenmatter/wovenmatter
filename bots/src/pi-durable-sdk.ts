// Bots run on this machine's Pi Durable SDK copy, never on one of their own: the copy Pi
// Durable's SDK update made current (`<directory>/sdk/current`, see default-agent/src/sdk.mjs),
// or else the one bundled with Woven Matter. Every SDK package resolves from that copy. One SDK
// update covers both; the server restarts bots after it.
import { realpathSync } from "node:fs";
import { registerHooks } from "node:module";
import { basename, dirname, isAbsolute, join, sep } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import type { RuntimeConfig } from "./config.ts";

/** The packages Pi Durable's SDK update installs; bots load each from Pi Durable's copy. */
export const PI_DURABLE_SDK_PACKAGES = [
  "@earendil-works/pi-durable",
  "@earendil-works/pi-ai",
  "@earendil-works/pi-coding-agent",
  "@earendil-works/chord",
  "@anthropic-ai/claude-agent-sdk",
] as const;

export interface PiDurableLocation {
  /** Pi Durable as Woven Matter bundles it (`<Resources>/default-agent`, `<release>/default-agent`). */
  readonly bundle: string;
  /** Pi Durable's data folder on this machine, which holds `sdk/current`. */
  readonly directory: string;
}

export interface PiDurableSDK {
  /** The copy: a directory whose `node_modules` holds every SDK package. */
  readonly root: string;
  /** An update's folder name, or `bundled`. */
  readonly generation: string;
}

export class PiDurableSDKError extends Error {}

/** The SDK package a bare specifier names, if it names one. */
export function sdkPackage(specifier: string): string | undefined {
  return PI_DURABLE_SDK_PACKAGES.find((name) => specifier === name || specifier.startsWith(name + "/"));
}

/** The copy Pi Durable runs on this machine: its current SDK update, or the bundled one. */
export async function resolvePiDurableSDK(location: PiDurableLocation): Promise<PiDurableSDK> {
  if (!isAbsolute(location.bundle) || !isAbsolute(location.directory)) {
    throw new PiDurableSDKError("The Pi Durable location must be absolute.");
  }
  // Use the same graph selection as Pi, including after an app update.
  const selector = pathToFileURL(join(location.bundle, "src", "sdk.mjs")).href;
  const { sdkRoot } = await import(selector);
  const root: string = sdkRoot(location.directory, location.bundle);
  const updated = root !== location.bundle;
  try {
    const sdk = piDurableSDKAt(root);
    return { ...sdk, generation: updated ? basename(sdk.root) : "bundled" };
  } catch (error) {
    throw new PiDurableSDKError(`Pi Durable's SDK could not be found in ${root}: ${(error as Error).message}`);
  }
}

/** The SDK copy at `root`, if bots can run on it: every SDK package. */
export function piDurableSDKAt(root: string): { root: string } {
  const real = realpathSync(root);
  // Every package must be in this copy, or bots would not run what Pi Durable runs.
  for (const name of PI_DURABLE_SDK_PACKAGES) present(real, name);
  return { root: real };
}

let installed: string | undefined;

export async function sdkChanged(location: PiDurableLocation): Promise<boolean> {
  return installed !== undefined && (await resolvePiDurableSDK(location)).root !== installed;
}

/** The `node_modules/` (with its slash) of the SDK copy this process loads, once it does. */
export function sdkNodeModules(): string | undefined {
  return installed === undefined ? undefined : join(installed, "node_modules") + sep;
}

/**
 * From now on, every import of an SDK package in this process (bots' own code and their other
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

function present(root: string, name: string): string {
  return dirname(inside(root, join(root, "node_modules", name, "package.json"), name));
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
 * this machine's Pi Durable SDK copy. Without it (tests, a checkout), bots keep their own
 * development dependencies. Claude subscriptions run the installed Claude Code either way.
 */
export async function usePiDurableSDK(
  config: RuntimeConfig,
  log: (line: string) => void = (line) => console.error(line),
): Promise<RuntimeConfig> {
  if (!config.piDurable) return config;
  const sdk = await resolvePiDurableSDK(config.piDurable);
  loadSDKFrom(sdk.root);
  log(`Pi Durable SDK: ${sdk.generation} (${sdk.root})`);
  return config;
}
