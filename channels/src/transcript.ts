import type { AssistantMessage, Message, ToolResultMessage } from "@earendil-works/pi-ai";
import { contentText } from "@earendil-works/pi-ai";
import type { EntryRecord } from "@earendil-works/pi-durable";
import { type FileAttachment, filesOf } from "./attachments.ts";
import { type ErrorIssue, errorIssue } from "./issues.ts";
import { stripFallbackNote } from "./limits.ts";
import { stripContextNote } from "./message-context.ts";
import type { VisualReply } from "./protocol.ts";

/** What clients render for one durable entry. */
export type DisplayEntry = {
  readonly id: number;
  /** The conversation that owns the entry; differs from the viewed one for inherited entries. */
  readonly conversationId: number;
  readonly role: "user" | "assistant";
  readonly text: string;
  /** The saved message timestamp, in epoch milliseconds. */
  readonly createdAt: number;
  /** Words in a tool round, not the answer that ends a turn. Never the call itself. */
  readonly commentary?: true;
  /** An input accepted into work already in progress, rather than a new request. */
  readonly steering?: true;
  readonly error?: string;
  /** What the user can do about `error` (issues.ts); clients show the matching actions. */
  readonly issue?: ErrorIssue;
  /** An assistant reply the user stopped part-way (`conversation.abort`). */
  readonly stopped?: true;
  /** Visual replies the channel published here with `render_html`, shown above the text. */
  readonly visualReplies?: readonly VisualReply[];
  /** Files the person attached to their message, or the files the channel handed back with `send_file`. */
  readonly attachments?: readonly FileAttachment[];
};

/** The visual reply a successful `render_html` call published, from its result's details. */
export function publishedVisualReply(message: ToolResultMessage | undefined): VisualReply | undefined {
  if (!message || message.isError) return undefined;
  const reply = (message.details as { wovenVisualReply?: VisualReply } | undefined)?.wovenVisualReply;
  return reply && typeof reply.digest === "string" ? reply : undefined;
}

/** The file a successful `send_file` call handed back, with its caption, from its result's details. */
export function handedFile(
  message: ToolResultMessage | undefined,
): { readonly attachment: FileAttachment; readonly caption: string } | undefined {
  if (!message || message.isError) return undefined;
  const details = message.details as { wovenAttachment?: unknown; wovenCaption?: unknown } | undefined;
  const [attachment] = filesOf([details?.wovenAttachment]);
  if (!attachment) return undefined;
  return { attachment, caption: typeof details?.wovenCaption === "string" ? details.wovenCaption : "" };
}

/**
 * The chat text of a user or assistant message (notes for the model removed). `fileNotes`: how many
 * blocks at a user message's end give the model its files (`fileNotes`).
 */
export function messageText(message: Message, fileNotes = 0): string {
  if (message.role === "user") {
    const content = message.content;
    // A fallback note in front of a turn is for the model, not the chat.
    return stripContextNote(
      stripFallbackNote(
        typeof content === "string" ? content : contentText(content.slice(0, content.length - fileNotes)),
      ),
    );
  }
  if (message.role === "assistant") {
    return message.content
      .filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("");
  }
  return "";
}

/** Pi timestamps a request at its start. The reply arrives at its end, in both copies of the chat. */
export function replyTime(message: AssistantMessage): number {
  return message.timestamp + Math.round(message.durationMs ?? 0);
}

/** Hidden inputs (the first channel's greeting trigger) reach the model, never the chat. */
export function hiddenInput(entry: EntryRecord): boolean {
  const data = entry.data;
  return (
    entry.kind === "channel.input" &&
    !!data &&
    typeof data === "object" &&
    !Array.isArray(data) &&
    data.hidden === true
  );
}

/** The files the person attached to a chat message, as its entry records them (`Channel.send`). */
export function inputAttachments(entry: EntryRecord): FileAttachment[] {
  const data = entry.data;
  if (entry.kind !== "channel.input" || !data || typeof data !== "object" || Array.isArray(data)) return [];
  return filesOf(data.attachments);
}

