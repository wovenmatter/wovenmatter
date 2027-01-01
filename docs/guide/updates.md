# Updates

**Settings → Updates** shows the Woven Matter release each of your machines
runs and the harnesses installed on each, and updates them. The first row of
**Settings → General** shows this Mac's version; click it to open the page.
While an update is available, an update button also appears at the bottom of
the sidebar, after the browser button, and opens the page.

Opening Updates checks the app release and each online machine’s harnesses.
Reopening the page within 30 seconds can reuse a successful harness check.
**Check for updates** always asks again. **Up to date** means the installed
version was compared with a published release. If a version is unavailable,
the row says **Couldn’t check**. You can still update the other harnesses.

## What the page shows

- **This Mac**: its Woven Matter version and **Check for updates**, which looks
  up the newest release and each harness's newest version. When a newer
  release is out, **Update this Mac** updates Woven Matter on this Mac and
  restarts it, and its server with it.
- **Update everything**, **Update just Woven Matter** and **Update just the
  harnesses**, for all your online machines at once. Each button waits for
  the checks it covers to finish.
- **Your machines**: each machine, this Mac first. Open one to update everything
  on it, just Woven Matter (the Woven server on a Linux machine), or a single
  harness. A machine that is offline shows the last version it reported.

## How machines are updated

- **This Mac** updates itself with the release you install from the window
  that opens.
- **A Linux machine** gets the server release this Mac carries. When a newer
  release is out, update this Mac first; then update the Linux machine.
- **Another Mac** is updated from here too. Woven Matter opens there if it is
  closed, downloads the newest release, installs it and relaunches, with
  nothing to click on that Mac. A Mac whose release can't be updated this way
  says so; update it on that Mac once, and from then on it can be.
- **Harnesses** are updated on each online machine, with what installed them
  there: the harness's own updater, Homebrew or npm. Woven Matter updates only
  the copy your chats use, and stays on the channel it follows, such as
  Claude Code's stable channel.

A machine whose Woven Matter is of an earlier release may have to be updated
first. Its harnesses say so, and can then be installed and updated from here.

If Woven Matter can't tell what installed a harness, or another tool such as
mise manages it, it leaves the harness alone. Its row says how to update it, here
and under **Software** on the harness's page in **Settings → Agents**. **Update
by hand** means a newer release is known to be out. If you reinstall a harness
another way or change its channel, check for updates again before updating it.

Machines on different releases stay online to each other. When a release
changes the library they can't sync until they match, so update them all.
Elsewhere in Settings, **Can't sync right now** opens this page.

[Channels](channels.md), Pi Durable and what connects Codex and Claude Code to
Woven Matter come with it and update with it. The harnesses themselves are your
own installations and update separately.

## Before you update

Finish active chats before updating a harness they use. While one is working,
Woven Matter doesn't start the update and says so. Pi Durable and channels
count too when they use your Claude subscription, and so does a harness running
in Terminal, except a Codex installed with its own installer. A harness that
itself runs on Node is left alone while Woven Matter can't tell what another
Node program is; the message names that program. Messages sent during an update wait for it to end. Don't start the
harness in Terminal until the update has finished.
Updating Woven Matter on a machine restarts its server, which stops the work running there.

Next: [Troubleshooting](troubleshooting.md).
