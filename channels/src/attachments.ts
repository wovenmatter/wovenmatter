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
/**
 * The most of one message's text files that reach the model as their text; any more go by path. Far less
 * than in other chats (`ACP.swift`): a channel is one long conversation, and a message too large for its
 * model would fail every one after it.
 */
const MAX_INLINE_TEXT_BYTES = 100_000;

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

/**
 * A block the runtime wrote to give the model files. `refs` marks it: a person's own words are never one,
 * whatever they say. It is saved with the message, and its text has a reference where each file's path goes,
 * which every request fills in (`withLocalFiles`): the channel may run on another machine by then.
 */
export type FileBlock = TextContent & { readonly refs: readonly string[] };

export function isFileBlock(block: { readonly type: string }): block is FileBlock {
  return block.type === "text" && Array.isArray((block as Partial<FileBlock>).refs);
}

/** Stands for one file on one message. Its random part keeps it from ever being in what a person writes. */
const fileRef = (digest: string) => `woven-file:${randomUUID()}:${digest}`;

/** A message's files: the references its entry keeps, and what the model gets after the person's words. */
export type MessageFiles = {
  readonly attachments: readonly FileAttachment[];
  readonly images: readonly ImageContent[];
  /** Text files whole, then the paths of the others. The chat shows the attachments instead. */
  readonly blocks: readonly FileBlock[];
};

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
 * image as an image, a small text file as its text, any other file by its path in this machine's content store,
 * where the channel's tools read it. Every file must be the size the message says, which is what
 * `messageAttachments` held to the limits.
 */
export async function messageFiles(call: HostCall, attachments: readonly FileAttachment[]): Promise<MessageFiles> {
  const images: ImageContent[] = [];
  const blocks: FileBlock[] = [];
  const listed: { line: string; ref: string }[] = [];
  let room = MAX_INLINE_TEXT_BYTES;
  const found = await Promise.all(
    attachments.map(async (file) => ({ file, ...(await call("content.file", { digest: file.digest })) })),
  );
  for (const { file, path } of found) {
    if ((await stat(path)).size !== file.size) throw new Error(`${file.name} is not the file that was attached`);
    if (isImage(file)) {
      images.push({ type: "image", data: (await readFile(path)).toString("base64"), mimeType: file.mimeType });
      continue;
    }
    const inline = file.mimeType.startsWith("text/") && file.size <= room;
    const text = inline ? textOf(await readFile(path)) : undefined;
    const name = oneLine(file.name);
    const ref = fileRef(file.digest);
    if (text === undefined) listed.push({ line: `- ${name}: ${ref}`, ref });
    else {
      room -= file.size;
      blocks.push({ type: "text", text: `<file name="${name}" path="${ref}">\n${text}\n</file>`, refs: [ref] });
    }
  }
  if (listed.length) {
    const lines = listed.map(({ line }) => line).join("\n");
    blocks.push({ type: "text", text: `Attached files:\n${lines}`, refs: listed.map(({ ref }) => ref) });
  }
  return { attachments, images, blocks };
}

/** Where a digest's file is on this machine, or undefined while it is not here. */
export type FileLocator = (digest: string) => Promise<string | undefined>;

/** Asks the server for each file until it has it. One not here yet is asked for again by the next request. */
export function fileLocator(call: HostCall): FileLocator {
  const known = new Map<string, string>();
  return async (digest) => {
    const here = known.get(digest);
    if (here) return here;
    const found = await call("content.file", { digest }).catch(() => undefined);
    if (found) known.set(digest, found.path);
    return found?.path;
  };
}

/** What `work` comes to, or a throw as soon as `signal` fires: the work then ends by itself, unheard. */
export function untilAborted<T>(work: () => Promise<T>, signal: AbortSignal | undefined): Promise<T> {
  if (!signal) return work();
  return new Promise((resolve, reject) => {
    const cancel = () => reject(signal.reason);
    if (signal.aborted) return cancel();
    signal.addEventListener("abort", cancel, { once: true });
    void work().then(resolve, reject).finally(() => signal.removeEventListener("abort", cancel));
  });
}

/**
 * `locate` for one request, which `signal` cancels: it asks for each file once. Requests share no lookup,
 * as a file may have come since another one asked.
 */
export function forRequest(locate: FileLocator, signal: AbortSignal | undefined): FileLocator {
  const asked = new Map<string, ReturnType<FileLocator>>();
  return (digest) => {
    const answer = asked.get(digest) ?? untilAborted(() => locate(digest), signal);
    asked.set(digest, answer);
    return answer;
  };
}

const MISSING = "not available on this machine yet";

/** Each reference with what its file is read by on this machine, all looked up at once. */
export function placesOf(refs: readonly string[], locate: FileLocator): Promise<[ref: string, place: string][]> {
  return Promise.all(refs.map(async (ref) => [ref, (await locate(ref.slice(-64))) ?? MISSING]));
}

/**
 * Messages for a request, each file named by its path on this machine, or as not here yet. `write` can add
 * to what is written for a reference. Undefined when no message has a file.
 */
export async function withLocalFiles(
  messages: readonly Message[],
  locate: FileLocator,
  write: (place: string, ref: string) => string = (place) => place,
): Promise<readonly Message[] | undefined> {
  let found = false;
  const local = await Promise.all(
    messages.map(async (message) => {
      if (message.role !== "user" || typeof message.content === "string" || !message.content.some(isFileBlock)) return message;
      found = true;
      const content = await Promise.all(
        message.content.map(async (block) => {
          if (!isFileBlock(block)) return block;
          let { text } = block;
          for (const [ref, place] of await placesOf(block.refs, locate)) {
            const written = write(place, ref);
            text = text.replace(ref, () => written);
          }
          return { type: "text" as const, text };
        }),
      );
      return { ...message, content };
    }),
  );
  return found ? local : undefined;
}

/** The references of the files attached to these messages. One a message only quotes is not among them. */
export function fileRefs(messages: readonly Message[]): string[] {
  return messages.flatMap((message) =>
    message.role === "user" && typeof message.content !== "string"
      ? message.content.flatMap((block) => (isFileBlock(block) ? block.refs : []))
      : [],
  );
}

/**
 * A summarizer's request, which has the saved messages as one text, with `refs` filled in: the references of
 * the files its own conversation has. Any other reference in it is only something somebody wrote, and stays.
 */
export async function withLocalRefs<Input extends { readonly messages: readonly Message[] }>(
  input: Input,
  refs: readonly string[],
  locate: FileLocator,
): Promise<Input> {
  const local = async (text: string) => {
    for (const [ref, place] of await placesOf(refs.filter((ref) => text.includes(ref)), locate)) {
      text = text.replaceAll(ref, () => place);
    }
    return text;
  };
  const messages = await Promise.all(
    input.messages.map(async (message) => {
      if (message.role !== "user" || typeof message.content === "string") return message;
      const blocks = message.content.map(async (block) =>
        block.type === "text" ? { type: "text" as const, text: await local(block.text) } : block,
      );
      return { ...message, content: await Promise.all(blocks) };
    }),
  );
  return { ...input, messages };
}
