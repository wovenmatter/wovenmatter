# Notes and data

Notes and apps live in your library beside your chats. Any machine can edit
them at any time, online or not, and the changes sync. You can write them
without an agent, or open one beside a chat and work on it together.

## Notes

Choose **New note** at the top of the sidebar, or open a project, choose
**Notes**, then **New**. A note is rich writing: headings, lists, tables and links. A project's
**Notes** list, beside its **Chats** and **Apps**, shows the notes filed in it.

## Apps

An app is a live HTML document, such as a dashboard or calculator. It keeps what
you type into its controls, and it can show and change [live data](#live-data). Open **Apps**
in a project or **All projects**, choose **New**, then describe the app in chat.

Each chat has its own tabs for notes, apps, browser pages and document previews.
Switch chats to see a different set. Switch back to pick up where you left off.
An agent can keep working in its chat’s browser tabs while you’re away. A new
note or app it creates opens in that chat, even if you have switched to another.
A note or app you open yourself stays with the chat or draft you opened it in.
Closing a tab keeps the saved item.

Agents work with notes and apps through the Woven tools: they can find, read,
create and edit both. You see their changes in the editor.

## Find

Press **⌘F** in a note to find text in it. Every match is highlighted and the
count shows which one you are on. Press **Return** or **⌘G** for the next match
and **Shift-Return** or **Shift-⌘G** for the previous one. **Esc** closes Find
and leaves the match selected.

## Version history

Choose **Version history** in the toolbar to preview an earlier version and
**Restore version**. If two machines edited the same item while apart, the
newer edit becomes current and the other is kept in its version history.

## Library

Open **Library** in the Mac sidebar. Switch between **Vault** for things
you save and **History** for things exchanged in chats. Each has its own
search. Find notes and apps under their project or **All projects**.

### Vault

Drop screenshots, files or links into Vault. You can also paste a link and
choose **Save**, select files with the paperclip, or use **Save to Woven
Matter** in the Share menu. Vault keeps a copy of each file up to 25 MiB.
For links it saves the address, title and note. Opening a link loads the
live page.

Click an item to view it inside Vault. The back arrow or **⌘[** returns
to your results. The chat icon on the row or the item page opens an
editable draft with the file attached or the link in the message.

### History

History includes links, images and files from every machine's chats and
your channel chats.

- A link is a web address written in a message, including the sources an agent
  cites. Addresses in code, paths and addresses on the machine itself
  (`localhost`) are left out.
- An image or file is one attached to a message.

Search, and narrow the stream with the menus under it: **Sender** (Sent by me,
Sent to me), **Project** (one or more projects, No project, or Channels), **Agent type** (Channels for your channels'
chats), **Type** (Links, Images, Files) and **Time span**. The menus combine, and
**Clear filters** resets them. Sort with **Newest first** or **Oldest first**.
The stream shows 25 items at a time; move between pages with the arrows under
it.

Click a link to open it in your browser. Click an image or file to preview it,
or choose **Download** to save a copy; one from another machine is fetched for
you. **Show in conversation** opens the chat or channel chat it came
from at its message.

## Preview documents

Click a file to open a read-only preview beside the chat. This works for files
you send, files an agent hands back, and images and files in History. The preview uses macOS
Quick Look. Use **Reveal in Finder** or open the file in its own app to edit it.

## Browse beside your work

The browser opens in the pane beside the chat; the tab-strip plus opens another
tab. Its menu offers **Find in Page…** and **Clear Browser Data…**. Agents use
this same browser through the browser tool, so you can watch what they do.
Agents on your other machines and your channels use it too: they get the window on
the Mac you sent your message from, or else the Mac you used most recently
with Woven Matter open. When an agent starts a dev server, it opens it here.
A tab an agent opens, or a link you click in a chat or channel, reaches
`localhost` on the machine that chat or channel runs on, so a dev server on
another machine opens as if it ran here. The browser runs on this Mac. Open
**Localhost on** in the browser menu to see or change which machine this tab
reaches for localhost.

Right-click a link to open it in a background tab, copy its address or save it.
Right-click an image to copy the image itself or its address. If the image
is also a link, the menu offers both sets of actions. Select text on a page
and right-click to search Google for it in a new tab.

PDFs open in the tab. Use the viewer toolbar to change pages, zoom or rotate
the document. If the site sends a PDF as an attachment, you choose where to
save it.

Permanently deleting a chat closes its live pages but keeps the tab addresses.
To move one of these or an older unassigned tab into another chat, hide the
tabs, then right-click **Show tabs** or **Open browser**. You can also close a
previous tab there.

Outside agents with browser access share their own tabs, separate from your
chats. Choose **Outside agents’ browser** in the same menu or use the globe
in the tab strip to see them.

Each chat’s browser tabs are the same on every Mac. A tab opened on another Mac, by
you or an agent, shows in the tab strip here too; choose it and it opens here
at the address it was on, and an agent can keep working in it from this Mac.
Closing a tab closes it on every Mac.

Sign-ins are shared too: sign in to a site on one Mac and you are signed in on
every Mac, and so are the agents that use the browser. Signing out spreads the
same way. Sign-ins to `localhost` dev servers are not shared. Turn
this off with **Sync browser sign-ins** in Settings → Browser.
**Clear Browser Data…** signs you out of every site.

### Background browsers

In **Settings → Browser**, enable each machine where agents can browse
without an open Mac window. Channels also need individual permission. With
sign-in sync on, enabled Linux machines receive encrypted copies of your
cookies. Trust every program running as your Linux user with those sign-ins.
An offline machine receives changes when it reconnects.

An unattended agent can open a page on its own machine. Choose **Live
browsers** beside the tab-strip plus, then choose the machine and page.
**Take control** pauses the agent's browser actions while you interact with
the page. **Release control** lets it continue where you left off. These
pages close after thirty minutes idle or when their server stops.

## Live data

An app can show data an agent collects, such as saved posts or a research
list, and change it. Ask an agent on the machine where the data should
live, for example: "Collect my saved posts in a database, and make an app where
I can filter them and set a status." It chooses how to keep the data (SQLite,
Postgres, plain files, an online service), writes a small script that reads and
saves it, and links the app to that script.

- An open app updates by itself within a few seconds of a change. A scheduled
  agent only has to add data.
- The app works on every device, and saves go to the machine that has the
  data. The data is never copied into your library, so it can be as large
  as its storage allows.
- The line above the app says whether it is live. While that machine is offline,
  the app shows what it last showed on this device and since when. What you
  never opened here has no data yet, and saving fails until the machine is back.
- Other agents, on any machine, can read and change the same data through the app.
- An agent whose permissions ask you first asks before it links a script,
  because the script then runs whenever the app needs it.

Woven Matter doesn't back this data up. Ask the agent to schedule a backup.

Next: [Scheduled work and usage](schedules-and-usage.md).
