import type { AssistantMessage, Message, ToolResultMessage } from "@earendil-works/pi-ai";
import { contentText } from "@earendil-works/pi-ai";
import type { EntryRecord } from "@earendil-works/pi-durable";
import { type FileAttachment, filesOf, isFileBlock } from "./attachments.ts";
import { goalNotice, goalSent, stripGoalNote } from "./goals.ts";
import { type ErrorIssue, errorIssue } from "./issues.ts";
import { stripFallbackNote } from "./limits.ts";
import { stripContextNote } from "./message-context.ts";
import type { StartedSession, VisualReply } from "./protocol.ts";

/** What a session's report says its turn came to, or that it needs input: the server's `SubagentMark.Outcome`. */
export const REPORT_OUTCOMES = ["finished", "failed", "stopped", "interrupted", "question", "unreachable"] as const;
export type ReportOutcome = (typeof REPORT_OUTCOMES)[number];

/** Who sent a user message, when not the person. With neither id nor source, an agent outside Woven Matter. */
export type MessageSender = {
  readonly name: string;
  /** An agent session. */
  readonly sessionId?: string;
  /** Another channel, and its chat the message came from. */
  readonly channelId?: string;
  readonly conversationId?: number;
  /**
   * What made the server send it (`ItemSource`): "subagent" is a session's report; "timer" and "wakeUp"
   * are the channel's own, by their title; "goal" is its chat's goal, going on.
   */
  readonly source?: "subagent" | "timer" | "wakeUp" | "goal";
  /** With "subagent": what the report says. */
  readonly outcome?: ReportOutcome;
};

/** What clients render for one durable entry. */
export type DisplayEntry = {
  readonly id: number;
  /** The conversation that owns the entry; differs from the viewed one for inherited entries. */
  readonly conversationId: number;
  readonly role: "user" | "assistant";
  /** As the channel reads it: a channel's message starts with a line that says so. */
  readonly text: string;
  /** user: who sent it, when not the person. */
  readonly from?: MessageSender;
  /** The saved message timestamp, in epoch milliseconds. */
  readonly createdAt: number;
  /** Words in a tool round, not the answer that ends a turn. Never the call itself. */
  readonly commentary?: true;
  /** An input accepted into work already in progress, rather than a new request. */
  readonly steering?: true;
  readonly error?: string;
  /** What the user can do about `error` (issues.ts); clients show the matching actions. */
  readonly issue?: ErrorIssue;
  /** Woven's own line about the chat (its goal was met, or paused), not a reply. */
  readonly notice?: true;
  /** An assistant reply the user stopped part-way (`conversation.abort`). */
  readonly stopped?: true;
  /** Visual replies the channel published here with `render_html`, shown above the text. */
  readonly visualReplies?: readonly VisualReply[];
  /** Sessions the channel started here with `start_session`. */
  readonly sessions?: readonly StartedSession[];
  /** Files the person attached to their message, or the files the channel handed back with `send_file`. */
  readonly attachments?: readonly FileAttachment[];
  /** user: the name the app that sent it gave it (`message.send`). */
  readonly clientId?: string;
};

/** The visual reply a successful `render_html` call published, from its result's details. */
export function publishedVisualReply(message: ToolResultMessage | undefined): VisualReply | undefined {
  if (!message || message.isError) return undefined;
  const reply = (message.details as { wovenVisualReply?: VisualReply } | undefined)?.wovenVisualReply;
  return reply && typeof reply.digest === "string" ? reply : undefined;
}

