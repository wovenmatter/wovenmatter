# Woven Matter

Woven Matter is one place for all of your coding agents. Run Pi Durable,
Codex, Claude Code, Grok Build, and OpenCode side by side in a single Mac app.

Run agents and channels on any Mac or Linux machine on your Tailscale
network (tailnet). Manage them from your Mac. They share one synced library
without a Woven Matter account or hosted service.

[Download for Mac](https://github.com/wovenmatter/wovenmatter/releases/latest) ·
[Getting started](docs/guide/getting-started.md) ·
[Documentation](docs/README.md)

## What you can do

- **Run every harness from your Mac.** Pi Durable is built in. Codex, Claude
  Code, Grok Build, and OpenCode use the installations and provider accounts
  you already have, or Settings installs them. Run as many sessions at once as you like,
  across harnesses, and choose the model for each one.
- **Run channels.** Channels are long-running agents, each with one continuous
  conversation you can start threads from, its own memory, and its own folder.
  Hand them ongoing work: watching a project or keeping track of something.
  Choose a Mac or Linux machine for each channel and move it later with its
  folder and chats. Channels can message each other across machines.
- **Connect your machines.** Open remote sessions just like local ones.
  The [iPhone and iPad beta](ios/README.md) connects to your machines and
  runs Pi Durable on the device, even without a Mac.
- **Keep one library everywhere.** Every machine keeps a full copy of your
  conversations, notes, scheduled tasks, and files, and syncs it with the others.
  On Mac, **Library → History** collects the files, links, and photos
  exchanged in your conversations.
- **Save links and files to Vault.** Open **Library → Vault**. Drop screenshots,
  documents and links, paste a link, or choose files with the paperclip. You can also
  choose **Save to Woven Matter** in the Share menu on Mac, iPhone or iPad.
  If it’s hidden on Mac, open **Share → Edit Extensions** in Finder and turn it on.
  Vault keeps a copy of each file up to 25 MiB. Search by file name, type,
  site, address, title or note. On Mac, click an item to view it inside Vault.
  The back arrow returns to the same results. **Ask agent** opens a draft
  with the link or attachment. Agents with Vault enabled can find and read
  your saves from a chat.
- **Use Woven MCP.** Choose which tools agents can use to manage sessions,
  edit notes, search history and Library, schedule work, query databases
  and browse the web.
- **Keep your work beside the chat.** Open notes, apps, browser tabs, and
  document previews next to a conversation and work on them with the agent.
  Agents build apps on your live data. Notes keep a version history you can
  restore from.
- **Give agents a browser and your desktop.** Browser Use drives a built-in
  Chromium browser. Computer Use operates Mac apps after you grant access in
  Settings.
- **Schedule work.** Create scheduled tasks and let agents set timers and
  follow-ups in their own conversations.
- **See what you use.** Usage shows tokens and estimated cost across harnesses
  and machines, plus each provider account's current limits.
  [Usage → Resources](docs/guide/schedules-and-usage.md#resources) shows live CPU,
  memory, storage and thermal readings across your devices.
- **Talk instead of type.** Dictation uses Apple's on-device speech
  recognition, so your voice stays on your Mac.

## Requirements

- **Mac app:** an Apple silicon Mac with macOS 26 or later. The app updates
  itself.
- **Linux machines (optional):** x86_64 or arm64 machines on your tailnet with
  systemd that this Mac can reach over SSH. The Mac app installs Woven Matter
  on them.
- **Tailscale** to connect machines and mobile devices. A single Mac works
  on its own.
- **Provider access** for the harnesses you use: a subscription account or an
  API key.

## How it fits together

| Machine | Role |
| --- | --- |
| Mac | The full interface. A background server holds a library copy, runs agents, serves Woven MCP, and runs the channels you choose this Mac for. Closing the window leaves that server running. |
| Linux machine | Headless. One Woven server runs agents, your channels, or both, along with a library copy and Woven MCP. The Mac app installs and updates it over SSH. |

You can have as many Macs and Linux machines as you want, and they all work in
parallel. Every machine keeps a complete library: any of them can be offline, and
the rest keep working.

### Your tailnet is the boundary

- Every Mac and Linux machine on your own tailnet that runs Woven Matter is one
  of your machines. It joins by itself: there is nothing to pair or approve.
- A machine accepts a connection only from a machine of your tailnet. A machine
  shared in from someone else's tailnet is refused.
- **Add device** lists the Linux machines on your tailnet that don't run
  Woven Matter yet and installs it on them over SSH. **Remove** takes a
  machine out of every library and, on Linux, uninstalls Woven Matter there.

### Library

- Every machine keeps a full copy of the library in SQLite: notes, apps,
  conversations, schedules, settings, and files.
- Sync runs between every online machine, and a machine catches up when it comes
  back online. When two machines edit the same note or app apart, the newer
  edit wins and the other is kept in its version history.
- Different releases can sync while their libraries are compatible. If sync
  pauses, check **Settings → Updates** for the machine that needs updating.

### Sessions across machines

- A session runs on one machine at a time. It opens in the same
  conversation view as a local one, and while it is open its live reply and
  your messages go straight to that machine.
- Read saved messages offline or [move the chat](docs/guide/conversations.md)
  to continue elsewhere. Files stay behind if the original machine is offline.
- Through Woven MCP, an agent on any machine can start, message, and check on
  sessions on any other machine. The request goes straight to that machine.

### Channels

- Each channel lives on one machine, chosen when you make it and changed with
  **Move to**. A Node runtime on each machine with channels runs their agent
  loops on Pi Durable.
- A channel's tools run directly on its machine, as you, in the channel's own
  folder, the way a session's do. Nothing isolates a channel from the rest of
  the machine.
- Channel chats are saved to the library, so you can read them
  when a channel's machine is away. Profiles and settings are shared by every
  machine.

## Documentation

- [User guides and references](docs/README.md)
- [Architecture](docs/ARCHITECTURE.md): the library, the background server, the app, and the rules they keep

## Security, license, and trademarks

If you have a security issue, email
[security@wovenmatter.com](mailto:security@wovenmatter.com). Woven Matter is
[MIT licensed](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md)
and [trademarks](TRADEMARKS.md). To work on Woven Matter itself, see
[Contributing](CONTRIBUTING.md).
