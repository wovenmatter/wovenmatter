import { randomUUID } from "node:crypto";
import { readFile, stat } from "node:fs/promises";
import type { ImageContent, Message, TextContent } from "@earendil-works/pi-ai";
import { z } from "zod";
import type { HostCall } from "./host/link.ts";

/** Files on one message or post, as in the app (`AgentMessageAttachmentLimits`). */
export const MAX_ATTACHMENTS = 8;
/**
 * The most an attached image may hold. The app makes every image it attaches one every model takes
 * (`app/App/Client/Types/MessageImage.swift`, the same 3 MiB), so a larger one was not sent from it.
 */
export const MAX_IMAGE_BYTES = 3 * 1024 * 1024;
/** The most a file the person attached, or one a channel hands back with `send_file`, may hold: the server's limit. */
export const MAX_FILE_BYTES = 25 * 1024 * 1024;
/** The most one message's files may hold together, as in the app. */
export const MAX_MESSAGE_BYTES = 50 * 1024 * 1024;
/** A text file smaller than this reaches the model as its text, as in every other chat (`ACP.swift`). */
const MAX_INLINE_TEXT_BYTES = 1024 * 1024;

/**
 * A file on a message or post: one the person attached, or one a channel handed back with
 * `send_file`. Its bytes are in its machine's server's content store under `digest`; the runtime
 * keeps this reference.
 */
export const fileAttachment = z.strictObject({
  name: z.string().trim().min(1).max(255),
  mimeType: z.string().min(1).max(255),
  digest: z.string().regex(/^[0-9a-f]{64}$/),
  size: z.number().int().min(0).max(MAX_FILE_BYTES),
});
export type FileAttachment = z.infer<typeof fileAttachment>;

const IMAGES: ReadonlySet<string> = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);
/** An image the model is shown; any other file reaches it as text or by its path. */
const isImage = (file: FileAttachment) => IMAGES.has(file.mimeType);

/** The files the person attached to one message. */
export const messageAttachments = z
  .array(fileAttachment)
  .max(MAX_ATTACHMENTS)
  .refine((files) => files.every((file) => !isImage(file) || file.size > 0), "an image is empty")
  .refine((files) => files.every((file) => !isImage(file) || file.size <= MAX_IMAGE_BYTES), "an image is too large")
  .refine((files) => files.reduce((size, file) => size + file.size, 0) <= MAX_MESSAGE_BYTES, "the files are too large together");

/** The files stored with an input, a post or a tool result; anything malformed is left out. */
export function filesOf(value: unknown): FileAttachment[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const parsed = fileAttachment.safeParse(item);
    return parsed.success ? [parsed.data] : [];
  });
}

/** Which files a block of a message gives the model, for `localText` to write it again. */
export type FileSource = {
  readonly files: readonly { readonly name: string; readonly digest: string }[];
  /** The block holds the one file's text, not a list of paths. */
  readonly inline?: true;
};

/**
 * A block the runtime wrote to give the model files. `source` marks it: a person's own words are never
 * one, whatever they say. It is saved with the message, and taken off before a request.
 */
export type FileBlock = TextContent & { readonly source: FileSource };

export function isFileBlock(block: { readonly type: string }): block is FileBlock {
  return block.type === "text" && typeof (block as Partial<FileBlock>).source === "object";
}

/** A message's files: the references its entry keeps, and what the model gets after the person's words. */
export type MessageFiles = {
  readonly attachments: readonly FileAttachment[];
  readonly images: readonly ImageContent[];
  /** Text files whole, then the paths of the others. The chat shows the attachments instead. */
  readonly blocks: readonly FileBlock[];
};

