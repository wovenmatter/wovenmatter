# Chat and note menus

## Chats

Right-click a chat in the sidebar:

- **Pin / Unpin** syncs across machines. **Rename** requires a nonempty name.
- Choose **Export messages** or **Export full run** to save a copy.
- **Move to** lists projects and **No project**, each with its devices.
  Online moves can carry Git changes and ask before cloning. If the owner
  is offline, only the synced chat moves. The composer offers the same moves.
- **Move to Trash** archives the session on its owning machine and closes it in
  any open chat panel. It is disabled while the chat is running.

## Channels and threads

Right-click a channel or thread, in the Channels list, Recents or the Inbox, and choose
**Export messages**. It saves the whole main chat or thread in the same form,
from the synced copy while the channel's machine is offline, which can miss the
newest messages. A message from a session or another channel is under its
name, one from a timer under "Timer", and a session's report is one line.
Attached files are listed, not included. There is no full run, because channels
don't show thinking or tool calls.

## Notes and apps

Right-click one in the sidebar:

- **Pin / Unpin**, **Rename** and **Move to project** (a project, or **None**),
  on a project's page and, for a note, in Recents.
- **Export note** saves a note as Markdown; **Export app** saves an app as its
  HTML.
- **Export document** saves the complete document as JSON.
- **Move to Trash** marks it trashed and closes its tab.

The actions are disabled while one is already running for that item. These
documents live in the library, so this Mac's server writes every change.

## Trash

In **Trash**, choose **Restore** beside a chat, note or app.
