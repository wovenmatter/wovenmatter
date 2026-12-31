# Projects and storage

A project is one name in the sidebar with a folder on each of its devices. A
folder is a directory on one device. Chats in a project run on one of its
devices, in its folder there. Conversations, notes and apps are kept in your
library; project files stay in the folders' directories.

## Create a project

In the sidebar, choose **New project**, then the device for its first folder.
That device must be online. An iPhone or iPad can be the first device or
join later through **Devices… → Add device…**. Keep Woven Matter open
on it while connecting. The app manages its project folders automatically.

On a Mac or Linux machine you can choose where to keep the files.

- **Create New** makes an empty directory with the project's name in
  `~/Woven Matter` on that machine. A number is added when the name is taken.
  `Channels` is kept for channels' folders.
- **Link Existing** uses a directory that is already on that machine. Its
  files and project instructions are kept as they are. For another machine,
  you browse its directories through its own server.

New folders get no preset files, `AGENTS.md` or `CLAUDE.md`.

## A project on several devices

Click the devices under the count on a project's page, or choose **Devices…**
on its right-click menu, to see each device with its folder there.

- **Add device…** links a folder on another device: a new directory or one you
  have. Linking a directory that is already a folder in another project brings
  that project in, with its devices, chats, notes and apps.
- **Make default** picks the device new chats start on. While it is offline,
  they start on another online device of the project.
- **Change folder…** gives a device a new folder for new chats. Chats in the
  earlier folder stay in the project.
- **Unlink** takes a device out. Its folders become a project of their own,
  with the same name and their chats.

Rename, pin, reorder and remove apply to the project on every device.

**Rename** changes the project's name in Woven Matter, not its directories.
**Remove project…** offers **Remove project only** or, for directories Woven
Matter made, **Delete project and directories**. A directory you linked is
never deleted. Its chats, notes and apps stay, under **All projects**.

## Chats without a project

A chat started without a project gets its own empty working directory in the
server's data folder on its device. Use the composer's project and
device menus to change where you work, even after the first message.

Project files don't sync. [Moving a chat](conversations.md) can carry Git
changes between two online computers. Copy other files separately.

## Where your work lives

| Location | What it holds |
| --- | --- |
| A folder's directory | Project files and your project instructions |
| The Woven server's data folder on each machine | That machine's copy of your library, and working directories for chats without a project |
| Each harness's own storage | Its sign-ins, configuration and native session history |

Data an app is linked to stays wherever the agent keeps it on its machine; see
[Live data](notes-and-data.md#live-data).

Woven Matter adds a short instruction block about its tools to the sessions it
starts. It does not change your project instruction files or your own global
instructions.

Back up project files on each machine yourself; the library syncs your chats
and notes, not project files.

Next: [Conversations](conversations.md).
