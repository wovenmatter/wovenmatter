# Conversations

Choose **New chat** and select an agent. This Mac's agents come first, then
the agents of your other machines, each with its machine's name; a chat runs
on its agent's machine. Select a model and thinking level where the harness
offers them.

Before the first message, the composer's folder selector lists **All
workspaces** and the folders of the agent's machine. **All workspaces** gives
the chat its own empty working directory. The first message fixes the folder
and working directory; start a new chat for another one. See
[Folders and storage](workspaces.md).

The first message names the chat. With **Generate titles** in **Settings →
General → Conversation titles**, on by default, your Codex account on this Mac
writes a short title (GPT-6 Luna at medium thinking unless you choose another).
Without it, or until the title arrives, the chat is named with the message's
first words.

## Models, thinking and permissions

Choices made in the composer belong to that conversation and stay with it.
New chats start from the harness's **Defaults for new chats** in **Settings →
Agents**.

Woven Matter offers at most two permission choices, and only those the harness
supports appear:

- **Full Access** runs commands and edits without ordinary approval prompts,
  within the harness's own enforced policy. It is the default for new chats.
- **Auto**, the harness's own auto mode, lets the harness's review system decide
  what to approve. Codex, Claude Code and Grok Build offer it.

Pi Durable and OpenCode always run in Full Access. Questions and sign-in steps
still need your answer in every mode.

## Following the work

While an agent works, its thinking, tool calls and messages appear in the chat
as they happen. Select the turn's header to fold or unfold them at any time.
When the turn ends, they fold under its header, such as **Done after …**, and
the reply stays.

## Woven tools

Every agent reaches Woven Matter through the Woven MCP. With it, agents can
read notes, pages, sheets and apps and edit all but sheets, query and write databases, search the
Library, start or message other sessions on any of your machines and choose
or change the model, reasoning level and permission mode they run with, talk to
your bots, schedule tasks and timers, and use your browser in the Woven Matter
window. Agents on any of your machines, and your bots, use the window on the
Mac you sent your message from, or, for work nobody sent from a Mac or when
the app is closed there, the Mac you used most recently with Woven Matter
open. For pages you have open there, agents use your browser first, with your
connection and sign-ins, rather than their own browser or a web fetch. The computer
tool lets an agent see and use other apps on its own Mac once Accessibility
and Screen Recording are allowed in **Settings → Permissions & Access**. The
browser needs the app open on one of your Macs; the computer tool, and an
agent's preview of a visual reply before it shows it, need it open on the
agent's own Mac.

## Visual replies

When you ask for a chart, a table, a diagram or something interactive, an
agent can show it in the chat as a visual reply. It appears above the agent's
text, stays when the work above it folds, and is there when you reopen the
chat, on any of your machines. Use the buttons beside its title to zoom or
expand it. A visual reply runs on its own, with no access to Woven Matter, your
files or the chat; a link in it asks before it opens in your browser. It lives only in
the chat: it is not a Page and is not in the Library. For something to keep and
change later, ask for an app instead.

## Files from your agents

When an agent makes a file for you, such as a PDF, a spreadsheet, a document
or a screenshot, it hands it to you in the chat. Images show under its reply;
other files show as chips beside **Copy**. Click a chip to preview the file,
use the arrow to save it, or the menu to open it in its own app or reveal it
in Finder; right-click an image for the same. The file is stored with the chat
and syncs with it, so it opens on any of your Macs, even when the machine the
agent ran on is off, and it is in the **Library** under **Sent to me**. Every
agent can do this, on a Mac or a Linux machine, and so can your bots, from
their files. A file can be at most 25 MB. An agent that only writes a path in
its reply has not handed you the file; ask it to send the file instead.

## Attachments

Use the plus button to **Upload photos or files**, or drop files onto the
composer or paste a screenshot. Attachments stay drafts until you send.
Files you send to a chat on another machine are copied to that machine.
Typing a Mac path in a message does not copy that file anywhere.

## Work across sessions

Run many sessions at once, with one harness or several. Show up to five chats
side by side in panels while others keep running. Open a note beside a chat to
work on it with your agent. Answer questions and permission requests in the
conversation; the choices come from the harness.

**Recents** in the sidebar returns you to recent work. Right-click a chat to
**Rename** it.

## Chats on other machines

A chat on another Mac or a Linux machine streams live from that machine while
it is online. When that machine is offline, the chat shows its saved messages
and sending is off until it is back. Every finished message is saved in your
library, so every machine can read the chat.

To move a chat to another folder or to another machine's workspace,
right-click it and choose **Move to**, then the folder, or **No folder**
under a workspace. It stays the same chat with all its messages. The harness
in the new place starts a new session of its own and reads what it needs of
the conversation so far from your library, so its prompt cache starts over;
the chat says where it moved. Stop a running chat before moving it.

If a harness no longer has the session behind a chat, the chat says so and
offers **Continue**. Continuing keeps you in the same chat: the harness starts
a new session of its own and reads what it needs of the conversation so far
from your library.

If the connection drops while you send, check the chat before sending again;
the agent may have received the message.

Next: [Notes and data](notes-and-data.md) or [Troubleshooting](troubleshooting.md).
