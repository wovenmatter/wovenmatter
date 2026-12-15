import type { Context } from "@earendil-works/chord/context";
import { defineExtension, defineTool, section, type Extension } from "@earendil-works/pi-durable";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import { Type } from "typebox";
import { type FileAttachment, MAX_FILE_BYTES } from "./attachments.ts";
import type { HostChannel } from "./host/channel.ts";
import type { BotConversation, VisualReply } from "./protocol.ts";

/** One Woven tool as the server's catalog describes it (MCP's `tools/list` shape). */
type CatalogTool = {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
  /** The JSON Schema of each success's value (`structuredContent`). */
  outputSchema?: Record<string, unknown>;
  annotations?: { readOnlyHint?: boolean };
  _meta?: { wovenImages?: boolean };
};

const WOVEN = "woven";
/** Longer than the server lets a tool run (`UITools.answerLimit`), so the server gives up first. */
const CALL_TIMEOUT_MS = 100_000;

/**
 * Where the Woven tools go in a bot's extensions until the server lists them: conversations select
 * extensions by name from the harness's list, so the tools installed later under this name replace
 * it in place and are offered.
 */
export const wovenToolsSlot: Extension = defineExtension({ name: WOVEN });

/** The bot's Forum seats, as its Woven tools need them. */
export type WovenForumSeats = {
  /** Whether a conversation of the bot is one of its Forum seats. */
  seated(conversationId: number): Promise<boolean>;
  /** The originating chat of a call outside the Forum. */
  chat(conversationId: number): Promise<BotConversation | undefined>;
  /** The machine whose app the person sent the message the conversation's turn answers from. */
  sendingMachine(conversationId: number, forum: boolean): Promise<string | undefined>;
  /** Throws why a visual reply cannot be posted from this seat now (paused, not in the Forum). */
  check(conversationId: number): Promise<void>;
  /** A visual reply published from a seat becomes a post in that seat's room. */
  publish(conversationId: number, visualReply: VisualReply): Promise<void>;
  /** A file handed back from a seat (`send_file`) becomes a post in that seat's room. */
  publishFile(conversationId: number, attachment: FileAttachment, caption: string): Promise<void>;
};

/**
 * The file a bot's `send_file` names, read from the bot's files through its environment, as its own
 * read tool reads them: only a regular file the bot can read, of at most the server's limit. The
 * server makes the attachment from these bytes and checks them again.
 */
export async function botFile(
  env: ExecutionEnv | undefined,
  path: unknown,
  context: Context,
): Promise<{ path: string; data: string }> {
  if (typeof path !== "string" || !path.trim()) throw new Error("Give `path`.");
  if (!env) throw new Error("You have no files to send from here.");
  const info = await env.fileInfo(path, context);
  if (!info.ok) throw new Error(`There is no file at ${path} you can read.`);
  if (info.value.kind === "directory") {
    throw new Error(`${path} is a folder. Send one file at a time; put a folder in a zip archive first.`);
  }
  if (info.value.size > MAX_FILE_BYTES) {
    throw new Error(
      `${path} is ${(info.value.size / 2 ** 20).toFixed(1)} MB; a file you send can be at most 25 MB. Make it smaller (compress it, or split it), or tell the person where it is.`,
    );
  }
  const bytes = await env.readBinaryFile(path, context);
  if (!bytes.ok) throw new Error(`${path} could not be read: ${bytes.error.message}`);
  if (bytes.value.length > MAX_FILE_BYTES) throw new Error(`${path} is larger than 25 MB.`);
  return { path, data: Buffer.from(bytes.value).toString("base64") };
}

/** How long a failed ask waits before it is tried again, while the server stays connected. */
const RETRY_MS = [1_000, 5_000, 15_000];

/**
 * A bot's Woven tools: the server's one catalog, carried out by the server. The server says
 * whether the bot may use them (`bots.wovenTools`: paused for all, or this bot switched off) and
 * which of them (the groups the bot may use), and it is asked again every time the server
 * connects and whenever that setting changes (`tools.refresh`): what it lists then replaces what
 * the bot was offered, and none at all leaves the empty slot. A failed ask (the server could not
 * read the setting) empties the slot and is tried again a few times. The server checks the same setting on every call, so a call a bot may no longer make is
 * refused even before its list changes. Returns what stops it, for when the bot's harness closes:
 * no ask is made after that, and a reply that arrives late is dropped.
 */
