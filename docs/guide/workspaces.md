# Workspaces and storage

A workspace is one name in the sidebar with a folder on each of its devices. A
folder is a directory on one device. Chats in a workspace run on one of its
devices, in its folder there. Conversations, notes and apps are kept in your
library; project files stay in the folders' directories.

## Create a workspace

In the sidebar, choose **New workspace**, then the device for its first folder.
That device must be online.

- **Create New** makes an empty directory with the workspace's name in
  `~/Woven Matter` on that machine. A number is added when the name is taken.
- **Link Existing** uses a directory that is already on that machine. Its
  files and project instructions are kept as they are. For another machine,
  you browse its directories through its own server.

New folders get no preset files, `AGENTS.md` or `CLAUDE.md`.

## A workspace on several devices

Click the devices under the count on a workspace's page, or choose **Devices…**
on its right-click menu, to see each device with its folder there.

- **Add device…** links a folder on another device: a new directory or one you
  have. Linking a directory that is already a folder in another workspace brings
  that workspace in, with its devices, chats, notes and apps.
- **Make default** picks the device new chats start on. While it is offline,
  they start on another online device of the workspace.
- **Change folder…** gives a device a new folder for new chats. Chats in the
  earlier folder stay in the workspace.
- **Unlink** takes a device out. Its folders become a workspace of their own,
  with the same name and their chats.

Rename, pin, reorder and remove apply to the workspace on every device.

**Rename** changes the workspace's name in Woven Matter, not its directories.
**Remove workspace…** offers **Remove workspace only** or, for directories Woven
Matter made, **Delete workspace and directories**. A directory you linked is
never deleted. Its chats, notes and apps stay, under **All workspaces**.

## Chats without a workspace

A chat started without a workspace gets its own empty working directory in the
server's data folder on its device. Before the first message, the composer's
workspace and device selectors can still move the chat. After the first message
the workspace, device and working directory are fixed; start a new chat to work
somewhere else.

Project files do not sync between machines. Copy them yourself when you move
work from one machine to another.

## Where your work lives

| Location | What it holds |
| --- | --- |
| A folder's directory | Project files and your project instructions |
| The Woven server's data folder on each machine | That machine's copy of your library, its databases, and working directories for chats without a workspace |
| Each harness's own storage | Its sign-ins, configuration and native session history |

Each database is its own SQLite file owned by one machine; see
[Notes and data](notes-and-data.md).

Woven Matter adds a short instruction block about its tools to the sessions it
starts. It does not change your project instruction files or your own global
instructions.

Back up project files on each machine yourself; the library syncs your chats
and notes, not project files.

Next: [Conversations](conversations.md).
