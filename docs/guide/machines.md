# Your machines

Woven Matter runs on your Macs and Linux machines. Each one runs its own Woven
server and keeps a full copy of your library: chats, notes, apps,
schedules and settings. Every Mac and Linux machine on your Tailscale network
that runs the server is one of your machines. Tailscale decides who may
connect, and a machine shared in from someone else's tailnet is refused.

## How machines join

A machine joins by itself. Each server looks for the others on your tailnet
and starts syncing with every one that answers. Changes made while a machine
is offline sync when it is back.

The sidebar lists your projects once, across every machine. **New project**
asks which device to put it on, then makes a new directory there or links one you
have. A project can have a folder on more than one device; its page lists
them, and one is the default. A new chat in a project runs on the default
device when it is online, otherwise on another of the project's devices.
Choose another device beside the project in the composer.

**Settings → Devices** lists your other machines under **Other devices**
with their status. A machine that is switched off, or whose Tailscale is
disconnected, shows **Offline** within about half a minute and stays listed.
It shows online again within about 15 seconds of being back on your tailnet.

## Add another Mac

Install Woven Matter on the other Mac and open it. Both Macs need Tailscale
connected to the same tailnet. The Mac joins your machines on its own.

## Add a Linux machine

Woven Matter installs the server on a Linux machine over SSH. You need:

- an x86_64 or arm64 Linux machine with systemd, on your tailnet
- SSH access to it from this Mac with your own SSH setup; Woven Matter does
  not store SSH keys or ask for passwords

Then:

1. Open **Settings → Devices** and choose **Add device**.
2. Under **Tailnet machines**, choose the machine, or type its Tailscale name
   in **Tailscale machine**. Enter a **Remote username** if it differs from
   your SSH configuration.
3. Choose **Inspect machine**.
4. Read the access note, select **I understand Woven Matter's access to the
   machine**, and choose **Add device**.

The Mac copies the server over SSH. Linux downloads Node from nodejs.org and
Chrome Headless Shell from Playwright’s CDN as needed and verifies both
checksums. It needs `curl` or `wget`, `tar`, `gzip` and `sha256sum`.

The installer enables lingering so the `woven-server` systemd user service
keeps running after logout, even with your Macs off. Agents and channels
run with the SSH account’s full permissions. Once the server connects,
Woven Matter offers to set up its harnesses.

## Open Woven Matter in a browser

With the server running, open a terminal on your Linux desktop and run

```sh
~/.local/share/woven-server/release/woven-server --web
```

On a Mac with the app in Applications, run

```sh
"/Applications/Woven Matter.app/Contents/MacOS/Woven Matter" --web
```

Open the entire link it prints in a browser on that computer. Keep the
terminal open while you use the interface. The link gives access to your
library and lets you run agents as your user. Keep it private. The browser
removes the key from the address bar and keeps it in the tab so you can
reload. To open another tab, use the original link.

Press **Ctrl+C** in the terminal to close browser access and invalidate
the link. Your server and agents keep running. The command chooses a free
port each time. Add `--port 47339` to use the same browser address and keep
your theme and sidebar preferences there.

### From another computer

You can use any of your updated machines as the starting point. Choose
the machine for a chat in the composer. For a Linux machine without a
desktop, run this from the computer with your browser, replacing
`my-linux-machine` with the SSH host you use for that machine.

```sh
ssh -t -o ExitOnForwardFailure=yes -L 127.0.0.1:47339:127.0.0.1:47339 my-linux-machine \
  '~/.local/share/woven-server/release/woven-server --web --port 47339'
```

Use the printed link as it is, including `127.0.0.1`. If the port is busy,
choose another unused port in all three places. Keep the listener private
to your computer. Do not expose it through a public proxy.

### Which features are available

Use the browser for chats, Inbox, projects, channels and threads, notes,
apps, Library, scheduled tasks, databases, Usage and agent preferences.
Use the Mac app for installing and signing in to agents, entering secrets,
managing servers, the built-in browser and Mac features such as dictation
and Computer Use. Apps and visual replies run in isolation and must include
the resources they need.

The launcher and every machine you open live need a release that includes
the browser interface. Use **Update server** on a Mac to update an existing
Linux machine. After an update, stop the old web command and run it again.

## Manage a machine

Open a machine in **Settings → Devices** to see its status and agents.
**Set up harnesses** installs or signs in to harnesses on it. Its **Manage**
menu has:

- **Start**, **Stop** and **Restart** for its server. Only a Linux machine's
  stopped server can be started from here; a Mac starts its own.
- **Update server**, for a Linux machine: replaces its server with the
  release this Mac carries. Its data stays.
- **Logs**: the server's recent log.
- **Remove…**: removes the machine, its chats and its folders from every
  machine. On a Linux machine it first stops and uninstalls the server there.
  This cannot be undone. There is no way to hide a machine without removing
  it.

## Chats on another machine

A remote chat streams from its machine. If it goes offline, read the saved
messages or [move the chat](conversations.md) to continue elsewhere. The
original machine’s files stay there.

## Keep versions level

Machines on different Woven Matter releases still show online to each other,
and most releases keep syncing. When a release changes the library, the
machines say **Can't sync right now** until the one behind is updated; in
Settings that line opens Settings → Updates, which lists the release each
machine runs. See [Updates](updates.md).

Next: [Channels](channels.md) or [Updates](updates.md).
