import { readFile } from "node:fs/promises";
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

/** A message's files: the references its entry keeps, and what the model gets after the person's words. */
export type MessageFiles = {
  readonly attachments: readonly FileAttachment[];
  readonly images: readonly ImageContent[];
  /** Text files whole, then the paths of the others. The chat shows the attachments instead. */
  readonly notes: readonly TextContent[];
};

const LIST = "Attached files:\n";
const oneLine = (name: string) => name.replace(/[\r\n"]+/g, " ");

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
 * where the channel's tools read it.
 */
export async function messageFiles(call: HostCall, attachments: readonly FileAttachment[]): Promise<MessageFiles> {
  const images: ImageContent[] = [];
  const notes: TextContent[] = [];
  const listed: string[] = [];
  for (const file of attachments) {
    const { path } = await call("content.file", { digest: file.digest });
    const name = oneLine(file.name);
    const inline = file.mimeType.startsWith("text/") && file.size < MAX_INLINE_TEXT_BYTES;
    if (isImage(file) || inline) {
      const bytes = await readFile(path);
      if (bytes.length !== file.size) throw new Error(`${file.name} is not the file that was attached`);
      if (isImage(file)) {
        images.push({ type: "image", data: bytes.toString("base64"), mimeType: file.mimeType });
        continue;
      }
      const text = textOf(bytes);
      if (text !== undefined) {
        notes.push({ type: "text", text: `<file name="${name}" path="${path}">\n${text}\n</file>` });
        continue;
      }
    }
    listed.push(`- ${name}: ${path}`);
  }
  if (listed.length) notes.push({ type: "text", text: LIST + listed.join("\n") });
  return { attachments, images, notes };
}

/** Where a digest's file is on this machine, or undefined while it cannot be had. */
export type FileLocator = (digest: string) => Promise<string | undefined>;

/** Asks the server once for each file; one it could not give is asked for again a minute later. */
export function fileLocator(call: HostCall): FileLocator {
  const asked = new Map<string, Promise<string | undefined>>();
  return (digest) => {
    const known = asked.get(digest);
    if (known) return known;
    const path = call("content.file", { digest }).then(
      (file) => file.path,
      () => {
        setTimeout(() => asked.delete(digest), 60_000).unref();
        return undefined;
      },
    );
    asked.set(digest, path);
    return path;
  };
}

/** A path in a content store (`ContentStore.swift`) at the end of a line of `LIST`, or in a `<file>` tag. */
const LISTED = /(?<=: )\/.*\/([0-9a-f]{64})$/gm;
const TAGGED = /(?<=^<file name="[^"\n]*" path=")\/[^"\n]*\/([0-9a-f]{64})(?=">\n)/g;

/**
 * The messages with their files' paths as they are on this machine: a channel that moved here has
 * messages that name them where it ran before. Undefined when every path is right already.
 */
export async function withLocalFiles(
  messages: readonly Message[],
  locate: FileLocator,
): Promise<readonly Message[] | undefined> {
  let changed = false;
  const local = await Promise.all(
    messages.map(async (message) => {
      if (message.role !== "user" || typeof message.content === "string") return message;
      let moved = false;
      const content = await Promise.all(
        message.content.map(async (block) => {
          if (block.type !== "text") return block;
          const paths = block.text.startsWith(LIST) ? LISTED : block.text.startsWith("<file name=") ? TAGGED : undefined;
          if (!paths) return block;
          const now = new Map<string, string>();
          for (const [path, digest] of block.text.matchAll(paths)) {
            const here = digest && (await locate(digest));
            if (here && here !== path) now.set(path, here);
          }
          if (!now.size) return block;
          moved = true;
          return { ...block, text: block.text.replace(paths, (path) => now.get(path) ?? path) };
        }),
      );
      if (!moved) return message;
      changed = true;
      return { ...message, content };
    }),
  );
  return changed ? local : undefined;
}