/** The session a successful `start_session` call started, from its result's details. */
export function startedSession(message: ToolResultMessage | undefined): StartedSession | undefined {
  if (!message || message.isError) return undefined;
  const session = (message.details as { wovenSession?: StartedSession } | undefined)?.wovenSession;
  return session && Array.isArray(session.subagents) ? session : undefined;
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

/** The chat text of a user or assistant message (notes and files for the model removed). */
export function messageText(message: Message): string {
  if (message.role === "user") {
    const content = message.content;
    // A fallback note in front of a turn is for the model, not the chat.
    return stripGoalNote(
      stripContextNote(
        stripFallbackNote(
          typeof content === "string" ? content : contentText(content.filter((block) => !isFileBlock(block))),
        ),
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

/** The name the app that sent a chat message gave it, as its entry records it (`Channel.send`). */
export function inputClientId(entry: { readonly kind?: unknown; readonly data?: unknown } | undefined): string | undefined {
  const data = entry?.data as { readonly clientId?: unknown } | undefined;
  if (entry?.kind !== "channel.input" || !data || typeof data !== "object" || Array.isArray(data)) return undefined;
  return typeof data.clientId === "string" ? data.clientId : undefined;
}

/** Who sent a chat message, as its entry records them (`Channel.send`). */
export function messageSender(entry: EntryRecord): MessageSender | undefined {
  const data = entry.data;
  if (entry.kind !== "channel.input" || !data || typeof data !== "object" || Array.isArray(data)) return undefined;
  const { from, fromChannel } = data as {
    from?: MessageSender;
    fromChannel?: { channelId?: unknown; conversationId?: unknown };
  };
  if (typeof from?.name === "string") return from;
  if (typeof fromChannel?.channelId !== "string") return undefined;
  const { channelId, conversationId } = fromChannel;
  // The entry names a channel by id only. Its name is in the line `message_channel` starts with (tools.ts).
  const input = entry.model?.find((message) => message.role === "user");
  const line = input ? messageText(input) : "";
  const end = line.indexOf(`" (id ${channelId})`);
  return {
    name: (end < 0 ? "" : line.slice(line.indexOf('"') + 1, end)) || "another channel",
    channelId,
    ...(typeof conversationId === "number" ? { conversationId } : {}),
  };
}

// Pi appends an idle input at submission, but a queued steer is appended by the
// running task at a round boundary. Task IDs themselves change between rounds.
export function isSteering(entry: EntryRecord): boolean {
  return entry.kind === "channel.input" && entry.byTaskId !== undefined && !goalSent(entry);
}

/** What of the channel's own sent a message, when one did: a timer or wake-up (`Channel.send`), or its goal. */
export function ownSource(entry: EntryRecord): "timer" | "wakeUp" | "goal" | undefined {
  const source = messageSender(entry)?.source;
  return source === "timer" || source === "wakeUp" || source === "goal" ? source : undefined;
}

/** A clean finish with no words (for example after publishing a file) still ends the clock. */
export function endsWithoutText(message: Message): boolean {
  return message.role === "assistant" && message.stopReason === "stop" &&
    !message.content.some((block) => block.type === "toolCall" || (block.type === "text" && block.text));
}

export function displayEntry(entry: EntryRecord): DisplayEntry | undefined {
  if (hiddenInput(entry)) return undefined;
  const notice = goalNotice(entry);
  if (notice) {
    return {
      id: entry.id, conversationId: entry.conversationId, role: "assistant", createdAt: notice.at, text: notice.text, notice: true,
    };
  }
  const visualReplies: VisualReply[] = [];
  const sessions: StartedSession[] = [];
  const handed: NonNullable<ReturnType<typeof handedFile>>[] = [];
  let publicationTime: number | undefined;
  for (const message of entry.model ?? []) {
    if (message.role !== "toolResult") continue;
    const reply = publishedVisualReply(message);
    const session = startedSession(message);
    const file = handedFile(message);
    if (reply) visualReplies.push(reply);
    if (session) sessions.push(session);
    if (file) handed.push(file);
    if (reply || session || file) publicationTime ??= message.timestamp;
  }
  const files = handed.map((file) => file.attachment);
  const captions = handed.map((file) => file.caption).filter(Boolean).join("\n\n");
  const shown = { ...(visualReplies.length ? { visualReplies } : {}), ...(sessions.length ? { sessions } : {}) };
  for (const message of entry.model ?? []) {
    if (message.role !== "user" && message.role !== "assistant") continue;
    const text = messageText(message);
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
    const from = message.role === "user" ? messageSender(entry) : undefined;
    const clientId = message.role === "user" ? inputClientId(entry) : undefined;
    return {
      id: entry.id,
      conversationId: entry.conversationId,
      role: message.role,
      createdAt: message.role === "assistant" ? replyTime(message) : message.timestamp,
      ...(commentary ? { commentary: true as const } : {}),
      ...(message.role === "user" && isSteering(entry) ? { steering: true as const } : {}),
      // A caption stands in for words the reply does not have.
      text: text || (message.role === "assistant" ? captions : ""),
      ...(from ? { from } : {}),
      ...(error ? { error } : {}),
      ...(issue ? { issue } : {}),
      ...(stopReason === "aborted" ? { stopped: true as const } : {}),
      ...(attachments.length ? { attachments } : {}),
      ...(clientId ? { clientId } : {}),
      ...shown,
    };
  }
  // The sessions it started, and the files it handed back with their captions, show when the entry says nothing else.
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