/** How many blocks at the end of a chat message are its files for the model, as its entry records them. */
export function fileNotes(entry: EntryRecord): number {
  const data = entry.data;
  if (entry.kind !== "channel.input" || !data || typeof data !== "object" || Array.isArray(data)) return 0;
  return typeof data.fileNotes === "number" ? data.fileNotes : 0;
}

// Pi appends an idle input at submission, but a queued steer is appended by the
// running task at a round boundary. Task IDs themselves change between rounds.
export function isSteering(entry: EntryRecord): boolean {
  return entry.kind === "channel.input" && entry.byTaskId !== undefined;
}

/** A clean finish with no words (for example after publishing a file) still ends the clock. */
export function endsWithoutText(message: Message): boolean {
  return message.role === "assistant" && message.stopReason === "stop" &&
    !message.content.some((block) => block.type === "toolCall" || (block.type === "text" && block.text));
}

export function displayEntry(entry: EntryRecord): DisplayEntry | undefined {
  if (hiddenInput(entry)) return undefined;
  const visualReplies: VisualReply[] = [];
  const handed: NonNullable<ReturnType<typeof handedFile>>[] = [];
  let publicationTime: number | undefined;
  for (const message of entry.model ?? []) {
    if (message.role !== "toolResult") continue;
    const reply = publishedVisualReply(message);
    const file = handedFile(message);
    if (reply) visualReplies.push(reply);
    if (file) handed.push(file);
    if (reply || file) publicationTime ??= message.timestamp;
  }
  const files = handed.map((file) => file.attachment);
  const captions = handed.map((file) => file.caption).filter(Boolean).join("\n\n");
  const shown = visualReplies.length ? { visualReplies } : {};
  for (const message of entry.model ?? []) {
    if (message.role !== "user" && message.role !== "assistant") continue;
    const text = messageText(message, fileNotes(entry));
    const stopReason = message.role === "assistant" ? message.stopReason : undefined;
    const error =
      stopReason === "error"
        ? ((message as AssistantMessage).errorMessage ?? "model error")
        : undefined;
    const attachments: readonly FileAttachment[] = message.role === "user" ? inputAttachments(entry) : files;
    if (!text && !error && !attachments.length && stopReason !== "aborted" && !endsWithoutText(message)) continue;
    // Pi Durable starts another round only with both the reason and an actual call. A
    // provider can say toolUse without a call, and an interrupted call can have partial text.
    const commentary = message.role === "assistant" && message.stopReason === "toolUse" &&
      message.content.some((block) => block.type === "toolCall");
    const issue = error ? errorIssue(message as AssistantMessage) : undefined;
    return {
      id: entry.id,
      conversationId: entry.conversationId,
      role: message.role,
      createdAt: message.role === "assistant" ? replyTime(message) : message.timestamp,
      ...(commentary ? { commentary: true as const } : {}),
      ...(message.role === "user" && isSteering(entry) ? { steering: true as const } : {}),
      // A caption stands in for words the reply does not have.
      text: text || (message.role === "assistant" ? captions : ""),
      ...(error ? { error } : {}),
      ...(issue ? { issue } : {}),
      ...(stopReason === "aborted" ? { stopped: true as const } : {}),
      ...(attachments.length ? { attachments } : {}),
      ...shown,
    };
  }
  // The files the channel handed back show with their captions when the entry says nothing else.
  return publicationTime !== undefined
    ? {
        id: entry.id,
        conversationId: entry.conversationId,
        role: "assistant",
        createdAt: publicationTime,
        text: captions,
        ...shown,
        ...(files.length ? { attachments: files } : {}),
      }
    : undefined;
}

export function assistantText(message: AssistantMessage | undefined): string {
  return message ? messageText(message) : "";
}
