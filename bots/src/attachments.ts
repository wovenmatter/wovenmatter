import { readFile } from "node:fs/promises";
import type { ImageContent } from "@earendil-works/pi-ai";
import { z } from "zod";
import type { HostCall } from "./host/channel.ts";

/** Images on one message or post. */
export const MAX_ATTACHMENTS = 8;
/**
 * The most an attached image may hold. The app makes every image it attaches one every model takes
 * (`app/App/Client/Types/MessageImage.swift`, the same 3 MiB), so a larger one was not sent from it.
 */
export const MAX_IMAGE_BYTES = 3 * 1024 * 1024;

/**
 * An image the person attached to a chat message or a Forum post. Its bytes are in the host
 * server's content store under `digest`; the runtime keeps only this reference and reads the bytes
 * through the server (`content.file`) whenever a model is to see the image.
 */
export const messageAttachment = z.strictObject({
  name: z.string().trim().min(1).max(255),
  mimeType: z.enum(["image/png", "image/jpeg", "image/gif", "image/webp"]),
  digest: z.string().regex(/^[0-9a-f]{64}$/),
  size: z.number().int().min(1).max(MAX_IMAGE_BYTES),
});
export type MessageAttachment = z.infer<typeof messageAttachment>;

export const messageAttachments = z.array(messageAttachment).max(MAX_ATTACHMENTS);

/** The most a file a bot hands back with `send_file` may hold: the server's limit. */
export const MAX_FILE_BYTES = 25 * 1024 * 1024;

/**
 * A file on a message or post: an image the person attached (a `MessageAttachment`), or any file a
 * bot handed back with `send_file`. Its bytes are in the host server's content store under `digest`.
 */
export const fileAttachment = z.strictObject({
  name: z.string().trim().min(1).max(255),
  mimeType: z.string().min(1).max(255),
  digest: z.string().regex(/^[0-9a-f]{64}$/),
  size: z.number().int().min(0).max(MAX_FILE_BYTES),
});
export type FileAttachment = z.infer<typeof fileAttachment>;

/** The files stored with a post or handed back in a tool result; anything malformed is left out. */
export function filesOf(value: unknown): FileAttachment[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const parsed = fileAttachment.safeParse(item);
    return parsed.success ? [parsed.data] : [];
  });
}

/** The images a model sees for attachments, in their order. */
export type ImageLoader = (attachments: readonly MessageAttachment[]) => Promise<ImageContent[]>;

/** Reads each image from the file the server keeps it in. */
export function hostImages(call: HostCall): ImageLoader {
  return (attachments) =>
    Promise.all(
      attachments.map(async (attachment) => {
        const { path } = await call("content.file", { digest: attachment.digest });
        const bytes = await readFile(path);
        if (bytes.length !== attachment.size) throw new Error(`${attachment.name} is not the image that was attached`);
        return { type: "image" as const, data: bytes.toString("base64"), mimeType: attachment.mimeType };
      }),
    );
}

/** The attachments stored with an input or a post; anything malformed is left out. */
export function attachmentsOf(value: unknown): MessageAttachment[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const parsed = messageAttachment.safeParse(item);
    return parsed.success ? [parsed.data] : [];
  });
}

/** How the model is told which image is which, in the text before them. */
export function imageMarkers(attachments: readonly MessageAttachment[], first = 1): string {
  return attachments.map((attachment, index) => `[image ${first + index}: ${attachment.name}]`).join(" ");
}