export function wovenTools(
  botId: string,
  host: HostChannel,
  install: (extension: Extension) => void,
  seats: WovenForumSeats,
): () => void {
  // What is installed, as the server listed it ("" for nothing); the latest ask wins.
  let offered = "";
  let asks = 0;
  let closed = false;
  let retry: NodeJS.Timeout | undefined;
  const ask = async (attempt = 0): Promise<void> => {
    clearTimeout(retry);
    if (closed || !host.connected) return;
    const asked = ++asks;
    try {
      const reply = await host.call("tools.list", { botId });
      if (closed || asked !== asks) return;
      const listing = reply.allowed ? JSON.stringify([reply.tools, reply.instructions]) : "";
      if (listing === offered) return;
      install(reply.allowed ? extension(botId, host, reply.tools, reply.instructions, seats) : wovenToolsSlot);
      offered = listing;
    } catch {
      if (closed || asked !== asks) return;
      // What the server could not confirm is not offered meanwhile; the server refuses its calls too.
      if (offered !== "") {
        install(wovenToolsSlot);
        offered = "";
      }
      const delay = RETRY_MS[attempt];
      if (delay === undefined) return;
      retry = setTimeout(() => void ask(attempt + 1), delay);
      retry.unref?.();
    }
  };
  const stopConnected = host.onConnected(() => void ask());
  const stopChanged = host.onToolsChanged(() => void ask());
  void ask();
  return () => {
    closed = true;
    clearTimeout(retry);
    stopConnected();
    stopChanged();
  };
}

/**
 * A call says when it comes from the bot's Forum seat (`forum`), and its result's `_meta` becomes the
 * result's details: a visual reply `render_html` published (`wovenVisualReply`), which the chat and the
 * library copy show in its place, and a file `send_file` handed back (`wovenAttachment`, with
 * `wovenCaption`), which they show as the bot's message with it. One published from a seat is
 * posted to the seat's room. A success's
 * value (`structuredContent`) comes as its first text block too, which is what the bot reads: bots
 * have no code mode to hand the value to.
 */
function extension(
  botId: string,
  host: HostChannel,
  tools: CatalogTool[],
  instructions: string,
  seats: WovenForumSeats,
): Extension {
  return defineExtension({
    name: WOVEN,
    sections: [section("woven", () => instructions, { tag: false })],
    tools: tools.map((tool) =>
      defineTool({
        name: `woven_${tool.name}`,
        description: tool.description,
        parameters: Type.Unsafe<Record<string, unknown>>(tool.inputSchema),
        ...(tool.annotations?.readOnlyHint ? { replay: "safe" as const } : {}),
        execute: async (args, api, ctx) => {
          try {
            const conversationId = Number(api.conversationId);
            const forum = await seats.seated(conversationId);
            const sends = tool.name === "send_file";
            // Refused before the server stores anything, so no visual reply or file is left unposted.
            if (forum && (tool.name === "render_html" || sends)) await seats.check(conversationId);
            const conversation = forum ? undefined : await seats.chat(conversationId);
            // The file is read from the bot's environment and goes with the call.
            const file = sends ? await botFile(api.env, (args as { path?: unknown } | undefined)?.path, ctx) : undefined;
            const fromMachine = await seats.sendingMachine(conversationId, forum);
            const result = await host.call("tools.call", {
              botId,
              name: tool.name,
              arguments: args ?? {},
              ...(forum ? { forum } : { conversation }),
              ...(file ? { file } : {}),
              ...(fromMachine ? { fromMachine } : {}),
            }, { timeoutMs: CALL_TIMEOUT_MS });
            const visualReply = result.isError ? undefined : result._meta?.wovenVisualReply;
            if (forum && visualReply) await seats.publish(conversationId, visualReply);
            const attachment = result.isError ? undefined : result._meta?.wovenAttachment;
            if (forum && attachment) await seats.publishFile(conversationId, attachment, result._meta?.wovenCaption ?? "");
            return {
              output: result.content.map((block) =>
                block.type === "image"
                  ? { type: "image" as const, data: block.data, mimeType: block.mimeType }
                  : { type: "text" as const, text: block.text },
              ),
              isError: result.isError,
              ...(result._meta ? { details: result._meta } : {}),
            };
          } catch (error) {
            return {
              output: [{ type: "text" as const, text: error instanceof Error ? error.message : String(error) }],
              isError: true,
            };
          }
        },
      }),
    ),
  });
}
