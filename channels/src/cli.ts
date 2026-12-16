#!/usr/bin/env node
import { parseArgs } from "node:util";
import { ConfigError, loadRuntimeConfig } from "./config.ts";
import { sdkChanged, usePiDurableSDK } from "./pi-durable-sdk.ts";

const USAGE = `Usage: node channels/src/cli.ts serve --config <file>

serve runs the Woven Matter channels runtime: every channel of this machine in one process, a WebSocket
on the configured Unix socket for the server, each channel's tools on this machine in its own folder. The
server writes the JSON config and supervises this process.`;

async function main(argv: string[]): Promise<void> {
  const { positionals, values } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: {
      config: { type: "string", short: "c" },
      help: { type: "boolean", short: "h" },
    },
  });
  const [command] = positionals;
  if (values.help || !command) return void console.log(USAGE);
  if (command !== "serve") throw new Error(`unknown command ${command}\n\n${USAGE}`);
  if (!values.config) throw new Error(`${command} needs --config <file>`);
  const config = await usePiDurableSDK(await loadRuntimeConfig(values.config));
  // Imported only now, so every SDK import resolves from Pi Durable's copy.
  const { startRuntime } = await import("./app.ts");
  const runtime = await startRuntime(config);
  let stopping = false;
  const stop = () => {
    if (stopping) return;
    stopping = true;
    void runtime.close().then(
      () => process.exit(0),
      (error: unknown) => {
        console.error(`shutdown: ${String(error)}`);
        process.exit(1);
      },
    );
  };
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);

  // Only a machine with channels runs this process. Inspect the whole
  // graph, including background tasks and subagents, before handing back
  // to the supervisor. Never force an update after a timeout.
  const location = config.piDurable;
  if (location) {
    while (!stopping) {
      await new Promise((resolve) => setTimeout(resolve, 5000));
      try {
        if (await sdkChanged(location) && await runtime.idleForUpdate() && !stopping) {
          runtime.server.broadcast({ type: "runtime.updating" });
          stop();
        }
      } catch (error) {
        console.error("Checking for an SDK update:", error);
      }
    }
  }
}

main(process.argv.slice(2)).catch((error: unknown) => {
  console.error(error instanceof ConfigError || error instanceof Error ? error.message : error);
  process.exit(1);
});
