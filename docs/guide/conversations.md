# Conversations

Choose **New chat** and select an agent. This Mac's agents come first, then
the agents of your other machines, each with its machine's name; a chat runs
on its agent's machine. Select a model and thinking level where the harness
offers them. The model menu also offers the model's faster speeds where your
ChatGPT plan includes them, in Codex and in Pi Durable: Fast, and Ultrafast on
models that offer it. A speed chosen before the first message is the one it
runs at.

Choose a project and device in the composer. A project lists its devices.
**No project** offers every machine and gives a new chat an empty folder.
Changing either menu after the first message moves the chat. See
[Projects and storage](projects.md).

A chat starts with the first words of your message. With **Generate titles**
enabled in **Settings → General → Conversation titles**, Codex on the chat’s
machine suggests a shorter title. If unavailable, the first words stay.
If you rename a chat, your title takes priority even when another device
is still generating one.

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

To go on with another harness in the same chat, pick it in the model menu's
row of harnesses, and its model and thinking level if you like. Nothing
changes until you send your next message: **Context handoff pending** shows
above the composer, and its close button keeps the chat where it is. Your
message then goes to the other harness with the conversation so far, and a
**Context handoff** line in the chat marks the change. Each reply starts
with the harness and model that answered it. Going back to a
harness the chat used before picks up its own session there, given only what
was said since. The switch waits for a running turn to end, and channels' chats
stay with the channels. Switching away ends background commands the harness was
running for the chat.

## Following the work

While an agent works, its thinking, tool calls and messages appear in the chat
as they happen. Select the turn's header to fold or unfold them at any time.
When the turn ends, they fold under its header, such as **Done after …**, and
the reply stays.

## Woven tools

Woven MCP lets agents work with notes, apps, databases and Library, manage
sessions, message and group channels, and schedule tasks and timers. Choose tools in
**Settings → MCP → Woven MCP**.

Browser Use lets agents and channels use your connection and sign-ins in
the Mac window you messaged from, or the most recently used open window.
For unattended work, enable [background browsers](notes-and-data.md#background-browsers).
Computer Use and visual previews need the app open on the agent’s Mac.
Allow Accessibility and Screen Recording in **Settings → Permissions &
Access** for Computer Use.

On a Mac, Codex prefers OpenAI’s Computer Use for desktop apps when your
Codex installation offers it. **Full Access** can let Codex use an app
without asking you. In **Auto**, Codex reviews requests and may ask you
in the chat. Use **Choose response** to see the available access options,
or **Cancel** to refuse. Only you can answer these requests, including in
a subagent’s chat.

Manage OpenAI’s Computer Use in ChatGPT or Codex. The **Computer Use**
switch under Woven MCP controls Woven’s own tool, which Codex can use
when OpenAI’s tool is unavailable.

## Visual replies

When you ask for a chart, a table, a diagram or something interactive, an
agent can show it in the chat as a visual reply. It appears above the agent's
text, stays when the work above it folds, and is there when you reopen the
chat, on any of your machines. Use the buttons in the top corner to zoom or
expand it. On a Mac, the expanded reply opens in a window you can move and
resize. Its zoom controls leave the chat at its original scale. Click the
dimmed area, press Escape or close the window to return to the chat.

A visual reply runs on its own, with no access to Woven Matter, your
files or the chat; a link in it asks before it opens in your browser. It lives only in
the chat: it is not an app and is not in the Library. For something to keep and
change later, ask for an app instead.

## Files from your agents

When an agent makes a file for you, such as a PDF, a spreadsheet, a document
or a screenshot, it hands it to you in the chat. Images show under its reply;
other files show as chips beside **Copy**. Click a chip to preview the file,
use the arrow to save it, or the menu to open it in its own app or reveal it
in Finder; right-click an image for the same. The file is stored with the chat
and syncs with it, so it opens on any of your Macs, even when the machine the
agent ran on is off, and it is in the **Library** under **Sent to me**. Every
agent can do this, on a Mac or a Linux machine, and so can your channels, from
their files. A file can be at most 25 MB. An agent that only writes a path in
its reply has not handed you the file; ask it to send the file instead.

## Attachments

Use the plus button to **Upload photos or files**, or drop files onto the
composer or paste a screenshot. On a Mac, **Attach note** and **Attach
conversation** give the agent a copy of a note or of another chat as it is when
you send. Attachments stay drafts until you send.
Files you send to a chat on another machine are copied to that machine.
Channels and their threads take the same attachments.
Typing a Mac path in a message does not copy that file anywhere.

## Work across sessions

Run many sessions at once, with one harness or several. Show up to five chats
side by side in panels while others keep running. Open a note beside a chat to
work on it with your agent. Answer questions and permission requests in the
conversation; the choices come from the harness.

**Recents** in the sidebar returns you to recent chats, channels, threads and
notes. Right-click a chat to **Rename** it.

### Subagents

Within a project, delegated work starts as a subagent unless you ask for
an independent session. Work between different projects is independent.
Stopping the parent stops its subagents. Independent sessions keep running.

Open a subagent’s card to follow its work. Results return to the parent.
Subagents inherit the parent’s permission limit. A parent with unrestricted
access or a channel can grant a one-time approval. Other approvals go to
you in the subagent’s chat.

## Chats on other machines

A remote chat streams from its machine. If it goes offline, you can read
saved messages or move the chat to continue from the last synced copy.
**An offline move leaves all files and unpushed changes behind.**

Use the composer menus or right-click the chat and choose **Move to**, then
a device under a project or **No project**.

For a move to or from an iPhone or iPad, keep Woven Matter open on both
devices until the move finishes. Two phones or tablets need a shared online
computer. Start that move on the current device or the Mac. The chat keeps
its history and uses Pi Durable with the destination’s settings. A phone
has no shell or Git. Stop the chat’s timers, wake-ups and GitHub watches
before moving it there. When a turn is running, you can choose whether to
continue it on the phone. Working files stay on the computer. Returning
to the same folder reopens the original worktree if it still belongs to
that repository.

Between online computers, Git moves include the branch, unpushed commits
and uncommitted changes.
If the destination lacks the repository, Woven Matter asks before cloning.
Under **No project**, it clones into the device’s projects directory.
Outside Git, files stay behind. The harness starts a fresh session with
the conversation so far, so its prompt cache starts over.

If the agent is working when you move the chat to another computer of the same
project, it stops and picks up where it left off on the new device. Moving
it to another project asks whether to keep it going there or stop it. A
chat that isn't working waits for your next message. You can also ask the
agent to move the work elsewhere: it asks you to agree in the chat, then
moves when its turn ends.

If a harness no longer has the session behind a chat, the chat says so and
offers **Continue**. Continuing keeps you in the same chat: the harness starts
a new session of its own, given the conversation so far from your library.

If the connection drops while you send, check the chat before sending again;
the agent may have received the message.

Next: [Notes and data](notes-and-data.md) or [Troubleshooting](troubleshooting.md).
