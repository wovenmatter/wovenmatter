# Channels

A channel is a long-running Pi Durable agent with a main chat, threads,
memory and a folder. Give it ongoing work, like tracking a project.

## Create a channel

1. Open **Channels** in the Mac sidebar or from **Home** on
   [iPhone or iPad](../../ios/README.md). Choose **New channel**, or press
   **⌥⌘N** on a Mac.
2. Name it and choose an online Mac or Linux machine when prompted.
3. Finish first-time setup on a Mac. In **Subscriptions & API Keys**,
   connect a provider for the channel’s machine. In the channel’s setup
   screen, pick the default model and choose **Use this model**.

On Mac, right-click a channel and choose **Move to**. On iPhone and iPad,
open the channel and use its **…** menu. Its chats, memory
and folder move together. Other channels keep running. Check subscription
sign-ins on the destination before moving. Both machines should run the
same release.

Channels run as you. Their shell and file tools start in the channel’s
folder and can reach anything you can on that machine. They use its
installed tools, GitHub access and subscription sign-ins. API keys and
model profiles sync across machines.

## Work with channels

Start a thread from a reply to work separately. A channel can create
another on its own machine, rename channels and choose their profiles.
On Mac, right-click a channel to rename, reorder, group, move, export or
delete it. Right-click a thread to pin or export it. On iPhone and iPad, the
**…** menu of an open channel renames, moves or deletes it.
Restore deleted channels in **Settings → Channels → Channels**.

To rename or delete a thread, right-click it on Mac or touch and hold it
on iPhone and iPad, in Channels, Recents or the Inbox, or use the open thread’s
**…** menu. The channel’s machine must be
online. A deleted thread can’t be restored.

Drag channels to reorder or group them. The order syncs across machines.
You can also ask a channel or session to do it: “put Eli in the same group
as Cleo” or “make a group called Work”. It can move channels on any of your
machines, and create, rename and remove groups, even while your Mac is locked.
Removing a group keeps its channels.
Saved chats remain readable offline. Inbox includes unsettled channel chats.

Search above the list to find channels by name and threads by title, or either
by its last message. It also finds those on a machine that is offline.

### Your name

Channels call you "the user" until they know your name. Set it in **Settings →
Channels** under **Your name**, or tell any channel. Your first channel asks
for it when it greets you.

### Goals

Type `/goal` and an objective in a channel’s main chat or a thread, on Mac,
iPhone or iPad. The channel keeps working, turn after turn, until it is met.
A bar above the message box shows the goal while it lasts: expand it to read
it, or delete it. Stop pauses the goal and your next message resumes it. Its
timers wait while it works. If its model runs out of usage, it goes on with a
fallback model as it would for a message, and stops if there is none.

## A channel's folder

Each channel gets a folder named after it under `Channels` in the machine’s
projects directory (normally `~/Woven Matter/Channels`). **Delete permanently**
removes that folder, conversations, memory and settings.

When a channel fetches a page with its own fetch tool, it tells the site it is
`WovenMatter-Bot`, with a link to this project. It sends nothing about you.

## Settings for your channels

On Mac, **Settings → Channels** shows these options when connected.

- **Profiles**: the main model for a channel's main chat and threads and its
  reasoning level (High unless you pick another), fallback models, a pool of
  models for subagents, and the memory extraction model and its reasoning level
  (Medium unless you pick another). The main model picks each subagent's model
  and reasoning level. Threads are named the way your chats are, with the
  title setup in **Settings → General → Conversation titles**. Under
  **Available models**, **Subscriptions & API Keys** opens the sign-ins your
  channels use; a channel uses those of the machine it runs on.
- **Speed**, in a profile's main model: Fast, and Ultrafast on models that offer
  it, where your ChatGPT plan includes them. The main model and its fallbacks
  run at the speed you pick. A fallback that doesn't offer it, or a channel on a
  machine whose sign-in doesn't, runs at Standard.
- **Channels**: each channel's name and profile, in the sidebar's order. This
  page also has each channel's memory, and deleted channels you can **Restore**.

Choose **Woven MCP access** or open **Settings → MCP → Woven MCP**.
**Give channels Woven MCP** controls access for all channels. Choose
**Tools for every channel** to set defaults, or select a channel to override
them or revoke access. Computer Use starts off. Changes apply immediately.
**Timers** and **Scheduled tasks** let a channel prompt itself later and
[schedule work](schedules-and-usage.md); both start on. With either one on, a
channel can also list and delete timers and tasks of both kinds.

Channels can preview and show interactive replies and send files to your
chat and Library. Browser Use reaches the Mac window you messaged from,
or the most recently used open window. For unattended browsing, enable
[background access](notes-and-data.md#background-browsers) for both the
machine and the channel. Computer Use requires permission and the app
open on the Mac running the channel.

When a channel needs a password or key, it opens a private card above
the message box. What you enter goes straight to the channel’s machine,
never into the chat or to the model. The channel shows **Needs approval**
in the sidebar and Inbox until you answer.

A channel can start sessions on your machines, check progress, send more
work and stop sessions it started. Specify the harness, model, reasoning
level and permission mode or use the destination’s new chat defaults.

With `message_channel`, sessions reply to the last chat the channel wrote
from. Channels look for the other channel’s last message in the current
chat, even across machines. Both fall back to the main chat if there’s no
match or the thread was deleted. Choose an existing thread with `threadID`
or the main chat with `mainChat`. In the channel’s chat, a message from a
session, another channel or an outside agent says who it’s from, and one from
a timer or wake-up the channel set says **Timer**. Click a session’s or
channel’s name to open it.
On Mac, each session a channel starts shows as a card where it was started, in
the main chat or thread it was started from. The card says whether the session
is working, done, failed, stopped or needs input. Click it to open the session.
Above the message box, a line counts that chat’s sessions; click it to list them.
On iPhone and iPad, one line says a session started, and another with **Open**
says when it finishes. When a session needs input, the chat shows a line with
**Open** on every device.

Next: [Your machines](machines.md) or [Updates](updates.md).
