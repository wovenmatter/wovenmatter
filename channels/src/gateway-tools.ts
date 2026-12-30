import { defineExtension, defineTool, type Extension } from "@earendil-works/pi-durable";
import { Type } from "typebox";
import type { HostLink } from "./host/link.ts";
import type { GatewayTool, HostMethods } from "./protocol.ts";

const GATEWAY = "gateway";

/**
 * Where the MCP gateway's tools go in a channel's extensions until the server lists them, as with
 * the Woven tools: what is installed later under this name replaces it in place.
 */
export const gatewayToolsSlot: Extension = defineExtension({ name: GATEWAY });

/** How long a failed ask waits before it is tried again, while the server stays connected. */
const RETRY_MS = [1_000, 5_000, 15_000];

/**
 * Longer than the server gives each server's handshake and answer (60 seconds, then 30 to list
 * or an hour to call), so the server answers first and a call never runs on after the channel was
 * told it failed.
 */
const LIST_TIMEOUT_MS = 100_000;
const CALL_TIMEOUT_MS = 3_700_000;

/**
 * The tools of the MCP gateway's servers, which every channel gets: set up once in Woven Matter and
 * reached through the server, which holds their keys and sign-ins. Asked every time the server
 * connects and on `tools.refresh` (the gateway or a server's tools changed); what it lists replaces
 * what the channel was offered. Returns what stops it, for when the channel's harness closes.
 */
export function gatewayTools(channelId: string, host: HostLink, install: (extension: Extension) => void): () => void {
  let offered = "";
  let asks = 0;
  let closed = false;
  let retry: NodeJS.Timeout | undefined;
  const ask = async (attempt = 0): Promise<void> => {
    clearTimeout(retry);
    retry = undefined;
    if (closed || !host.connected) return;
    const asked = ++asks;
    host.loading(ask, channelId);
    const again = () => {
      const delay = RETRY_MS[attempt];
      if (delay === undefined) return;
      retry = setTimeout(() => void ask(attempt + 1), delay);
      retry.unref?.();
    };
    try {
      const { servers, incomplete } = await host.call("gateway.list", {}, { timeoutMs: LIST_TIMEOUT_MS });
      if (closed || asked !== asks) return;
      // A server left out because it didn't answer yet is asked for again.
      if (incomplete) again();
      const listing = servers.length ? JSON.stringify(servers) : "";
      if (listing === offered) return;
      install(servers.length ? extension(host, servers) : gatewayToolsSlot);
      offered = listing;
    } catch {
      if (closed || asked !== asks) return;
      again();
    } finally {
      // A later ask or a retry still has the list to come.
      if (asked === asks && !retry) host.loaded(ask);
    }
  };
  const stopConnected = host.onConnected(() => void ask());
  const stopChanged = host.onToolsChanged(() => void ask());
  void ask();
  return () => {
    closed = true;
    clearTimeout(retry);
    host.loaded(ask);
    stopConnected();
    stopChanged();
  };
}

/**
 * A tool's name for the model: `<server>__<tool>`, in the letters model APIs take and at most 64
 * characters, made unique.
 */
export function gatewayToolName(server: string, tool: string, taken: Set<string>): string {
  const base = `${server}__${tool}`.replace(/[^A-Za-z0-9_-]/g, "_").slice(0, 64);
  let name = base;
  for (let n = 2; taken.has(name); n++) name = `${base.slice(0, 64 - String(n).length - 1)}_${n}`;
  taken.add(name);
  return name;
}

function extension(host: HostLink, servers: { server: string; tools: GatewayTool[] }[]): Extension {
  const taken = new Set<string>();
  return defineExtension({
    name: GATEWAY,
    tools: servers.flatMap(({ server, tools }) =>
      tools.map((tool) =>
        defineTool({
          name: gatewayToolName(server, tool.name, taken),
          description: `${tool.description ?? tool.name} (MCP server ${server})`,
          parameters: Type.Unsafe<Record<string, unknown>>(tool.inputSchema ?? { type: "object", properties: {} }),
          ...(tool.annotations?.readOnlyHint ? { replay: "safe" as const } : {}),
          execute: async (args) => {
            try {
              const result = await host.call("gateway.call", {
                server,
                name: tool.name,
                arguments: (args ?? {}) as Record<string, unknown>,
              }, { timeoutMs: CALL_TIMEOUT_MS });
              return { output: output(result), isError: result.isError === true };
            } catch (error) {
              return {
                output: [{ type: "text" as const, text: error instanceof Error ? error.message : String(error) }],
                isError: true,
              };
            }
          },
        }),
      ),
    ),
  });
}

type Output = { type: "text"; text: string } | { type: "image"; data: string; mimeType: string };

/** MCP content as a channel's tool output: text and images as they are, anything else as its JSON. */
function output(result: HostMethods["gateway.call"]["data"]): Output[] {
  const blocks: Output[] = (result.content ?? []).map((block) => {
    if (block.type === "image" && typeof block.data === "string" && typeof block.mimeType === "string") {
      return { type: "image", data: block.data, mimeType: block.mimeType };
    }
    if (block.type === "text" && typeof block.text === "string") return { type: "text", text: block.text };
    return { type: "text", text: JSON.stringify(block) };
  });
  if (!blocks.length && result.structuredContent) {
    blocks.push({ type: "text", text: JSON.stringify(result.structuredContent) });
  }
  return blocks;
}
