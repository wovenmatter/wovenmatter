# Folders and storage

A folder is a name plus a directory on each device it is linked to. Chats in
it run on one of those devices. Conversations, notes and apps are kept in your
library; project files stay in the folder's directories.

## Create a folder

In the sidebar, choose **New workspace**, then the device that should own it.
That device must be online.

- **Create New** makes an empty directory with the folder's name in
  `~/Woven Matter` on that machine. A number is added when the name is taken.
- **Link Existing** uses a directory that is already on that machine. Its
  files and project instructions are kept as they are. For another machine,
  you browse its directories through its own server.

New folders get no preset files, `AGENTS.md` or `CLAUDE.md`.

## A folder on several devices

Click the devices under the count on a folder's page, or choose **Devices…**
on its right-click menu, to see each device with its directory there.

- **Add device…** links a directory on another device: a new one or one you
  have. Linking a directory that is already a folder there brings that folder
  in, with its chats.
- **Make default** picks the device new chats start on. While it is offline,
  they start on another online device of the folder.
- **Change folder…** gives a device a new directory for new chats. Chats in
  the earlier directory stay in the folder.
- **Unlink** takes a device out. Its directory becomes a folder of its own
  again, with its chats.

Rename, pin, reorder and remove apply to the folder on every device.

**Rename** changes the folder's name in Woven Matter, not its directory.
Removing a folder offers **Remove folder only** or, for a directory Woven
Matter made, **Delete folder and directory**. A directory you linked is never
deleted.

## Chats without a folder

A chat started without a folder gets its own empty working directory in the
server's data folder on its device. Before the first message, the composer's
folder and device selectors can still move the chat. After the first message
the folder, device and working directory are fixed; start a new chat to work
somewhere else.

Project files do not sync between machines. Copy them yourself when you move
work from one machine to another.

## Where your work lives

| Location | What it holds |
| --- | --- |
| A folder's directory | Project files and your project instructions |
| The Woven server's data folder on each machine | That machine's copy of your library, its databases, and working directories for chats without a folder |
| Each harness's own storage | Its sign-ins, configuration and native session history |

Each database is its own SQLite file owned by one machine; see
[Notes and data](notes-and-data.md).

Woven Matter adds a short instruction block about its tools to the sessions it
starts. It does not change your project instruction files or your own global
instructions.

Back up project files on each machine yourself; the library syncs your chats
and notes, not project files.

Next: [Conversations](conversations.md).