const oneLine = (name: string) => name.replace(/[\r\n"]+/g, " ");

/** What the model reads for `source`, with each file's path on this machine; one without a path is not here yet. */
function fileText(source: FileSource, paths: readonly (string | undefined)[], text = ""): string {
  if (source.inline) {
    const path = paths[0] ? ` path="${paths[0]}"` : "";
    return `<file name="${oneLine(source.files[0]?.name ?? "")}"${path}>\n${text}\n</file>`;
  }
  const lines = source.files.map(({ name }, index) => `- ${oneLine(name)}: ${paths[index] ?? "not available on this machine yet"}`);
  return `Attached files:\n${lines.join("\n")}`;
}

function textOf(bytes: Buffer): string | undefined {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return undefined;
  }
}

/**
 * Reads what the model gets for the files on a message, as Pi Durable chats give it (`ACP.swift`): an
 * image as an image, a text file as its text, any other file by its path in this machine's content store,
 * where the channel's tools read it. Every file must be the size the message says, which is what
 * `messageAttachments` held to the limits.
 */
export async function messageFiles(call: HostCall, attachments: readonly FileAttachment[]): Promise<MessageFiles> {
  const images: ImageContent[] = [];
  const blocks: FileBlock[] = [];
  const listed: { name: string; digest: string; path: string }[] = [];
  for (const file of attachments) {
    const { name, digest } = file;
    const { path } = await call("content.file", { digest });
    if ((await stat(path)).size !== file.size) throw new Error(`${name} is not the file that was attached`);
    if (isImage(file)) {
      images.push({ type: "image", data: (await readFile(path)).toString("base64"), mimeType: file.mimeType });
      continue;
    }
    const inline = file.mimeType.startsWith("text/") && file.size < MAX_INLINE_TEXT_BYTES;
    const text = inline ? textOf(await readFile(path)) : undefined;
    if (text === undefined) {
      listed.push({ name, digest, path });
      continue;
    }
    const source: FileSource = { files: [{ name, digest }], inline: true };
    blocks.push({ type: "text", text: fileText(source, [path], text), source });
  }
  if (listed.length) {
    const source: FileSource = { files: listed.map(({ name, digest }) => ({ name, digest })) };
    blocks.push({ type: "text", text: fileText(source, listed.map(({ path }) => path)), source });
  }
  return { attachments, images, blocks };
}

/** Where a digest's file is on this machine, or undefined while it is not here. */
export type FileLocator = (digest: string) => Promise<string | undefined>;

/** Asks the server for each file until it has it. One not here yet is asked for again by the next request. */
export function fileLocator(call: HostCall): FileLocator {
  const known = new Map<string, string>();
  const asking = new Map<string, Promise<string | undefined>>();
  return async (digest) => {
    const here = known.get(digest);
    if (here) return here;
    let answer = asking.get(digest);
    if (!answer) {
      answer = call("content.file", { digest })
        .then(({ path }) => {
          known.set(digest, path);
          return path;
        })
        .catch(() => undefined)
        .finally(() => asking.delete(digest));
      asking.set(digest, answer);
    }
    return answer;
  };
}

/** A file block's text as it reads on this machine: one that moved here was written where its channel ran before. */
async function localText(source: FileSource, text: string, locate: FileLocator): Promise<string> {
  const paths = await Promise.all(source.files.map(({ digest }) => locate(digest)));
  return fileText(source, paths, source.inline ? text.slice(text.indexOf("\n") + 1, -"\n</file>".length) : "");
}

/** `messages` with each file block as `write` gives it, from the block as it reads on this machine. */
async function withBlocks(
  messages: readonly Message[],
  locate: FileLocator,
  write: (local: FileBlock, saved: FileBlock) => TextContent,
): Promise<readonly Message[]> {
  return Promise.all(
    messages.map(async (message) => {
      if (message.role !== "user" || typeof message.content === "string" || !message.content.some(isFileBlock)) return message;
      const content = await Promise.all(
        message.content.map(async (block) =>
          isFileBlock(block) ? write({ ...block, text: await localText(block.source, block.text, locate) }, block) : block,
        ),
      );
      return { ...message, content };
    }),
  );
}

/**
 * Messages for a request, their file blocks naming each file where it is on this machine. `moved`: one
 * was saved with another path. Undefined when no message has a file block.
 */
export async function withLocalFiles(
  messages: readonly Message[],
  locate: FileLocator,
): Promise<{ readonly messages: readonly Message[]; readonly moved: boolean } | undefined> {
  let found = false;
  let moved = false;
  const local = await withBlocks(messages, locate, ({ text }, saved) => {
    found = true;
    moved ||= text !== saved.text;
    return { type: "text", text };
  });
  return found ? { messages: local, moved } : undefined;
}

/** Where a provider's request or compaction window has a file block: the item, its part, and the files. */
export type PlacedFile = { readonly item: number; readonly part: number; readonly source: FileSource };
type Items = readonly Record<string, unknown>[];
const partsOf = (item: Record<string, unknown> | undefined): readonly { readonly text?: unknown }[] =>
  item?.role === "user" && Array.isArray(item.content) ? item.content : [];

/**
 * As `withLocalFiles`, with a key of its own in front of each file block, so `place` finds that block in the
 * provider's form of the messages, whatever else reads the same. `place` takes the keys out.
 */
export async function withPlacedFiles(messages: readonly Message[], locate: FileLocator) {
  const blocks = new Map<string, FileBlock>();
  const keyLength = randomUUID().length;
  const keyed = await withBlocks(messages, locate, (block) => {
    const key = randomUUID();
    blocks.set(key, block);
    return { type: "text", text: key + block.text };
  });
  const place = (items: Items): { readonly items: Items; readonly files: readonly PlacedFile[] } => {
    const files: PlacedFile[] = [];
    const placed = items.map((entry, item) => {
      const parts = partsOf(entry);
      const content = parts.map((value, part) => {
        const block = typeof value.text === "string" ? blocks.get(value.text.slice(0, keyLength)) : undefined;
        if (!block) return value;
        files.push({ item, part, source: block.source });
        return { ...value, text: block.text };
      });
      return parts.length ? { ...entry, content } : entry;
    });
    return { items: placed, files };
  };
  return { messages: keyed, place };
}

/**
 * Where a window's items have the `files` of the request it was made from. The provider keeps user messages
 * as they were, in order and the latest ones first, so they are matched from the end.
 */
export function keptFiles(request: Items, files: readonly PlacedFile[], window: Items): PlacedFile[] {
  if (!files.length) return [];
  const words = (item: Record<string, unknown>) =>
    partsOf(item).length ? JSON.stringify(partsOf(item).map(({ text }) => text ?? null)) : undefined;
  const sent = request.map(words);
  const kept: PlacedFile[] = [];
  for (let item = window.length - 1, from = sent.length - 1; item >= 0; item--) {
    const said = words(window[item] ?? {});
    const at = said === undefined || from < 0 ? -1 : sent.lastIndexOf(said, from);
    if (at < 0) continue;
    from = at - 1;
    kept.push(...files.filter((file) => file.item === at).map((file) => ({ ...file, item })));
  }
  return kept;
}

/** A window's items with their file blocks as they read on this machine. */
export async function withLocalWindowFiles(items: Items, files: readonly PlacedFile[], locate: FileLocator): Promise<Items> {
  const local = [...items];
  for (const { item, part, source } of files) {
    const parts = [...partsOf(local[item])];
    parts[part] = { ...parts[part], text: await localText(source, String(parts[part]?.text), locate) };
    local[item] = { ...local[item], content: parts };
  }
  return local;
}
