# Architecture

Woven Matter is three parts that are built and maintained separately.

- **The Woven Matter library**: one SQLite database on each machine and each
  device, and the sync that keeps their copies level.
- **The Woven Matter background server**: one process on each Mac and Linux
  machine. It owns everything that runs on that machine and is the only thing
  that touches that machine's library. Its portable core also runs inside the
  iPhone and iPad app.
- **The Woven Matter UI**: a thin client. It draws what servers tell it and
  sends what the person does. It holds no database and runs no agents.

A Mac has the server, the library and the UI. A Linux machine has the server
and the library. An iPhone or iPad has the UI, the library and the server's
core, run in the app and listening on nothing. It runs chats with Pi Durable.

Tailscale is the security boundary. Every machine on the person's own tailnet
that runs the server is one of their Woven machines.

## Rules

These hold everywhere. A change that breaks one is wrong even if it works.

1. The UI never opens SQLite and never imports the library. It asks a server;
   on a device, the server's core in the app.
2. Each library has exactly one writer, on one serial write lane: a machine's
   server, or on a device the server's core in the app. Nothing else is given
   the file.
3. No SQL triggers. Whatever a write must also do, the writer does in the same
   transaction, in code.
4. One sync mechanism for every synced table. No per-feature channel.
5. A session has one owning machine at a time. Only a move the person makes
   or agrees to changes it, through a handover between the two servers, or,
   while the owner is not reachable, by the server of the machine the person
   moves it to taking it over; nothing else ever moves a session.
6. A transcript is stored once in the library. Each runtime keeps its own
   native log; the library's copy is for reading when the owner is away.
7. The database is not in the live path. A server streams to the UI directly
   and saves finished items as it goes.
8. No signing, pairing, approval or bearer tokens between machines. Tailscale
   decides who may connect.
9. No version numbers on anything inside the codebase: not on schemas,
   protocols, routes, tables, files, capabilities or features. Only the app
   has a version.
10. No code for old data, old releases or old behaviour, and nothing to stay
    compatible with. The three exceptions are the conversions of folders from
    before projects into projects, of pages and sheets into notes, and of what
    earlier releases saved under the channels' earlier name, all described
    below.
11. One definition of each thing: one wire protocol, one tool catalog, one
    schema, one scheduler, one adapter interface.
12. Woven Matter's own software comes only with Woven Matter: the Pi Durable SDK,
    the ACP adapters and every other package Node runs are the ones locked,
    audited and shipped with the release, and an installed machine never installs or
    updates a package. The harness CLIs are the person's own: none ships, and
    only the person asks for one to be installed, with its vendor's installer,
    or updated, with whatever owns it.

## Layout

| Path | What it is | May depend on |
| --- | --- | --- |
| `protocol/` | The wire types every client and server speaks. Swift. | nothing |
| `library/` | Schema, the writer, reads, sync. Swift, Mac, Linux and iOS. | `protocol/` |
| `server/` | The background server. Swift. Its core (`WovenServerCore`: connections, the routes over the library, sessions behind the runtime interface) builds for Mac, Linux and iOS; the rest (`WovenServerKit`) for Mac and Linux. | `library/`, `protocol/` |
| `app/` | The Mac UI, and the entry point that starts the server from the signed app. | `protocol/`; `server/` only at that entry point |
| `default-agent/` | Pi Durable, run by the server as a Node child process. | |
| `channels/` | The channel runtime, run by the server as a Node child process. | |
| `adapters/` | The locked ACP adapters for Codex and Claude Code, run by the server as Node child processes. | |
| `harnesses/` | The harness catalog and what wraps the CLIs. | |
| `ios/` | The iPhone and iPad app: the UI, and the host that runs the server's core and Pi Durable in the app. | `protocol/`; `library/` and the server's core only in that host |

The build enforces the dependency column. View code cannot reach the library
because nothing it can import exposes it; on a device only the in-app host
(`ios/Sources/WovenDevice/`) imports the library and the core.

Node runs Pi Durable, channels and the ACP adapters. It ships without npm.
The server is Swift.

## Machines

A machine is a Mac or Linux computer on the person's tailnet, with or without
the server. It has a permanent identifier, created on first start, and a name
that starts as its tailnet name and can be renamed; the name syncs.

The words for these things are fixed, in the code and in everything a person
or an agent reads. A **machine** is the computer itself. A **device** is a
machine as the person works with it: what a project has a folder on and what a
chat runs on. A **project** is one name in the sidebar, with a folder on each
of its devices, and **No project** leaves a chat unassigned. A **folder** is a
directory on one device, in one project. The **library** is the synced
database. iPhones and iPads are **Apple devices**, never called machines; in
the code each is a row of `machines` whose platform is a device's
(`platform.isDevice`). A channel's own directory, on the machine it runs on, is
its **folder** too.

- **Joining is automatic.** A server looks at the tailnet's machine list, tries
  the Woven port on each, and treats those that answer as Woven machines.
- **Add device** lists Linux machines on the tailnet without a server and
  installs and starts one over SSH. The SSH host and user given at install
  are passed to the new server, which keeps them on its own machine row from
  its first start, so any Mac reaches it later exactly as the person's SSH
  settings say. A machine with none recorded is reached by its tailnet
  name, and an update records it. Before each later command over SSH, the
  machine reached must hold that machine's identifier, or nothing runs.
- **Remove** deletes the machine, its sessions and its folders from every
  library. A Linux machine's server is stopped and uninstalled over SSH first;
  a Mac's server stops itself when the removal reaches it. There is no way to
  hide a machine. A machine that is only switched off stays listed as offline.
- A server accepts a connection only when Tailscale reports the caller as a
  machine of this tailnet, and asks before upgrading it to a WebSocket. A
  machine shared in from another tailnet is refused. Tailscale is asked anew
  for every caller: no answer is kept, and none that was asked for before the
  caller arrived lets it in. While Tailscale does not answer, nobody is let in.
- Both the tailnet socket and the local socket upgrade only the handshake a
  Woven client makes: a `GET` with `Connection: upgrade` to just `websocket`,
  version 13 with one valid key, no body and no `Origin`. Anything else is
  answered `403 Forbidden` (malformed HTTP gets `400`) and closed. A
  connection not upgraded within ten seconds, Tailscale's answer included, or
  that sends more than 1 MiB before it is, is closed. One tailnet address may
  have at most 16 handshakes unfinished, counting a Tailscale lookup until it
  ends; a further connection from it is closed at once. A browser names the page's `Origin` when a page opens a
  WebSocket, so a web page is refused; otherwise a page open on one of the
  person's machines would pass the tailnet check as that machine.

On Linux the server is a systemd user unit, `woven-server`, installed over SSH
with everything under `~/.local/share/woven-server`. The Mac sends the static
`woven-server` for that machine's architecture with its own copy of Pi Durable,
the channel runtime, the ACP adapters and the harness files in one archive. The Mac bundles only its own
Chromium. Linux downloads Node from nodejs.org and Chrome Headless Shell
for its architecture from Playwright's CDN. It verifies both SHA-256 hashes
against the Mac's records and downloads each again only when its version
changes. Each release carries its own Node, in `release/node`: only Node itself
from that archive, never its npm. The service's search path is the account's own
and then `release/commands`, which holds Node and nothing else of Woven's.
Earlier releases kept Node with its npm in `node/`. An install reads that folder
only to link the commands someone installed there into `release/commands`, without
any Node or package manager. It changes and removes nothing in it. Updating such a command later, which the
person asks for, uses the account's own npm and Node, never those in such a folder,
whichever instance's it is or whatever links there; without an npm the person is told how to. Linux needs `tar`, `gzip`, `sha256sum` and `curl` or `wget`.
The installer turns on
lingering for the account, so the server keeps running after the person logs
out. A development instance appends its instance name to
the unit name. It stays off the tailnet unless it is given a port of its own
(for example 47338); it then listens on that port, finds only servers on that
port, and installs servers that use it.

## Devices

A device is a row of `machines`, so what it owns hangs off that row like a
machine's. It has no server and no public key, and it listens on
nothing. To everything that needs a server behind a machine (the machine list,
sealed secrets, a channel's machine, updates, installs) a device is not there;
`devices.list` lists the devices and Remove removes one as it removes a
machine.

- **Connecting.** In Settings → Devices → iOS a Mac shows a QR code and a
  connection link for the TestFlight beta. They carry the same short code,
  which can also be entered directly. It encodes only that Mac's tailnet
  address and port. Tailscale still decides who may connect.
  The code is six characters, four more for a port other than 47337,
  with check bits that catch a typo. A person can also enter a machine's
  Tailscale IPv4 address or MagicDNS name and optional port. The device
  resolves a name once through the system resolver, accepts only a numeric
  address in the Tailscale IPv4 range (100.64/10) and uses the same connection path as a QR code.
- **Addresses.** From any server it reaches, a device learns every machine's
  address (`machines.list`) and remembers them on the device, so it works with
  whichever machines are online, the first Mac or not. Its UI follows the
  machine list as a Mac's does (`machines.subscribe`): the core lists each
  machine at the address the device remembers for it, online while the device
  is linked to it, and sends the list again whenever a link starts or ends or
  an address is learned. The UI and sync connections on iOS both require a
  live tunnel interface with its own tailnet IPv4 address and bind to that
  interface and address. A link or QR code requires confirmation. A different
  server at a remembered address requires an explicit new connection.
- **Sync.** Everything happens over connections the device opens to servers. It
  pulls with `sync.pull` as a server does, and hands its own rows over the same
  connection with `sync.push`, after the cursor the server keeps for it
  (`sync.cursor`). The device compares keys before downloading (`sync.index`)
  and uploading (`sync.offer`). Keys include the stamp, deletion and merged
  history. A server acknowledges a complete match or requests the missing
  rows. Files travel separately in parts. Update all machines to a release
  with device support before connecting. Among those releases, only matching
  library shapes sync. A different shape stays linked and shows online,
  unable to sync until the one behind is updated.
- **The core in the app.** The device runs the server's core, the same code a
  machine's server is built on, listening on nothing. Its UI connects to it
  over an in-memory connection exactly as the Mac UI connects to its own
  server, and to other machines over WebSocket. The core hosts the device's
  sessions and is the only writer of its library.
- **Chats.** An iPhone or iPad can be the first, additional or default
  device of a project. Its core creates a managed directory in the app
  container. The device runs Pi Durable through the one adapter interface
  with the Pi Durable SDK in the app and
  the device's own provider sign-ins from its Keychain and the shared
  tailnet model servers, and saves each
  finished item once, as on a machine. Its model menu follows the device's
  current composer list, in the order set in Settings. Editing the list
  leaves an open chat's active model and thinking level alone.
  It is named from the first line of its
  first message, with no model asked. It is not given the session tools by
  default, since a device reaches only its own sessions.
- **Connected devices.** After matching the remembered server and completing
  the first pull and push, a device accepts requests on the connection it
  opened and announces readiness with `devices.ready`. Requests and replies
  in each direction have separate identifiers. The server lists these links
  separately from machines. A local Mac UI can ask the connected device to
  make or remove managed folders, start or move a chat, send or interrupt
  a turn, continue a chat, set a goal, read the open chat’s status or report
  its resource use.
  The Mac shows finished items from its library as they sync. Leaving the
  foreground closes the connections.
  Other requests such as provider settings are unavailable on this link.
- **Usage.** The in-app Pi Durable keeps its conversations as a machine's
  does, in `pi-durable/pi-durable.sqlite` in the device's data folder, through
  the SDK's own SQLite storage over the device's SQLite. The core counts it
  as a machine's server counts its store, under the device, and the Usage
  page counts it under Pi Durable.
- **What a device asks a machine for.** Schedules sync like any other table,
  so the core lists every machine's tasks from the device's library
  (`ListSchedules` is a core route), with no last-run state of its own, since
  a device runs no schedules. Last runs come from each connected machine, and
  a task is saved and deleted on the machine that owns it. A device runs no
  data scripts: its core sends an app's request to the machine the app is
  linked to (see App data). The price list for API estimates is read from an online
  machine. While Usage → Limits is open, the UI asks each connected machine
  for its live limits. Only that machine's server reads its own sign-ins.
  The device's core neither reads nor stores provider limits.
- **Channels.** A device runs no channels. Its UI lists them from the device's
  library (`channels.saved`) and follows and calls each on the server of the
  machine it runs on, as a Mac's UI does. A rename or deletion of a channel's
  chat that reaches the device's core is sent on to the channel's machine, so
  it happens in the runtime and is never written only to the device's library.

## Connections

One protocol, JSON messages over WebSocket, serves both UI-to-server and
server-to-server. It has requests with replies, and subscriptions that deliver
events. Its types are defined once in `protocol/`.

- On a Mac the UI reaches its own server over a Unix socket that only the
  person can open.
- A server listens on its machine's Tailscale address, port 47337, for other
  machines, for UIs on other machines and for devices. It follows Tailscale, looking every
  5 seconds: it starts listening when Tailscale connects, also after the
  server started, stops when Tailscale disconnects, and moves when the address
  changes. So a machine shows online on the others while its Tailscale is
  connected and offline while it is not.
- A look that can find nothing new starts no command. The server first reads
  this machine's own network addresses. While none is one Tailscale gives out,
  Tailscale is disconnected or not installed, and is not asked. While it is
  connected, it is asked every 30 seconds, for the other machines.
- Many callers do not become many requests. Those asking Tailscale the same
  thing while it is being asked share the next request, at most four are under
  way, and each has a time limit. After a failure it is left alone for a
  second, then for longer each time, up to ten; reconnecting ends that.
- On a Mac no Tailscale program is ever started. The one inside Tailscale.app,
  which `tailscale` may also run, can save and remove VPN configurations as it
  starts, even to read the status, and can leave Tailscale disconnected. The
  server reads the status from the running Tailscale instead, over its local
  API, found and authorized as Tailscale's own separate command line does it
  (`TailscaleLocalAPI`). It works with the standalone app, the App Store app
  and `tailscaled`, makes only the two requests that read, uses the read-only
  password where Tailscale offers one, and sends a password only to
  `127.0.0.1`. On Linux the server runs `tailscale`.
- A server keeps trying a machine it cannot reach, waiting longer each time,
  up to a minute. A machine back on the tailnet does not wait for that: it
  reaches for the other machines at once, and a server that hears from a
  machine tries it straight away. So it shows online again within seconds.
- The UI connects to its own server for everything in the library, and
  **directly to the owning machine's server** for the live view of anything
  that runs there. Its own server does not relay live streams.
- The UI follows its own server's machine list. Each other machine is listed
  with where its server answered, which the server knows only while it is
  linked to that machine, so the list is sent again whenever a link starts or
  ends, and the UI connects to the address listed.

Clients start a 5-second WebSocket upgrade deadline before connecting.
Time spent connecting or asleep counts against it. SwiftNIO separately
limits the initial TCP connection attempt to 5 seconds. A client closes
an overdue attempt and retries, even if the reply is waiting when the
machine wakes.

Once upgraded, a connection is pinged every 5 seconds
and closed after 25 seconds of silence, so a machine that slept, lost power
or left the tailnet is noticed. The 25 seconds ride out a short network
drop. A closed connection takes the live view of what runs there off the
screen until it is connected again.

Machines on any app releases link and show online to each other. They sync
while their libraries have the same shape: each server's hello carries a digest
of its synced tables, their rules and their columns. With different shapes
they stay linked but pull nothing, and the UI says the machine can't sync right
now until the one behind is updated.

### The in-app browser's loopback

Each in-app browser tab belongs to a machine, and its loopback (`localhost`,
names under `.localhost`, addresses starting `127.`, `::1`) is that machine's own, on
every port, for pages and WebSockets alike. A tab opened by hand belongs to
this Mac. A tab a session's `browser` call opens, or a link the person follows
in a chat or channel, belongs to the machine that chat or channel runs on. A
tab a page opens, and every navigation, keeps its tab's machine. The address
stays as written, so a page on another machine's `localhost` keeps its origin,
its secure context, its cookies and its sign-in redirects.

- **The tab's side.** Tabs of this Mac use the browser's own profile and
  reach this Mac's loopback directly. The tabs of each other machine share an
  in-memory profile of their own, with the shared sign-ins but not this
  profile's loopback cookies, whose proxy
  sends loopback (and link-local addresses, which it refuses), and nothing
  else, to this Mac's server. So nothing listens on the viewing Mac for
  another machine's ports, and two machines' servers on one port open side by
  side.
- **The proxy.** For each other machine whose tabs are open, this Mac's
  server runs a SOCKS5 proxy on `127.0.0.1`, on a port the system picks. Only
  this Mac's own UI, over the local socket, asks for it, and the UI asks again
  after the server restarts. The proxy refuses any address but a loopback one,
  closes a connection that has not connected within ten seconds, and carries
  at most 512 at once. Like any port on `127.0.0.1`, other processes on this
  Mac can open it too; that reaches no more than they reach already through
  this Mac's tailnet address, which Tailscale admits as this machine.
- **The link.** Each connection the proxy accepts is carried over this
  server's link to that machine's server (`OpenLoopback`). That server
  connects to its own `127.0.0.1` or `::1` on the port asked for, and never
  looks a name up; it answers only another machine's server, on the tailnet.
  What it reads comes back as events, at most 4 MiB ahead of what the viewing
  server has passed to the browser and granted back, so a slow tab never fills
  the link. A WebSocket or an event stream stays open as long as its page
  keeps it.

## The library

One file, `library.sqlite`, in the server's data folder. The schema is declared
once, in code. At start the server compares the file with the declaration and
adds what is missing. Sync reads the declared columns. There is no schema counter.

### Sync

Every synced row has:

- `id`: permanent and unique across machines.
- `stamp`: when it was last written, as a hybrid logical clock value that
  orders writes across machines even when clocks disagree.
- `changed`: a counter local to this library, set on every local write and on
  every row accepted from another machine.
- `deleted`: a deleted row stays as a marker so the deletion spreads.

A library has one `changed` counter across all its tables. A machine pulls from
another by asking for rows whose `changed` is above the last value it received,
and gets them from every table in that order. A received row replaces the local
one when its `stamp` is newer. Because rows pass on unchanged, any machine can
hand on another machine's rows; the owner need not be online.

Deletion is final: a deleted row stays deleted whatever edit arrives later.
Deleting a row also removes what belongs to it (a session's items, an
artifact's versions, a machine's sessions and folders), and rows that arrive
later for a deleted parent are refused. Settings and sealed secrets are the
exception: they are keyed by name, so they are never deleted. Unsetting one
writes an empty value, and the newest write wins as usual.

Large content (attachments, images, the visual replies agents show in chats) is stored by content digest in a file store beside the library and
fetched by digest when needed.

### What syncs how

- **Append-only**: session items, dictation history. Written
  once by the owning machine or Apple device, never edited.
- **Newest write wins**: machines, sessions (initial title, folder, archived),
  session titles, deleted channel threads, projects,
  project joins, folders, folder references, settings, Vault items, schedules,
  scheduled task runs, sealed secrets, model servers and their sealed keys,
  catalogs and token limits, usage hours, pull request
  links, the in-app browser's tabs and its sealed cookies. Only the owning
  machine writes its timers, wake-ups, pull request links and `usage_hours`
  rows; a
  request about another machine's timer or wake-up is refused with the owner's
  name, so the caller can send it there. A scheduled task belongs to its
  project, and any machine writes it.
- **Newest write wins, loser kept**: notes and apps. Each write records
  the latest write it has seen from each machine. When a received write has
  not seen everything the local one has, the two were edited apart: the newer
  becomes current and the other is saved in that artifact's version history.
  No separate copy appears.
- **Never syncs**: sync cursors, this machine's identifier, live state, native
  session handles' process state, provider sign-ins, how far the harness
  histories have been read, the responses read from them, the Library's
  index (below), which each library works out from the transcript it holds,
  and the last answers apps showed on this machine or device (see App data).

The name a chat started with stays on its session. Its first words and then
its generated title share one automatic row in `session_titles`. The name
the person gives it has its own row and always takes precedence, even when
they rename it offline. Neither title changes when another machine marks
the chat read or pins it. For a channel chat the runtime handles renames
and supplies the current title in the automatic row. Both kinds of row
belong to the session and go with it when it is deleted.

Rows that belong to a machine or an Apple device (sessions, folders,
timers, wake-ups, pull request links) carry its identifier in a column. Ownership is never held in a
side table.

## Sessions

A session is one conversation on one machine, with one runtime at a time: the
person can switch it to another harness between messages (see Switching
harness below), and it stays the same session. The runtime keeps the chat's
native session, its own conversation behind the chat (`native_sessions`); one
the chat had before is kept in `earlier_native_sessions`. The runtimes are
Codex, Claude Code, Grok Build, OpenCode, Pi Durable and channels. All six sit
behind one adapter interface in the server and are treated alike:

- Codex and Claude Code run behind ACP adapters, which ship with the server
  (`adapters/`) and drive the person's own CLI. Node runs an adapter by its
  full path. A harness is ready as soon as its CLI is there.
- Nothing reads an adapter or a Pi Durable SDK from the data folder, where
  earlier releases downloaded them, newer or not. They stay there, unused.
- Codex on a Mac loads its own desktop plugins from its usual Codex home.
  In Mac chats, `harnesses/codex-app-server.sh` runs the installed CLI.
  Its output filter presents Computer Use app approvals as separate requests
  so the ACP adapter preserves the app name, warning and offered scopes.
  The adapter's approval and sandbox policies reach Codex unchanged.
  Only the person can answer an app approval that reaches the chat, even
  in a subagent. Woven never installs or enables an OpenAI plugin.
- The runtime keeps its own native log, in its own storage, in its own format.
  Pi Durable and channels use their SDK's stock SQLite storage in their own files.
- The server keeps the runtime's process alive between turns, as a terminal
  would. It does not stop and replay it after each turn. After a CLI
  changes, the server retires the old process only when
  idle, checking again at turn end and before the next input or settings
  change. Work left running, questions, tools and subagents defer this.
  The next interaction loads the same native session with its saved
  choices. If that fails, the interaction fails explicitly. OpenCode
  shares a process per installation while older sessions finish.
- The CLIs are the person's; adapters, Pi Durable and channels are Woven's.
  The server installs a missing CLI with its vendor's installer and updates
  one that is there only when the person asks. A request that does not say it
  is an update installs, and installing leaves a CLI that is there alone. The
  server reads who owns the CLI its sessions run from where that command's
  links lead and from the package manager's own records (`CLIInstallation`),
  and runs that owner's updater on that installation alone: the vendor's,
  Homebrew's or npm's. Homebrew owns it only with a readable receipt and a
  package that put this command in place. Anything the server cannot prove it
  leaves alone and says how to update by hand. The newest release is the one
  published where that owner gets it, on the channel the installation
  follows; when either is not certain, it is unknown, never "up to date", and
  there is no update. That goes for settings that are there and can't be
  followed, and for a `--version` that does not print the provider's own version
  on its standard output. A release that was looked up belongs to the installation
  it was looked up for, and an update names that installation: another owner,
  place or channel needs a new check. What the app knows of a machine's CLIs counts
  for the connection it was read over: after a reconnect, where another release may
  answer, it is read again before the app asks for an install or an update.
- A server says that it follows an install's or update's intent
  (`RuntimeStatus.followsIntent`). The app asks one that does not, which is of
  an earlier release, for neither, and says to update Woven Matter there first.
- Whether a CLI can serve Woven Matter comes from the CLI itself: its own help
  without what the catalog's `needs` names, or its own error that it does not
  know it. Any other failure proves nothing and is not remembered.
- A CLI is shared: by sessions, by Pi Durable and channels, which run Claude
  Code themselves, by other Woven servers on the machine and by the person's
  terminals. Whatever of Woven Matter's starts a CLI, a version check included,
  first leaves a use of it in a folder all the user's servers share
  (`CLIUpdates`), then looks for an update's mark, and keeps the use until the
  process has ended. An update (`CLIMaintenance`) leaves its mark first, then
  looks for uses, so one of the two always sees the other. Only starts wait,
  and they hold nothing while they do; a request given up on stops waiting. The
  updater is given none of the server's open files or connections (`woven_launch`),
  and is not started where the system can't keep them from it. It
  runs in a process group of its own, which has a mark too, for as long
  as anything in it runs. On Linux what has ended and only waits for its parent
  to ask, which a container's first process may never do, does not count
  (`ProcessLife`); what can't be told does. So the CLI stays held when the server dies
  in the middle, and a time limit ends the whole group before the update is
  said to have failed. An update lets the idle sessions'
  processes go. It is refused, having changed nothing, while a use is left or
  while another program runs from the files it would replace, such as a
  terminal's, also as a script Node runs. When the CLI is a script itself, a
  Node that hides what it runs counts as running it. Only Codex's own installer keeps the files of what
  still runs, so only its installation skips that last look.
- The installation is read again right before its updater runs, and with its
  version afterwards. An update that ends below the newest release, goes back,
  leaves the CLI unable to run, or changes which one is found, is a failure.
- While a turn runs, the server streams text and tool activity to subscribed
  clients as it arrives.
- A message sent while a turn runs steers that turn: it goes to the runtime
  at once through the runtime's own mid-turn input, and the turn takes it in
  and goes on. Nothing is queued. The message is saved where it came, after
  the reply so far and before what the turn says next, and the turn still
  ends once. Goal, timer, wake-up and scheduled turns never steer; a
  subagents' report steers only where the runtime keeps its tools running
  under a steer (see Subagents).
- A runtime can start a turn by itself, for example when a background
  command it ran finishes. Its first output with no turn running starts a
  turn, which shows as running, can be stopped and is saved item by item
  like any other. It ends with the runtime's own end report, or, for a
  runtime that gives none, after a few seconds without output. Should an
  end report never come, it ends after two minutes without output with no
  tool call open and no question waiting. A goal does not count such a turn
  or continue after it. Claude Code's adapter starts one to compact a
  session left idle for most of its prompt cache's hour: ACP runtimes are
  asked for ACP's own compaction updates, a compaction shows as a step of
  its own, and a turn that a compaction ends finishes a few seconds after it.
  A report about a tool call or compaction that already ended neither opens
  it again nor starts a turn.
- When an item finishes (a user message, an assistant message, a tool call with
  its result) the server writes it once to `session_items`, in the same step as
  it announces it. Partial text is never written while it streams. When a
  turn is stopped, what was said so far is saved as the finished item.
  Items are numbered in the order they finish; a tool call the server saw
  start carries where it started, counted rather than timed (the session's
  last saved item then, and its place among the calls that started), and
  clients show it in that place. When a turn ends, the server saves a
  `turnEnded` notice before it says so, so every view times the turn from
  its saved end, and its text is "stopped" when Stop was asked while the
  turn ran; views draw nothing for it.
- Files the person attaches go into the content store of the machine that
  runs the session, and the turn names them by digest. An image is first made
  one every model takes, on the Mac it is attached on: PNG, JPEG, GIF or WebP,
  upright, at most 2,000 pixels on its longer side and 3 MiB, scaled down or
  re-encoded when it is larger, so a Retina screenshot reaches any runtime on
  any machine as an image the model sees. A file or picture pasted or dropped
  in a composer becomes an attachment, never its path as text.
- A tool call's stored input and output are each capped at 256K characters;
  the start and the end are kept, with a line saying how much was left out.
- A script a harness runs in code mode, calling tools from JavaScript, is
  one tool call: its source, its output, and the tool calls it made, at most
  100, each with its input cut to about 1,000 characters. Its string and
  template literals over 2,000 characters keep only their length, so a page
  written into a script is not kept.
- An agent shows a chart, a table or anything interactive as a visual reply,
  with the Woven tool `render_html`: one self-contained HTML document, at most
  512,000 characters, given as its text or as an HTML file the agent wrote on
  the machine the session runs on (never from a channel), with its absolute local
  image paths embedded (each a real image of at most 10 MiB, the whole at most
  25 MiB) on that machine. A visual reply is not an app: it belongs to its chat only, is not in
  the Library and is never edited. Its HTML is stored once, in the content
  store; the session gets one small item, `visualReply` (title, starting
  height, the width it asked for if any, digest, and whether the page starts
  with its own title, read from the source so the chat can place a caption
  before the page loads), saved when the tool is called, after the text so far. The
  runtime's own report of the call keeps only the HTML's length, and the chat
  shows the visual reply in its place. The chat shows it above the agent's text
  in an opaque sandboxed frame, with no access to the app, its tools or the
  session, and a machine that does not hold it fetches it by digest. The frame
  takes the height of the visual reply's content as it changes, so one sized by
  the viewport (vh, vmin, vmax) is refused. It is the chat's width, or the
  narrower width the agent asked for.
- An agent hands the person a file it made (a PDF, a spreadsheet, a
  screenshot) with the Woven tool `send_file`: one file, by its absolute
  path where the agent runs, at most 25 MiB, with an optional name and
  caption. The server reads it on the session's machine, as the same user the
  runtime runs as, and only a regular file. It goes into the content store,
  and the session gets the agent's message with the caption as its text and
  the file as its one attachment: an `Attachment` (name, MIME type, digest,
  size), the same as the person's, saved when the tool is called, after the
  text so far. The chat shows images under the turn's reply and other files as
  chips beside Copy, which preview, save and open by digest, fetched through
  the reader's own server from a machine that holds the file. The Library
  lists the attachments of both sides' messages, and never takes a path in a
  message's text for a file, since it opens only on the machine that has it.
- A client that subscribes gets the newest page of finished items, the item
  in progress if there is one, then live events. A page reaches back to the
  start of the turn of the 40th newest message, notice or visual reply (a
  turn's end not counted); a turn starts at the person's message, or after
  the turn before it ended. A page carries a chat's messages, notices and
  visual replies, and in place of each finished turn's tool calls and
  thoughts one block that says where they show, when they ran and the range
  of items they lie in. Only the calls that decide what shows come: plans,
  calls after a turn's last words, and a running turn's. They come abridged
  (name, title, kind, plan, questions, how it ended and where it started,
  without input, output or a script's calls), except a thought, which comes
  whole (a task handed to a subagent is a call, even where its runtime
  reports it as thinking). Live events carry every call whole.
  Older pages are fetched as the person scrolls back, from the owning
  machine's server while it can be reached and from this machine's library
  while it cannot. A turn's work shows folded, and opening it fetches its
  blocks' ranges whole, and its abridged calls by id, from the same place.
  The UI draws only the rows near what shows, and keeps the chats it opened
  or read ahead lately, so opening one again shows it at once while its
  live view resumes. A chat whose row is pressed is read and made ready
  while the press lasts, so letting go shows it the same way.
- A new chat is only the UI's own until its first message: nothing is
  saved or started on any machine while its harness, project, choices and
  tools are picked. Its first Send is one request to the owner
  (`sessions.start`), which saves the session with its choices and tools in
  one write, checks the choices once its runtime opens and sends the
  message; a choice refused or a message that cannot go removes the
  session while it is still empty, and the UI keeps the text.
- A new chat in a folder in a git repository works either in the folder
  (Local) or in a new worktree of its repository (New worktree), chosen
  in its composer, and offered only where the folder is in what the
  repository's default branch on `origin` holds as last fetched (its
  commit's, without one). The owner makes the worktree before it saves the
  session, under its server's `worktrees` folder, on a new branch
  `woven/…` from `origin`'s default branch, fetched first (as last
  fetched when `origin` does not answer within seconds; from the folder's
  own commit with no such branch), and the chat works there at the
  folder's place in the repository, which that branch must hold. No git
  hook runs, and Git LFS files are fetched as a checkout fetches them. A
  chat removed because it did not start takes its worktree and branch
  with it; otherwise they stay, as the ones moves make do. A new chat's
  composer starts with its project's synced setting `newChat.worktree.<project>`,
  else the one for every project, `newChat.worktree`, else New worktree;
  choosing in the composer changes only that chat. Removing a project
  unsets its setting.
- Starting a runtime's process can take seconds, and nothing waits for it
  that need not. Creating a session replies once it is saved with its
  choices, in the same write, and its runtime starts in the background
  with them, each applied on its own, so one it refuses leaves the others.
  A new session's model, thinking level and permission mode are, each on
  its own, the runtime's default for new chats on that machine, else for
  every machine, else what it was last used with on any machine: a synced
  setting the owner writes when the person starts a chat or a change they
  make takes (the choices they made, a level with its model, and a model
  alone with the level last used only with that model), and after the
  runtime of a chat the person just started opens, only while it has none. A last
  thinking level comes only with its own model and when that model offers
  it. A last model or mode the runtime on that machine has said it lacks
  is left to the runtime, and so is a last model of Pi Durable or OpenCode,
  whose models are each machine's own, until that machine has offered it.
  A speed (Fast and Ultrafast, the ChatGPT service tiers, in Codex and in
  Pi Durable on a ChatGPT subscription) is the chat's own: saved with it
  and given to its runtime as it opens, never carried to a new chat or
  another harness, and offered only for a model whose tiers the account's
  Codex model catalog lists for its plan. Speeds a subscription does not
  include (Claude's Fast mode, any speed on an API key) are not offered.
  Each machine's server reads every model's speeds on its own sign-in as it
  reads a runtime's lists with no chat, again as a sign-in changes there and
  on periodic discovery, and keeps them to itself, never synced: a new chat and
  a chat whose runtime is not running offer them before it starts.
  While a runtime starts for a new session or resumes for a message, a
  client that subscribes gets its snapshot at once, with the saved choices
  and the options the runtime last reported on its machine, or, where it
  has not run there, on any machine (a synced setting, which a server
  writes when its own runtime's lists change, adding each model's levels
  to those other machines reported), and hears the runtime's own when it
  is in; a message sent meanwhile goes once it has opened. Only servers
  write these two settings. A UI draws a chat's choices from the session's
  saved ones and those settings before the owner's snapshot comes, and a
  new chat's from what its machine says its runtime offers there.
- The server discovers each ready runtime’s options after initial sync, after
  installation and account or provider changes, and periodically while running.
  On a machine a scratch session reads models, each model’s thinking levels,
  permission modes and slash commands. It sends no prompt and is discarded.
  Local model servers are checked with a catalog GET. On iOS, Pi Durable reads the
  same options directly from the device’s provider catalogs and composer
  settings without creating a conversation. The server saves one complete
  snapshot per runtime. A failed read retains the last usable data and retries.
  A signed-out runtime explicitly offers nothing on this machine. A running chat
  keeps its own configuration and cannot replace a discovered snapshot.
  A draft follows its machine’s options across changes and reconnections. Shared
  settings provide initial choices until the machine answers. Discovery seeds
  last-used choices only where there are none.
- Pi Durable and channels use the SDK that ships with the server, and no other.

When the owning machine is unreachable, the session shows its saved items and
sending is disabled.

When a runtime no longer has the native session behind a chat, the server says
so in the chat and asks whether to continue; until the person does, the chat
can only be read. Continuing gives the same chat a new native session on its
machine, with its saved choices, and the chat says it was picked back up. The
session keeps its id and its transcript. The new native session's first input
says why it is new, names the saved transcript in the library by session id,
and gives the conversation so far within 64,000 characters: the person's last
message, the agent's last words, the person's first message and the last tool
call first, then the other messages newest first, then everything else newest
first, in order, with each tool call's output cut to its last 2,000 characters
and what was left out named by sequence numbers for `read_session`. A
continued chat, a moved one (below) and one switched to a harness with no
session in it to pick up go the same way: their next message is the first
input of a new native session, and the native session they had before is set
aside in `earlier_native_sessions` for good. So is the native session of a
turn that was handing over what it missed when its server stopped: its next
message goes to a new native session, given the conversation so far.

The person can move a chat to another device of its project, or to another
project on any device (or to no project there): into the project's
current folder on that device. It stays the same session, with its id, its
transcript and its choices. Before anything stops, the owner asks the new
place whether it can take the chat (`session.checkTake`: its runtime runs
there, and the folder has the chat's repository, see below), and, when a turn
is running and the chat moves to another project, the person whether its
agent keeps going there (refused with `keepGoingNeeded` until the move says,
with `keepGoing`). A running turn then stops, as Stop stops it, with a notice
that it stopped for the move, and the owner's server stops the runtime. Within
its machine it then writes the new folder and
directory. To another machine it sends `session.take` to that machine's
server, which waits until its library holds every item the owner has saved,
then writes itself as owner with the new folder and directory; the old owner
writes the same in its own library before it answers, with the chat's timers
and wake-ups handed to the new owner in that write, ends every live view
there and refuses the session from then on, naming the new owner, so views
follow it. When anything was said in the chat, the runtime in its new place
starts a new native session, as a continued chat's does, told that the chat
moved, where it works, where the conversation so far is saved in the library
(the same session, which it goes on writing to) and, in a git repository,
what of its code came along, with the conversation so far; the chat says
where it moved, with its branch in a git repository, and that the prompt
cache starts over. A chat whose turn was running goes on in its new place at
once when it moved within its project, from one of its devices to another
(or from one device to another in no project), and when it moved to another project only if the person said to keep it
going: a move to another project is a filing, made for other reasons. Going
on starts a turn there, so the agent picks up where it left off; no message is
saved for it, the notice stands for it. An idle chat waits for the person's
next message. Should the move fail after the turn stopped, the agent goes on
where it was, if it would have gone on, unless the new machine stopped
answering and may have taken the chat. The new machine takes it only from
its owner, one take at a time, and refuses when more was said in the chat
while its code was set up. The native sessions it had stay recorded where they ran, so
their usage stays filed under it. Channel chats move only with their channel. Should
the new owner's answer be lost, the old one learns of the handover from the
row sync brings: it ends its host for the chat and hands over its timers and
wake-ups then.

Moves between a computer and an Apple device require both to be connected
and syncing. The same owner-to-owner checks and handover run over the
connection the Apple device opened. Its core can send and receive the
handover requests. It supplies outstanding attachments and visual replies
before giving up ownership. A shared computer can also pass a handover from
one connected Apple device to another. It binds the source to the active
link, checks ownership and never takes the chat. It forwards no live stream.

For these moves no repository is packed or cloned. The computer asks before
leaving a checkout behind. It remembers the directory locally in
`session_checkouts`. Returning to the same folder reopens a separate
worktree if Git confirms that it shares the common Git directory of
the folder’s repository or its copy one level inside the folder. For a
chat outside a project, the remembered checkout must still be valid.
History stays in the same chat and its next turn uses a fresh Pi Durable
session and the destination's model choices. The notice and the agent's
context explain that working files stayed behind. A move onto an Apple
device asks before continuing a running turn, even in the same project.
Active timers, wake-ups and GitHub watches must be stopped before moving
there. A computer cannot infer that an unconnected phone is idle.

Between computers, while the owner is unreachable, the person can still
move the chat to another computer, so they can go on with it there: the app sends
`session.takeOver` to that device's server instead, which refuses it with
`notOwner`, naming the owner, while it reaches the owner, who then moves it
as above. Otherwise it takes the chat as its library holds it and writes
itself as owner, with the new folder and directory and, in the same write,
the chat's timers, wake-ups and pull request links, which the owner cannot
hand over. Nothing of the chat's working directory comes along: its runtime
there starts a new native session, as after a move, told that the chat moved
from a device that was not connected and that work there that was not pushed
stayed there, and the chat says so. The owner, back, learns of it from the
row sync brings: it ends its host for the chat (`closeTaken`) and refuses it
from then on, naming the new owner; what it saved of the chat meanwhile syncs
into the transcript. Should it have written the chat's row after the takeover,
the newest write wins as ever and the chat is back with it.

Between computers a chat whose directory is not in a git repository just moves: nothing of
its directory comes along, and nothing is said of code. In a git repository,
its code comes along into the copy of that repository in the folder it moves
to: the folder itself, or a directory right inside it, known by its remote's
address (`origin`, else its first), else by its first commit; moved into no
project, into such a copy in the folder where that machine makes
folders. Where there is none, the move is refused with `cloneNeeded`, whose
message asks the person whether to clone the repository there; agreeing
sends the move again with `clone`, and the new place clones it from its
remote (or from the bundle alone, which then holds its whole history, when
it has none) into a new directory there named after it, which is then the
copy later moves find. Within its machine, a chat moving to a folder of the
same repository, or out of every folder, keeps working where its code is.
The owner packs the commit checked out, its branch, and its uncommitted
changes as commits: the working tree with untracked files (ignored ones
stay), through an index of its own, and what was staged, from a copy of the
person's index, when that differs. What no remote has goes into a git bundle
of at most 50 MiB in the owner's content store, which the new place fetches
like any content. There, fetching from the repository's remotes first when
the bundle needs commits it lacks, the work lands in the copy itself when
that is a fresh clone, or when it is clean and on the same commit and branch
and the chat brings no uncommitted changes, and otherwise in a new worktree
of it under the server's `worktrees` folder, on the chat's branch (created,
or fast-forwarded when it is behind and not checked out; on no branch, at
the chat's commit, when the branch is checked out elsewhere, which the agent
and the notice say; refused when it has commits the chat's lacks), with the
changes uncommitted, deleted files deleted and the staged ones staged. No git hook runs, and an existing checkout and its index are never
changed. A move that packs a repository's work refuses it in the middle of a
merge, rebase, cherry-pick or revert, or with conflicts, before anything
stops. Git LFS files land as their pointers. A chat with nothing said in it yet just moves.

An agent can ask to move its own chat (`move_session`, with a device, a
project or both, and what is left to do). Once the same checks pass, the person is asked in the chat,
as a runtime's approvals are, and told that the repository is cloned there
when it has none; for another project they choose whether it keeps going
there. Once they agree, the chat moves when the turn ends, cloning the
repository if need be, and, within its project or when they said to keep
going, the turn there starts with what is left to do. A message from the
person, Stop, another turn, or a turn that loses its native session, before
the move runs, keeps it where it is, and no goal turn starts while it moves. A move that fails then says why in the chat, as does a turn there
that cannot start, and a goal goes on where the chat is, unless the new
machine stopped answering and may have taken it.

Questions, approvals and run state are live state on the owning server. They
are not stored in the library.

A goal is a prompt that belongs to its session. Setting one on an idle session
starts a turn toward it, and each turn that ends with the goal still set is
followed by one asking the runtime to continue. It ends when the agent calls
the Woven tool `goal_met` or the person clears it. It pauses after an
interrupted or failed turn, while a question or approval waits, after the
person dismisses one, and after three goal turns in a row that neither said nor did anything. The person's
next message resumes it. While a chat's subagents that wake it work for it,
or their report is due, its goal waits: the turn the report starts continues
it.

A channel's main chat and each of its threads has a goal of its own, by the same
rules, which the channels runtime keeps (`channels/src/goals.ts`).
`conversation.goal` sets or clears it on the channel's machine. The runtime adds
the next turn in the commit that ends the one before, so a crash neither loses
nor repeats it, and the chat is never idle between: its timers wait. A goal's
turn is any other turn, so a model out of usage falls back or fails it as it
does a message's. The goal waits while the server says a session the chat
started owes it a report (`sessions.owed`), until any message comes: its turn
then decides what is next. It is in the channel's tables: it moves with the
channel, and ends with its thread. Deleting a channel marks its goals in the
same update, and they are paused when it next opens, before any of its work
goes on. A goal's messages carry its ID: one still queued is taken back once the
goal is cleared, replaced or paused, and the runtime's own `goal_met` ends only
a goal that is not paused and that the model was told of. That it was met,
or paused for doing nothing, is an entry of its own, which the library saves as
a notice from the goal.

### Subagents

All sessions are ordinary persistent chats the person can inspect, answer,
change and stop. A session is unmanaged, a subagent, or managed independently.
The synced `parent_id` names its only manager, the launching session or channel
chat. A missing manager id means unmanaged.
An existing link is a subagent unless `independent` is set. Only subagent
links form the tree. Both kinds keep their manager after a turn ends and use
the limits, reports and questions below. Channel starts retain their own rules
for permissions and waits.

- **Starting.** Within a project a chat session always starts a subagent unless
  the person explicitly requests a separate independent session.
  `start_session` defaults `independent` to false. The caller's server forces
  true before forwarding, even for an explicit false, for two different project
  ids and for every start from a channel chat: a channel's session is always
  managed independently, in any project. Sessions channels started as subagents
  before keep that link. With no project specified, inherit the caller's folder
  locally or the same project's folder on the target machine if present. A
  machine change, different folders of the same project, or a missing project
  on either side alone never force independence. Moving later leaves the
  relationship intact. Retries within ten minutes match the launching chat,
  runtime, folder, title, message, effective independence and wake choice. A
  detached, deleted or trashed session is not reused. The session is listed
  before its first message.
- **Lifetime.** Stop follows only subagent links. Independent sessions keep
  working and remain ordinary entries in their project, Recents and Inbox.
  Trash archives attached subagents recursively in one library transaction.
  Each newly archived row records its immediate parent in `archived_by`.
  Restore follows only those marks. A previously trashed branch stays in
  Trash, and a child cannot be restored ahead of its archived parent.
  Permanent deletion removes attached subagents even if separately trashed.
  Both operations detach independent sessions of every affected manager,
  clearing reporting and control without changing their own trees. Restore
  never reattaches them. These are ordinary synced session writes, subject
  to whole-row newest-wins for concurrent edits. Explicit deletion markers
  carry `tree_deleted` so a subagent arriving later is also deleted and a
  late independent is detached. Retiring a moved channel's mirrored sessions,
  deleting a channel's thread and removing a machine do not authorize deletion
  of work: every session started from a deleted thread stays, attached by an
  earlier release or not, and reports as below.
- **Delivery.** `wake` defaults to true for either kind. Turning it off
  suppresses completion reports only. Questions, forms and eligible approvals
  still go to the manager. Independent work never holds up the manager's own
  report to its parent or counts as work below it.

- **Limits.** Nothing caps how deep subagents nest or how many work at once:
  Woven's instructions tell a subagent to do the work itself and start no
  subagents unless its task says to. A subagent never runs with more permission than the
  chat that starts or configures it: each runtime ranks its modes in
  `harnesses/catalog.json` (`permissionRanks`, 0 for read-only or planning to
  3 for full access; a mode without a rank counts as 3 when asked for, and as
  0 when it is the caller's own), and a broader mode than the caller's current
  one is refused. An omitted mode is the new-chat default, stepped down to the
  broadest mode within reach when it is broader, preferring any other to a
  planning mode unless the caller plans; when none is within reach, the start
  is refused. The caller's rank is read from its live session at each call.
  Nor may a subagent use a Woven tool group the chat that starts it cannot:
  it gets the new-chat groups of its runtime that the caller has, which its
  own server sends with the call as it does the rank.
  The person's own choices have no such limit.
- **Reports.** A subagent owes its parent a report for each turn the parent's
  message started; turns a goal, timer, wake-up or the person starts owe none.
  It is due when that turn has ended, no prompt waits in it, it runs nothing,
  its own working subagents have nothing left to report, and the newest turn
  end it has saved is past what its parent's transcript says it reported
  (`through`). A turn stopped for a move after which its agent goes on where
  the chat moved (its `turnEnded` says "moved") ends, as far as its parent
  goes, with the turn that goes on there, a failure to go on, or its parent's
  stop; a server that starts with a subagent of its own whose move went no
  further says it did not go on. Each server derives this from the synced library alone, for the
  chats it owns, when the library changes, when a turn of the parent ends, and
  when it starts: there is no outbox and no channel of its own. The parent's
  owner sends what is due in one message, the results inline within 16,000
  bytes and the rest pointed to `read_session`, and saves in the same step a
  `subagentReport` notice in the parent's transcript, authored by the subagent
  with the source `subagent`, which names each subagent and its `through`: the
  one record that it was delivered, so a restart never sends a report twice,
  and one not yet sent waits. A report counts as the start of the turn it
  wakes: a subagent woken by its own subagents' report is working again. An
  idle parent starts a turn with it. A running one takes it as a steer only on
  a runtime that keeps its tools running under one (`steersKeepingTools`,
  Codex), and otherwise when its turn ends. Nothing is sent while a prompt of
  the parent's waits, while the parent is in Trash, after its newest turn was
  stopped (until a turn of it ends normally), or for a subagent a
  `wait_session` call waits on. A result the parent already read with
  `read_session` or `wait_session` saves the notice in the turn that read it,
  and nothing once that turn has ended. A report that could not be sent is
  tried again after 30 seconds, then after twice as long each time; after
  four tries the chat says, once, that it did not go, and something new to
  report, or a turn of the parent that ends, tries again. One saved but lost says so in the chat.
  The channel's server delivers one session report at a time through its
  runtime to the launching chat. Requests from that chat count as asks.
  A session whose channel chat is gone (a deleted thread, or a new session
  as the channel moved) reports to the chat that holds its conversation
  now, else the channel's main chat, found from its first message's author. That
  chat may then answer, direct and stop it: a thread's new session once it is
  here, the main chat only once that thread's own deletion is recorded here
  (`deleted_channel_threads`), whether or not the thread was ever saved, not
  while its copy is just missing. Every tool call names the channel chat it is
  made from: one that names none is refused, never taken for the main chat, as
  are those of a deleted thread's unfinished work, by the runtime and again by
  the server. A
  turn that ended before its chat went counts as reported, as that chat's
  record went with it. For a deleted thread that is the time of its deletion,
  on whichever machine the channel was. A channel's start in a thread its machine has not saved
  yet names the session the thread will be saved under. The
  runtime takes each session's turn once by a delivery id made from the
  session and its turn's end, which a channel keeps as it moves, and the
  `subagentReport` notice is saved in the channel chat after it, so neither a
  restart nor a move sends anything twice. One that did not go is tried
  again until it goes, at most four minutes apart. A channel's message to a
  session that reports to it says so, so the session's agent does not also
  message it the result.
- **Questions.** A subagent's question or form is told to its parent with its
  prompt's id and options, once per prompt, saved in the same kind of notice,
  and told again when the owners reconnect; one is forgotten once the
  subagent's synced transcript shows the turn it was asked in has ended,
  as when its server stopped with it open. The parent answers it itself
  with `answer_session`, and cannot decline; only when it truly needs the
  person does it ask them, in its own chat, and answer with what they say.
  Channels receive questions like reports, with a delivery ID based on the
  session, prompt and conversation. They answer with `answer_session`. If
  the original chat is gone, the question goes to the channel’s machine
  and is sent again when the channel moves. A question answered, by the
  parent or the person, is no longer open, so the other's answer is refused
  and nothing more is told. An approval wakes only a parent that may give
  it, as a harness may ask one for each tool call: a chat whose own
  permission mode asks for nothing (the ceiling of its subagents'), or a
  channel chat, which sets no permission ceiling. That parent may allow it
  once, by its allow-once option, and nothing broader; any other approval,
  and Woven's own (a move), is the person's alone, in the subagent's chat.
  Chat managers see one in `read_session` and `wait_session`. A subagent with
  several prompts open has each told and forgotten apart, and waits on an
  approval before a question. `send_to_session` from the parent to a subagent with an open
  question is refused. The subagent's chat shows who answered.
- **Stop.** Stop on a chat (the person's, or `stop_session`) also stops its
  working subagents, and theirs however deep, those of an idle subagent
  included, each on its owner, as the synced library shows them working (or,
  on the stopping machine, a turn it runs); each
  says it stopped with its parent, and owes no report for that turn. An idle
  subagent whose own subagents still work for it, or whose turn stopped for
  a move that is to go on, counts as working: it says so too, and what it
  said before is not reported as its result. A subagent
  whose newest turn was stopped is done as far as its parent goes, and what
  its own subagents report waits for its next turn. A subagent the parent
  was starting or sending a message as Stop came is stopped as that message
  goes in, checked on the parent's machine and on the subagent's, so also
  after a call that replied `pending`; and one on another machine the parent sent a message counts as
  working until a turn end after it syncs. The parent's next message that is not a
  runtime's command is told which were stopped and which could not be
  reached. When the parent stops a subagent itself, no report wakes it for
  that.
- **Authority.** Only the designated manager may configure, stop or answer
  a session through the tools. Other sessions and channel chats may communicate
  without acquiring authority or requesting automatic reports. No session
  can manage itself or a manager above it, including across independent links.
  A chat session can wait for work it started. An unqualified wait covers
  working subagents. Name a managed independent session explicitly to wait
  for it. Channels can answer but cannot wait.
- **The chat.** A started subagent shows in its parent as a card: its
  harness's logo in a ring of its status's color, its title, its model,
  thinking level and permission by the names its runtime gives them (the
  card's notice keeps those it started with, for a machine that has not
  heard them), where it stands (Working, Needs approval or Needs input from
  its owner's run state while a turn runs, else Done, Failed or Stopped by
  how its newest turn ended), how long its turns have run, and its newest
  message; clicking opens it, and hovering offers Stop. How its newest turn
  ended, whether it is still working on what it was asked, and how long its
  turns ran are read from its synced transcript with its session in lists
  (`Session.subagent`), never stored. In the Mac app, the card and the
  overview show the outcome. A subagent's completion report stays in the
  transcript for delivery and turn timing without taking a row. Questions,
  stop notices and reports from independently managed sessions keep their
  compact rows. The subagent's chat opens with a rule naming its parent.
  A channel's chat shows the same card and overview for each session started
  from it, though they are managed independently, and calls them sessions.
  The channel's server gives its runtime the `subagentStarted` notice with
  `start_session`'s result (`_meta.wovenSession`). The runtime keeps it with
  the call and saves it after the call in the library's copy, so the card stays
  where the session was started, live, in a saved copy and after a move. The
  overview is found by channel and conversation, which a move keeps. A report
  takes no row once its chat has the session's card. The card shows the name
  and outcome the report gave once the session is deleted, and the outcome while
  its machine cannot be reached. Lists read where a
  channel's sessions stand (`Session.subagent`) as they do for subagents.
  Over the composer, a chat with subagents shows how many are
  working, waiting, failed and done, which opens their whole tree, each
  row what its card shows. While its parent is listed and not in
  Trash, a quiet subagent is omitted from Recents unless awaiting approval.
  A subagent's chat is neither unread nor in the Inbox unless it
  waits for the person's approval; a pin in the Inbox keeps it there. The
  parent's row in the sidebar and the Inbox says "Needs approval" or "Needs
  input" while one of its subagents, however deep, waits, else how many work.

### Pull requests

A chat's pull requests are rows of `pull_requests`, owned by the chat's
machine and handed over with it when it moves. A pull request is linked when
its agent opens it with `gh pr create`: saving the finished shell call reads
the command and the address it printed, whatever harness ran it. The Woven
tools `watch_pull_request` and `unwatch_pull_request` watch and stop watching
a pull request or a GitHub Actions run. The owning machine reads its links
with its own `gh` from its one scheduler: a watched one about every minute
while its checks run and every three minutes after, the rest of its open ones
every ten minutes, and soon after its agent pushes or runs `gh pr` or `gh run`.

- **Waking.** What a read finds that the chat was not told wakes it through
  `SessionHost.send`, all of one pass in one message: checks newly failing
  on its head, every check passing on it once none has finished for a
  minute (a job that waits on another appears only after it), a new
  conflict with its base, and new comments and reviews by anyone but the
  account `gh` uses (agents post as it; an approval with nothing said asks
  nothing). A cancelled check not run again only shows on its link. A busy chat hears it when
  its turn ends, never as a steer, and a stopped one hears it too: it is new
  work. The notice that wakes it (`pullRequestUpdate`) carries what it told
  (`PullRequestMark`), written to the link in the same write, so nothing is
  told twice, after a restart or on another owner; news the runtime did not
  take is put back to be told again. Ten comment-only wakes in a row (a pass
  neither counts nor resets them) end a
  watch, and a watched run wakes its chat once, when it finishes. Reads that
  fail wait twice as long each time, and eight in a row end the watch. The
  agent hands the pull request to the person without waiting on CI.
- **Merging.** A pull request the agent merged or closed itself ends its
  watch in silence. One merged by someone else wakes the chat once to switch
  back to its base, pull and remove its worktree; one closed unmerged only
  says so (`pullRequestEnded`). Neither settles the chat: only the person
  does. Settling a chat, on any machine, ends its watches on its owner.
  A goal is not met while a watch remains, and goes on when one ends.
- **The chat.** The chat's row in Recents, a project and the Inbox shows its
  pull request's number in the color of how it stands.

### Switching harness

The harness row of an existing chat's model menu lists the harnesses on its
machine. Picking another one changes nothing yet: the pick stays in the
composer, which says a context handoff is pending, until the person's next
message, which carries it (`session.send` with `runtime`, and the model,
thinking level and permission mode the person picked for it, each left out
when not picked); meanwhile it shows the choices the switch would run with,
as the owner works them out (`session.switchChoices`). The owner switches
inside that send, only when no turn runs and no question waits (else
`busy`); the UI holds Send meanwhile, and nothing is queued. A channel's chat is refused, as is
a harness not installed or not signed in on the chat's machine, saying why.
A chat whose native session is gone is continued first. Picking a model or
level on the chat's own harness applies at once, as before.

The owner opens the other harness before it writes anything: one that
cannot start leaves the chat as it was and saves a failed `harnessSwitched`
notice. The chat can be opened while it starts; one that changed meanwhile
(a turn its runtime started, a move, a stop) is refused, for the person to
send again. Then one write sets aside the native session left in
`earlier_native_sessions` with how far it had the chat, the choices it ran
with, and whether it can be picked up again (`resumable`, at most one per
harness, and not one that was gone); marks the other harness's earlier ones
not resumable; points `native_sessions` at the other harness; writes the
session's runtime and choices; and saves the `harnessSwitched` notice: from
and to (runtime, model, thinking level), how the context went, and which items
it covered. The live session left is stopped, which ends its background
commands (OpenCode's shared process keeps running for its other chats), and
the chat's host stays, with its runtime and tool access changed and every
live view told. A session row replaced by one another machine wrote
before the switch reached it names the harness left: the owner, whose
`native_sessions` names the one the chat runs on, writes that again. The
Woven tool groups follow the new harness's defaults for new chats where
the chat has no tool choice of its own. The choices are what the chat last
ran with on that harness, else what a new chat with it takes, with the
person's picks over them.

The context goes to the other harness in its prompt, never into its native
history. A harness that can pick up its earlier session in the chat resumes
it and is given what was said since (strategy `delta`); any other starts a
new native session given the conversation so far (`full`), as a continued
chat's does. Both are the one excerpt above; what was said since leaves out
notices, and when nothing was, nothing is added. `native_sessions.seen` is
empty while the native session has every item, else the highest item it
has (0: none): what it missed is what came after. `fresh` marks one that
has taken no part in the chat yet (a continued or moved chat's, or a
harness's the chat switched to), which is told why it is new and, lost, is
replaced unasked. A message is saved in the same write that sets
`turn_running` for its turn: one that hands over also sets
`handoff_pending`, one giving again what its last turn left keeps `seen`,
and any other sets `seen` to the item before it. The first output of the turn
clears both, and so does a turn that ends without failing, stopped or not
(a harness has the message it was running): either counts as taken. A turn
that fails before any output keeps what was missed, and its message, for
the next message, which gives them again saying so, not as a handover. So
does one the server stopped in before any output, unless it was handing
over: that chat goes on in a new native session, given the conversation so
far.
A slash command is judged by the new harness's commands, and a command turn
hands nothing over; the next message does. Only the person's text is saved as
their message. Images in what was missed are named, not attached. Turning
back to a harness its earlier session is kept for picks that session up
again; a move sets every earlier one aside for good. They all stay in
`earlier_native_sessions`, so their usage stays filed under the chat.

Each `turnEnded` notice says what the turn ran with (`ran`: runtime, model,
thinking level, with their names), and the UI names it at the start of each
reply, the running one with the chat's live configuration. A turn on the same harness with another model or thinking level than the
turn before saves a `modelChanged` notice first, with only what changed.

## System resources

While Usage → Resources is visible, the Mac asks each online machine directly
for a reading every five seconds (`ReadResources`). For a connected iPhone or iPad
the local server makes that one request over the device's existing link
(`OnDevice`). Each host measures its own CPU time and physical memory.
A Mac or Linux server reports the same volume as Settings → Devices.
An iPhone or iPad never sends disk space over the tailnet. The Mac server
reads CPU temperatures from AppleSMC when available. Linux reads CPU and
system chip temperatures from hwmon and thermal zones. Apple platforms
also report the system thermal state. Readings are never written to the library.

## Usage

Each server counts the usage of every runtime on its own machine, whether the
work was done in Woven Matter or not, from the runtime's own record there,
and writes it to the library, where it syncs like any other rows. The Usage
page on any machine reads its own library and so shows every machine.

- **Codex, Claude Code, Grok Build, OpenCode and the Pi CLI** are counted only
  from their own history, wherever they ran (in Woven Matter, a desktop app,
  an IDE or a terminal): Codex's rollouts (`~/.codex/sessions` and
  `archived_sessions`, compressed ones too), Claude Code's transcripts
  (`~/.claude/projects`, `~/.config/claude/projects`, and on a Mac those the
  Claude app keeps for its own sessions), Grok Build's `updates.jsonl`
  (`~/.grok/sessions`), OpenCode's database
  (`~/.local/share/opencode/opencode.db`) and the Pi CLI's sessions
  (`~/.pi/agent/sessions`). A `CODEX_HOME`, `CLAUDE_CONFIG_DIR` or
  `XDG_DATA_HOME` in the server's environment adds the home it names. A turn
  Woven Matter runs with one of them writes no usage of its own; its usage is
  in that history and is counted from there, once. Woven Matter's own record
  of which native session each of its sessions is (`native_sessions`, and
  `earlier_native_sessions` for those it had before: on a harness it switched
  away from, or before it was continued or moved) names the session and
  marks it as made in Woven Matter.
- **Pi Durable** and **channels** are counted from their own stores, which
  keep every conversation for good: Pi Durable's `pi-durable/pi-durable.sqlite`
  and, on a machine with channels, `channels/channels.sqlite`, both in the
  server's data folder (an iPhone or iPad keeps the same store in its own). Every assistant response in them counts, a sub-agent's under the
  conversation that ran it, with what a conversation's own usage sums hold
  beyond its responses, tokens and cost, as one more, dated at its newest
  compaction. Pi Durable saves each of its compaction summary calls in its
  store as it returns, counted at its own time, and what the sums hold beyond
  those too. Channels record each call they make outside a conversation (memory
  extraction, compaction) in their store too, as the provider
  answers. A channel's chat is filed under its chat on the machine that reads it.
  A store is read a page at a time, each from the place last saved.
  A channel that moves to another machine takes its part of the place its old
  machine had counted the store to, after one last read; the new machine
  counts only what lies after it, and the old one nothing more of it. The
  calls a channel made outside its conversations stay counted where they were
  made. A
  purge reads the store first, and is refused when it cannot. A turn
  writes no usage of its own.
- Only counts leave a history: the harness, model, time, tokens by kind, the
  model calls, the cost when the harness records one, and the harness's own
  session identifier. No text, path or credential is read into the library.
- Every response read is kept for good in a local table, `usage_responses`,
  by the harness's own identifier, so a response read again from any copy of
  any history counts once. It takes the counts of its fullest observation (a
  streamed message's final line) and the session, model and time of its
  earliest (a copy is made after what it copies), in whatever order the
  histories are read. A Codex response that older releases record only as a
  `token_count` event is one when the thread's running total moved and the
  event does not restate a `token_usage_record` or, as a file's first total,
  the usage of the thread it was forked, resumed or spawned from; it is
  known by a digest of its counts and the running total, which a forked
  thread's copy keeps although the copy is stamped with the fork's time,
  and, for a thread's first response, whose total is its own counts, of the
  turn its rollout names too. A `token_count` restates a record only within
  the record's turn.
- The synced rows, `usage_hours`, are worked out from that table: one per
  machine, harness session, model, hour and whether the history says Woven
  Matter made it, holding the sums. Each row a save changes is written again
  in place, in the same transaction, by the owning machine only; a row is
  never deleted. So reading the same history again, in any order, gives the
  same rows.
- The server reads each history on from where it stopped, at start and
  every ten minutes, and soon after a Woven Matter turn with a harness that
  keeps its own history ends: at most once a minute for such turns, after
  the read in progress if there is one. Its place is kept in a local table, keyed by a digest of
  the path, with a digest of its first line and of the bytes just before the
  place; a history whose first line or those bytes changed is read again
  from its start, which counts nothing twice. A file is read to its end a
  chunk at a time, each chunk saved with its place, and a compressed one is
  decompressed as a stream read a piece at a time. OpenCode's place is the
  last message read, which must still be in the database; each read takes
  in the hour before it again.
- A pass of about twenty seconds first reads on the histories that grew,
  for at most half of it while others wait, then those not yet read to
  their end, newest first, for the rest; while some are left the next pass
  follows at once, the unfinished first. A machine's first read so shows
  the last day first, then the week, the month, three months and the rest,
  and the server logs each of those once as it is reached.
- Every history may have been written by anyone. A line that is not what its
  harness writes is skipped; a file that cannot be read (it fails to
  decompress, or the database is locked or corrupt) is passed over until it
  changes or a day has passed, keeping what was saved from it. A read is
  counted in the history's row before it begins and the count cleared when it
  ends, so one open when the server dies is read again at the next start, and
  one open at two such ends in a row is passed over the same way; a normal
  stop ends the read after the chunk, or OpenCode's page, in progress and
  counts nothing. Counts are held below a trillion per response, and a time
  outside the years 2000 to 2100 is no time.
- Usage syncs as these per-hour sums, so a range that begins or ends inside
  an hour takes or leaves that hour's sum by the time of its newest
  response. The page asks for daily usage by the days of its own time zone;
  those days are exact for zones whose offset from UTC is a whole number of
  hours.
- Subscription limits are not stored. Each server reads, when asked, the
  limits of the accounts signed in on its own machine, in Woven Matter or in
  a harness, from the provider. The Limits page asks every machine it reaches
  and shows each account once, by the provider's own identity for it, with
  its newest reading and the machines it is signed in on.

## Usage statistics

Anonymous usage statistics are sent by servers, never by the UI. A server
counts a person as active when a deliberate request from a UI connection
succeeds. The UI tells its own server only what the server cannot see: the
app opening and the updater's steps. The library's anonymous identifier and
the on/off choice are ordinary synced settings. Throttle times and the last
release run stay in a local table. Only a release server sends. See
[Analytics](analytics/README.md).

## The Library

On Mac the Library page switches between Vault and History. Each has its
own search and pagination. History lists the links, images and files the
person and their agents sent each other in every chat and channel chat.
It excludes notes, apps and visual replies.

- Each library keeps an index of them, `library_items`, one row per item. The
  writer keeps it in step with `session_items` in the same transaction as every
  item it saves for its own sessions, accepts from another machine, or removes
  with its session. So every machine indexes every chat it holds, the owner's
  and everyone else's, through the one sync the transcript already uses; the
  index itself never syncs. A library without the index, as after an update
  that adds it, fills it from its transcript when the table is created, as
  SQLite fills an index.
- Items come from the person's own messages and the agents' and channels' replies,
  never from a message one agent sent another, a schedule's or goal's prompt,
  tool calls or notices. An image or file is an attachment, in the content
  store by digest, on either side's message. A link is an `http` or `https`
  address written in the message: a Markdown link or image, a reference
  definition, an autolink or a bare URL, outside code, on neither the machine
  itself nor a name reserved for examples. A path in text is never an item.
- `library.items` reads the index with any of the filters combined (sender,
  place, runtime, kind, time, words) and a page at a time.

## Vault

Vault holds web links and files a person explicitly saves. Each row of
`vault` has an identifier, title, note, capture time and either a web
address or an attachment (file name, MIME type, size and digest). The app
puts the original file, up to 25 MiB, into its server's content store before
saving the row. Only a copy prepared as a message attachment is resized.
A computer fetches missing files on demand. An iPhone or iPad hands locally
saved files to each linked computer alongside its chat attachments.

The portable core handles saves, edits, deletion and paged search on every
host. Saving the same address or file digest again on a host that has it
keeps the existing title and note and brings the item to the top. Two hosts
saving a new item while apart can each add a row. Deletion spreads by the
usual marker.

On Mac a Vault item opens inside the current Vault view. Files use Quick
Look. Opening a link creates a temporary page in the Mac's Woven browser
profile. The page belongs to the item view and stays out of the workspace
and synced tab list. Web links the person opens in a new window load in
the same preview. Unsolicited popups stay blocked. Only Ask agent prepares
a chat draft.

The Mac and iOS share extensions accept a web URL, text containing one,
or a file. They publish a link request or a directory containing the file
atomically to the app group's inbox. No extension has the library or a server connection.
The app watches that directory and checks it when connected, on return to
the foreground on iOS and when Vault opens. It hands each request to its
own server and removes the file after success. Failed uploads stay queued.
The person can discard a share the app cannot read. Only the app reads
file dates and removes abandoned staging directories older than a day.
The capture identifier stays with a request across retries. When a save matches an existing item,
the receiving library keeps just the duplicate capture ID locally in
`vault_receipts`. A retry after deletion cannot restore the item. Debug
and distribution apps have separate groups, as does each Mac development
instance.

The Vault tool group offers `search_vault` and `read_vault_file` in the core
catalog, including chats on iPhone and iPad. Search covers saved metadata.
Reading a file requires its live Vault item ID. It returns a supported
image up to 3 MiB, UTF-8 text or chunks of the original bytes. On Mac,
iPhone and iPad, ImageIO can also make a PNG preview of larger images
and formats such as HEIC. Raw reads always return the original bytes.
Saving a link does no network lookup. An agent needs access to the
original site to read anything beyond the saved context.

## Projects and the sidebar

The library's `projects` table holds the sidebar's projects: a name, a pin,
a place in the order and a default device. Its `folders` table holds each
project's folders: a directory on one machine, which belongs to that machine
and is created by the server of the machine that will own it. A chat belongs to
a folder, and through it to the folder's project. A chat's project is
chosen before its first message; after that it changes only when the chat moves
(see Sessions).

On each device the folder chosen last is the project's current folder there,
which its new chats use. A device's earlier folders stay in the project when
its folder is changed, so their chats stay in it. Linking a directory that is
already a folder in another project brings that project in, with all its
devices, chats, notes, apps and scheduled tasks. The project that joined is
kept, and a `project_joins` row points it at the one it joined. Nothing filed
in it is rewritten: its folders, notes, apps and tasks are read through the
join, so a folder or note filed in it by a machine that has not yet synced the
join lands in the target, and no edit of a folder can undo the join. On the
devices the target already had, its current folders stay current until another
is chosen. A join into a project removed meanwhile does not hold, and the
project stays as it was, with everything in it. Unlinking a device takes its
folders out into a project of their own with the same name, which records the
folders it left behind. When two devices unlink each other at once, the
project is left with no folders. A server that sees that, and sees every
folder one unlink left behind in another split, joins the first project split
from it back in, so its notes and apps keep a device; every server that does it
writes the same. A server looks only after a whole pull, so one still receiving
the folders never does it. Removing a project removes its folders; its chats,
notes and apps stay, in no project.
A folder's other directories are a row of their own, so editing them never
undoes a move. A server makes its folders, and removes their directories, one at
a time, so a directory is never linked again while it is being removed.

A library from before projects had folders of its own in the sidebar. When it
opens, each of them becomes a project with the folder's name, pin and place,
whose only device is the folder's machine, and its notes, apps and scheduled
tasks go with it. Each project takes its folder's id and stamp, so every
library makes the same rows, whatever it had synced.

Pages and sheets from earlier releases become notes the same way, keeping their
ids, stamps and version history. A page's blocks keep their reading order, a task
becomes a ☐ or ☑ line, and an embedded artifact becomes a line naming it. Notes
hold no images, so a page's images go to an app beside it. A sheet becomes a
note with its table.

The servers own all of this. `projects.list` gives each project its folders
in order (devices as they joined, each device's current folder first) and the
device a new chat in it starts on now: the default while it is online, else the
first online device, else the default. A UI draws that and reads it again when a
machine comes online or goes away. A scheduled task names a project and a
preferred device, and runs in the project's current folder on the device
that runs it.

Devices go by what Settings → Devices sets as "Appears as", a setting that
syncs, or else the machine's own name. The library names every machine it reads
that way, this one included, so a device has one name everywhere: in every page
of the UI and in what agents read. Only SSH uses the machine's own name.

Notes and apps are filed under a project: they are in the library, not on a
device.

The Inbox lists every chat and channel chat the person has not
settled, from every project. It is drawn from what the UI already reads
and has no request of its own. Settling saves the newest shown item's time
in `settled_at`, like `read_at`, and the settle action's clock stamp in
`settled_order`. The Settled shelf lists the latest settle first. A newer
shown item brings the session back. Starting a turn clears both fields even
when the turn starts without a message, so the chat leaves Working for the
main Inbox when the turn ends. While a subagent of it, however deep, runs a
turn, a chat or channel chat is under Working too, its own turn ended or
not. One pinned in the Inbox stays under Pinned. A subagent's chat is left out while
its parent looks after it (see Subagents). A pin in the Inbox is a session's
`inbox_pinned`, apart from `pinned`, its pin in its project or among its channel's
threads: neither changes the other. Settling a session clears `inbox_pinned`,
bringing it back leaves it clear, and pinning a settled one un-settles it.

Chats are listed newest first by when a message was last sent to them, by the
person, a schedule or another agent, or a turn last ended: it finished, failed,
was stopped, or was cut short because its server stopped. Nothing in between
moves a chat: its notes, tool calls and approvals do not. Several chats can run
at once and keep their places until one is sent a message or finishes.

## Notes and apps

These are documents in the library. Any machine can edit them at any time
through its own server, online or not. Conflicts follow the rule above.

An app is a live HTML document an agent builds. It has saved state, which is part
of the app's document, and it can be linked to data kept outside the library. A
project in the sidebar lists the notes and apps filed in it, beside its chats.

### App data

Woven Matter has no database feature. Data an app shows is kept however the
agent that keeps it chose: an SQLite file, Postgres, plain files, an online
service. The library holds only the app's link (`AppDataLink`, in its
document): the machine that has the data, and one executable script there that
reads and saves it. The data itself never enters the library and never syncs.

- **A request.** The page calls `wovenData`, and the UI passes the request to
  its own server as `apps.data`. The server the link names runs the script: one
  process a request, in the script's folder, with the request's JSON on standard
  input and the answer's JSON from standard output. Any other server or device
  sends the request to that machine once; it is never sent on again. A request
  names the link its app was opened with, and is refused once the app is linked
  to other data. The page
  has no other way out: no file, no network, and no script but this one.
- **Staying current.** Nothing is pushed. While an app is on screen it asks again
  every two seconds, and less often when the script is slow. An answer the
  page already has comes back as its digest alone.
- **Away.** Each server and device keeps the last answers another machine gave
  the apps opened there, beside its library and bounded for each app. An app
  opens with them at once, then asks for what is there now. While the machine
  is unreachable the app keeps showing them, and says from when they are.
  A request that is not watched, such as a save, fails with a clear message and
  is not queued. One that was sent and got no answer may have been carried out.
- **Linking.** Only a chat on the machine that has the script links an app to it
  (`dataScript`). The script then runs with the server's own access, so a chat
  whose permission mode asks the person for anything asks them for this. A
  chat or channel anywhere uses the same link with `ask_app_data`.
- **Limits.** A script has a minute, an answer fits in one message, and six
  requests of one script run at once. There is no other limit but the storage's.
- **Backup.** Woven Matter does not back this data up. Agents are told so.

## The Woven MCP

Agents reach Woven through one tool catalog, defined once in the server. Each
server offers it to the runtimes on its machine and carries the tools out. A
tool that concerns another machine (a session it runs, data it holds) is
forwarded to that machine's server. A connected Mac UI handles visible browser
tabs, Computer Use and `preview_html`. The preview renders a visual reply
in a hidden web view and returns a screenshot without saving it.

- `browser` handles both visible and background pages. The caller's server
  checks tool access first. A native tab always uses a Mac window. With a
  sending machine, ordinary `tabs` and `open` prefer that window and then
  any reachable window. For unattended work these actions prefer an
  authorized local background browser. With no window, only an authorized
  background browser can start a page. Window selection follows these rules.
  - **The Mac the person sent from.** The app names its own machine with each
    message to a session or channel. A session keeps it for the turn that
    answers; a message from anyone else that starts a turn clears it, and a
    goal's next turn keeps it. The channel runtime keeps it, in memory, per
    conversation: a chat's latest message sets or clears it.
    Each of the caller's tool calls carries it (`fromMachine`). While the app
    is open on that Mac, its window takes the call.
  - **Otherwise, the Mac used most recently.** Without a sending machine (a
    scheduled task, a message from another agent or channel, a runtime restarted
    since), or when the app is closed there or it cannot be reached, the
    server asks every machine it is linked to whether the app is open there
    and how many seconds ago that Mac last had keyboard, mouse or trackpad
    input, as that Mac counts it. Of the Macs with the app open, its own
    included, the one used most recently takes the call: a tie goes to the
    caller's own machine, then to the lowest machine identifier, and a Mac
    that cannot say ranks last. A machine that does not answer within three
    seconds is passed over. When there was a sending machine, the result's
    `note` names both and says why.

  The call is forwarded there like any tool for another machine and carried
  out by that Mac's UI. Native identifiers are shared across Macs. An agent
  lists tabs again when a window changes or a tab disappears.

  A tab a session opens with `browser` belongs to the session's machine, so
  its localhost is that machine's own: see the in-app browser's loopback,
  above. The same rule applies to channels.

  Explicit `open-background` and `background-tabs` use the caller's own
  server on Mac or Linux. Background tab IDs stay there. Each session or
  channel gets its own disposable Chromium process with its machine's
  localhost. A machine grant in Browser settings is required. Channels also
  need their own grant there, which moves with the channel. Both default off. Only a signed Mac window can
  issue grants. The server checks them again for each action. A signed Mac
  window can watch the live page and take exclusive control using the
  existing server link. Frame and input traffic is transient. Background tabs
  never enter the synced tab strip.
- `computer` and `preview_html` are carried out on the caller's own machine.
- `simulator` drives the iOS Simulators of the caller's Mac with that Mac's
  own Xcode (`xcrun simctl`). The server carries it out as the person, so a
  runtime's sandbox stands neither in its way nor in the way of the app it
  installs and launches, which runs as the person. It lists, boots (shown on
  the Mac's screen in Xcode's Device Hub, or the Simulator app), installs,
  launches, opens a URL and takes screenshots, each within 40 seconds, inside
  a harness's own limit on a tool call. A screenshot goes to the agent and, as
  with `send_file`, into its chat as an attachment on its message.
  Taps and typing go through `computer`. Channels are not offered it.

- A harness or Pi Durable starts a small local bridge, `harnesses/woven-mcp.mjs`,
  that speaks MCP over standard input and output and passes it to the server's
  tool socket, a Unix socket that only the person can open. The bridge first
  says a key the server gave that runtime in memory, so the server knows who
  is calling. OpenCode serves all its sessions through one bridge and names
  the session in each call. It offers the tools only in its Code Mode, to
  scripts, so its instructions list each tool's exact call. The channel runtime
  asks for the tools over its own connection to the server.
- On a device nothing runs the bridge. The core hands each session's runtime,
  in the app, the tools that session is offered and a call that goes the way
  a bridged call goes. A device offers the tools that need no machine: sessions,
  visual replies, notes and the rest, and goals.
- Each tool declares the shape of its result, and every success is one JSON
  object of that shape, given to MCP as structured content and as its text, so
  a script gets a value it can use and pass back: an id is named as the
  argument that takes it. A failure is an error result with text alone.
  `preview_html`, `browser`, `computer` and `simulator` put their images
  beside that object, never in it. Old transcripts keep the text their tools returned.
- The tools are in groups, and each session is offered only the groups it may
  use. A tool in no group (goals, places, `list_channels`,
  `list_channel_groups`, `render_html`, `preview_html`,
  `send_file`, `simulator`, `request_secret`, `use_secret`, `watch_pull_request` and `unwatch_pull_request`) is
  always offered to sessions. Channels can call only tools intended for them.
  The synced setting `channels.wovenTools` stores **Give channels Woven MCP**,
  shared tool groups and each channel's access and overrides. By default,
  all groups except Computer Use are enabled. An unreadable setting denies
  all tools. The channel's server checks access on every call and tells
  the runtime to refresh tool lists when settings change.
  Sessions a channel starts use that machine's new chat defaults for any
  choices it omits. A channel's visual reply is previewed and stored as
  written, without reading files from the machine's disk.
- Agents outside Woven Matter on that machine can use the same bridge without a
  key, only while the person turns that on, and only with the groups chosen
  for them.
- Sessions and channels alike start (`start_session`), steer (`send_to_session`),
  change (`configure_session`) and stop (`stop_session`) agent sessions on any
  machine. Each call runs on the session's owner. Only the launching chat,
  or for a channel the chat that took its place (see Subagents), may change or
  stop it. Message authorship never grants that authority.
  `start_session` returns once the caller's machine holds the new session, so
  the next call can name it. A session moves only itself (`move_session`),
  once the person agrees.
- Every session's model, thinking level and permission mode show with it
  (`list_sessions`, `read_session`), from its synced row. `list_models` asks
  the owning machine what each runtime offers there, as its picker does, and
  what a new session would start with. A caller names a choice by the
  runtime's id or its name, and the thinking level also as the reasoning or
  effort level; the owner checks it against what the runtime last reported.
  `start_session` saves the choices with the new session, so its runtime opens
  with them, names them again against what the open runtime offers, and fails
  before its first message when the runtime does not take one, deleting the
  session while nothing was said in it; each choice not made is the new-chat
  default. `configure_session` is the picker's own change: during a turn it
  applies by the next turn at the latest. Either says what the runtime runs
  with after a refusal, since a runtime applies each choice on its own. A
  caller's choices are never what the runtime was last used with
  (`lastChoices`), which only the person's own choices and sessions set.
  `list_models` shows a session's own fields only to a caller that may read
  conversation history. Messages from sessions and channels are saved under their
  names. When a channel starts or messages a session, the item author also carries
  its chat id and thread title, when present. The receiving agent sees the channel
  and any thread it wrote from.
  Each session host keeps the latest destination per channel in memory, loaded
  from its saved messages when it opens.
- A session started by a chat reports its requested turns by default (see
  Subagents). The chat may use `wait_session` (30 seconds unless set, at most
  45, which stops nothing when it runs out). Both chat sessions and channels
  may use `answer_session` for sessions they manage. For a chat session,
  `read_session` also says what a session waits on, whether it waits on
  its own subagents, its last turn's result, its parent and its subagents,
  and `start_session` says what to do next. The tool descriptions do not
  teach the workflow, and `start_session` tells a channel its result comes to
  it; the instructions for chat sessions teach the rest.
- A session started by a channel reports requested turns automatically
  when reports are enabled (see Subagents). Other sessions reply with
  `message_channel` to the last chat the channel wrote from, falling back
  to its main chat if the thread was deleted or it never wrote.
  A caller can instead choose an existing thread (`threadID`) or the main
  chat (`mainChat`). These choices are mutually exclusive and an invalid
  explicit thread is refused. The result names the chat as `conversationID`.
  The channel's chat saves the message as from that session.

## The MCP gateway

The person sets up other MCP servers once, in Woven Matter, and every agent it
runs gets them, whatever its harness. Agents never connect to them directly.

- The servers are in the synced setting `mcpGateway`, with one switch for all
  of them: by URL (Streamable HTTP) or by a command, each with its headers or
  environment, which may name `${NAME}` variables of the server's
  environment (a command's arguments may also name its own values). A value
  marked secret and a server's OAuth client secret are sealed for every
  machine (`mcp-gateway.values.<name>`), never come back to a UI, and serve
  only the address, or the command with its arguments, they were entered
  for, as each machine resolves it. Only the gateway's own
  requests write that setting and those secrets.
- Each session is given each server under its own name as a stdio server: the
  same bridge as the Woven MCP, with a key of its own for that server. The
  server of the machine the session runs on relays the bridge: it starts a
  command server itself, in the session's folder, or reaches a URL server
  with its headers and Woven Matter's sign-in, added on that last hop. A
  session gets the list of servers as it is when its runtime opens; the relay
  checks each message against the gateway as it is then, and ends once its
  server is turned off, removed or changed. OpenCode, one process for every
  session, gets the list as it is when that process starts, and starts its
  command servers in the home folder.
- Every channel gets the gateway's servers too. The channel runtime asks for their
  tools over its own connection to the server, as it asks for the Woven
  tools, and again whenever the gateway or a server's tools change; the
  host's server is their MCP client, through the same relay, with command
  servers started in its home folder.
- Woven Matter signs in to a URL server itself (MCP authorization: resource
  and server metadata, client registration or the client given, PKCE). The
  browser returns to a listener on the Mac it was started from, so only the
  UI on that Mac starts it. The tokens are sealed for every machine
  (`mcp-gateway.token.<name>`), so one sign-in serves every machine; any
  server refreshes them, and a sign-in serves only the address and client it
  was given for. The setting names each server's current sign-in, which a
  refresh never writes, so a sign-out or a new sign-in outlasts a refresh
  another machine saves later. A configured client secret goes only to the sign-in server
  the person names, or else one on the MCP server's own origin. The relay
  never follows a redirect and sends credentials only over HTTPS, or HTTP on
  the same machine.
- **Found in your agents** lists the servers Claude Code, Codex, Grok Build
  (Cursor's file) and OpenCode load from their own config on that machine.
  Adding one copies it; `${NAME}` references come along, and values the file
  writes out, credential-looking URL parameters and arguments among them,
  are entered again as secrets. Woven Matter never changes those
  files.

## Scheduling

Each server has one scheduler. Scheduled tasks, timers and wake-ups are entries
in `schedules`. A timer or wake-up belongs to its chat's machine, and only that
machine's server writes and fires it. One of a channel's chat belongs to the
channel (below). A scheduled task belongs to its project and runs only on the
project's devices: its preferred device while that is online and one of them,
else the first of them online, in the order they joined it. A linked machine
counts as online even when its library cannot sync. A new or edited entry counts
its occurrences from when it was written, so every machine works out the same
ones.

A server that has just started, or woken from sleep, runs no task until it has
pulled afresh from every machine it can reach. Before taking over a task, or
catching up on a shared task due before it started or woke, it checks again.
It looks at the tailnet twice, giving links 15 seconds each time to connect.
Each address must have a link past its initial pull or a fresh failed attempt.
If discovery fails or a link is still unaccounted for, the check repeats. A
busy session's retry belongs to the same run and needs no new check.

Before running a task's occurrence, a server claims it from each other online
device of the task, so of two that took it at once the one with the lower
machine identifier runs it. It then records the run in `schedule_runs` before
it starts, checking again for claims and runs that arrived while it waited.
A recorded occurrence cannot be claimed again, and every machine moves past
an occurrence another has run. On each device a task continues its own session
there, unless it starts a new one each run, or that session now runs another
harness than the task's (it was switched), when the task starts a new one with
its own. An entry that came due while the machines that run it were off fires
once, late, when one is back. No occurrence fires twice, unless the devices
that could run it cannot reach each other at that moment.

A channel's agent uses the same schedule tools, when its **Timers** and
**Scheduled tasks** groups allow them (either one also lists and deletes both
kinds, as in a chat), and the same entries. Its timers and wake-ups prompt the
main chat or thread that set them, through the channels runtime, as a message
that says what sent it. One that finds the chat in a turn, or the runtime not
running or not answering, is tried again a little later, and holds up no other
entry. A runtime that gets to one more than ten seconds after it was sent
refuses it, so the scheduler, which stops waiting shortly after that, can look
again at whether it is still to fire and send it again, ever less often while
nothing answers. A repeat adds nothing while the one before may still be taken,
and at most ten of one timer's can hang in the runtime. The runtime takes each occurrence once by a delivery id
made from the entry and its time, which it keeps with the message itself, and
says since when it has it; the entry moves on only after that, from the later of
that time and when it was due, so neither a lost answer, a restart, a move nor a
clock that is off loses or repeats one. A one-time entry is deleted only if it is
still as it was sent. While the
channel or chat is in the Trash, or the channel may not use Timers, a timer
waits, and then fires once, late. Such a timer is the channel's, and names no
machine: it is listed with the machine and chat the library names, and any
machine may write or delete it. Which machine fires it is for the runtimes to say,
as the library's record can be behind. A server sends a due timer to its own
runtime when it has saved the channel's chats itself, which a move deletes on the
machine it leaves, and no move holds the channel there. A move given back holds it
on the new machine until the copy there is removed, whatever machine the library
names: the runtime does not open that copy when it starts, and nothing it says is
saved. The new machine removes nothing before it has saved that it gave the move
back, and does not answer that it did, unless a restart left the move: it then
answers so, and if it could not save it, the copy stays, closed, until the server
or the runtime there next starts or another move begins. The runtime takes a timer only
if it runs the channel, and refuses one for a channel in the Trash, stopped for a
move or not on that machine, in the same commit that would add it. If the channel
is stopped just after that, the answer is still that it was taken. A refused timer
stays due, and is sent again when the runtime announces a change or a minute later.
So a move changes no timer. Its switch sends the new machine what sync may not have
brought it yet, as synced rows with their own stamps: the latest deletions, and
as many of the channel's timers as one piece of a move holds, the latest first.
It also says when each last fired, which is the machine's own to know. Nothing
of this can stop the move, and the new machine then needs the old one only for a
timer that neither sync nor the switch brought it. A timer goes with a channel
recorded as deleted, or a thread that is (`deleted_channel_threads`), and is never
sent to another chat instead; one whose chat is only not known here stays due. A task a channel creates runs in a session of its own,
as any task does.

The Scheduled tasks page lists every task and lets the person create, edit and
delete them. A session a task starts names the task, so for a task that starts
a new session each run the page lists those sessions.

## Channels

Everything says **channel**: the UI, prompts and tools (`message_channel`,
`list_channels`), and the code, wire names and storage (the `channels/`
runtime, the `channels` and `channel_chats` tables, the `channels` runtime kind
and `channel:` session IDs).

Each channel runs on the machine named by `channels.machine_id`. The person
chooses it at creation and can move channels individually. A channel’s
`create_channel` starts another on the same machine. Each server starts one
Pi Durable channel runtime when it first creates or receives a channel and
keeps it for all its channels.

- A UI follows each machine's server for that machine's channels, and talks
  to a channel through the server of the machine it runs on. A call about a
  channel that reaches another server is sent on to the channel's machine,
  once: a server never sends on a call another server sent it. A call that
  names no channel runs on the machine it was sent to.
- What every channel shares is the library's, not a machine's: the runtime's
  settings (model profiles, models, memory extraction), the person's name and
  account notes are the synced setting `channels.settings`, which the runtimes
  write. Profiles and the name apply at once; the rest at a runtime's next
  start or a channel's next open. A profile's speed is kept as the person set
  it on every machine, and each runtime applies it where its own machine's
  sign-in offers it, read as Pi Durable's chats read it: to the main model or
  the fallback in its place, and Standard to everything else. The sidebar's
  groups and order are
  `channels.layout`, which the app writes, and any server for the channel group
  tools (`list_channel_groups`, `set_channel_group`, `create_channel_group`,
  `rename_channel_group`, `remove_channel_group`). Those run on the caller's own
  server, for every machine's channels, whether or not the app is open or the
  channel's machine is online. A server reads, checks and writes the layout in
  one transaction, and changes nothing while part of what is stored cannot be
  read. The app saves what the person did, not the layout it shows
  (`ChannelsLayoutEdit`), with the value it was made on (`replacing` of
  `settings.set`): when the layout changed meanwhile the server writes nothing
  and answers with the stored one, and the app does the same again on that.
  It is one synced setting, so of two changes made on machines that have not
  synced, the later one stays. A runtime that kept them on its own
  machine in an earlier release saves them there once. The icon the person
  gave a channel, a Lucide icon's name, is a setting of its own,
  `channels.icon.<channel>`, which the app writes: it is the same on every
  machine, stays through a move and never reaches the runtime. Purging the
  channel unsets it.
- Earlier releases gave channels another name, and used it in their tables,
  identifiers, settings, the records the runtime keeps and the folders. On
  every start, before anything opens them, the server converts what they saved
  to the channels' names: first, in the data folder, it stops any runtime an
  earlier release left running and converts the runtime's store in place, in
  one transaction, before moving it to `channels/`, so that path only ever
  holds a converted store; then the library as it opens, in one transaction
  that keeps every stamp, so machines that synced convert alike and have
  nothing to send each other. Each step does nothing when there is nothing to
  convert and is safe to repeat after a crash. Until the folder is converted
  (its store is still in use, say) the channels stay off with the reason as
  their status, nothing is started in their place, and the server tries again.
  The app converts the sidebar's own preferences the same way as it launches,
  and keeps opening the Settings link channels sent under the earlier name
  (`wovenmatter://settings/bots/profiles`), since a channel may copy it from
  its history. Only `ChannelsConversion.swift` and the app's
  `ChannelsPreferenceConversion.swift` and `WovenAppLink.swift` know the
  earlier names; the names of what earlier releases installed stay where they
  are cleaned up, in `ChannelsHost.swift`, `LinuxInstall.swift` and the
  runtime's `carry.ts`. Going back to an earlier release afterwards is not
  supported.
- Earlier releases ran channel tools in a container engine. When its socket is
  still there, the runtime copies each channel's `woven-bot-<id>-workspace`
  volume into the channel's folder and removes that volume and its containers.
  Once no channel's volume is left, it removes the engine's other containers,
  volumes and images and marks the engine emptied. The server then removes the
  engine itself: on a Mac its VM job, disks and sockets; on Linux the root
  `woven-bots-engine` service, by its own uninstaller, where sudo needs no
  password. A copy that fails, or an engine that does not answer, keeps the
  rest for the next start. A machine that never had channels removes it at once.
- Earlier releases had a Forum. The servers delete its chats from the library.
- Opening a live channel chat subscribes once and returns its newest page.
  The first raw entry on that page gives the boundary for the next read
  (`conversation.history`), including when no entry on the page is visible.
  Each read goes strictly before that entry, so new replies cannot shift the
  boundary. A thread stops at its own beginning and shows its origin separately.
  While the machine is away the UI pages the saved session by sequence instead.
- Channel chats are saved to the library like every other transcript, so they can
  be read when their machine is away. A visual reply a channel shows in its own chat is
  saved there as a `visualReply` item in place of its call. Its HTML is stored
  once, in the content store, and a channel's new machine fetches by digest
  what it does not hold as the items arrive.
- A chat message can carry files the person attached, within a session's
  limits, prepared as a session's are and put in the content store of the
  channel's machine as it is sent, where they stay. An attached note or chat is one of
  them, made into a file by the app as it is for a session. The runtime reads each by digest through
  the server (`content.file`) and gives the model what a Pi Durable chat gets:
  an image as an image, a text file as its text, any other file by its path in
  the store, which the channel's tools read. Text files past 100,000 bytes in
  one message go by path too, so one cannot fill a channel's context for good. The message's entry
  keeps the references, which the chat shows and the library saves as the
  message's attachments, never the text or path given to the model. The saved
  message has a reference in place of each path; every model request, the
  summarizer's too, puts in the file's path on the machine the channel is on, or
  says it is not there yet. A stop or a move does not wait for such a lookup. That is only for files attached in the conversation or
  inherited by its thread: a reference anyone quotes from elsewhere stays text. A stop, or the
  deletion of its thread, also drops a message whose files are still being read.
- The app gives each message it sends an id (`clientId` of `message.send`), which the
  message's entry carries. It shows the message faded, with its files, until that entry comes:
  while the channel works, once its running tools finish.
- A channel has Pi Durable's checklist tool (`default-agent/src/checklist.mjs`,
  which both run). The runtime sends the running turn's checklist as a `plan`,
  apart from the entries, and reads it back from the transcript for whoever
  opens the chat part-way. Its turn's end clears it.
- A channel hands the person a file from its folder with `send_file` too. The
  runtime reads it as the channel's tools do, and sends its bytes with the call;
  the server makes the same `Attachment` from them and returns it with the
  call's result. In a channel's chat or thread it is the channel's message with that
  attachment.
- A channel's items are a session's kinds, saved through the same writer: messages
  (one from another session under its name), the model's thinking, tool calls
  with their input and output under the same cap, visual replies, failures and
  stops as notices. Their usage is read from the store of its machine.
- Channel chats use the session’s synced read state. Running turns are
  live state. Only the channel’s own turn counts, excluding subagents
  and background work; the Inbox adds its subagents’ turns itself. The runtime broadcasts `runs.changed` per channel
  and returns its active turns with `runs.list`. On connection the UI
  requests the list and keeps updates received while waiting. It clears
  that machine’s running indicators when the runtime disconnects.
- A channel's `message_channel` tool names its sending chat in the message and saves
  its identity with the input in the runtime's native transcript. A channel can
  explicitly choose an existing thread (`threadID`) or the target's main
  chat (`mainChat`). These choices are mutually exclusive. By default, the
  runtime looks in the current chat's own entries for the most recent message
  from the target channel and replies to its sending chat. If there is no such
  chat or the thread was deleted, it uses the target channel's main chat. A
  channel on another machine is messaged through the servers, and the reply
  goes back the same way. Channel-to-channel round and rate limits apply to every
  destination. The person creates channel threads by forking a message in the
  chat.
- A channel's thread is titled from its first message the way every chat is:
  the runtime asks its server (`titles.generate`), which uses the title
  setup of Settings → General. With titles off, a thread keeps no title until
  the person names it. Profiles hold no title model.
- A channel's tools (shell, read, write, edit) run on its machine as the person,
  the way a session's do, starting in the channel's own folder. Nothing isolates a
  channel from the rest of the machine. The runtime gets the same environment as a
  session, GitHub access included.
- Making a channel makes its folder, named after it, in `Channels` in the
  server's folders root, where new projects' folders are made
  (`~/Woven Matter/Channels` unless `--folders` names another root), so a
  channel's folder is never mistaken for a project's. The runtime records it with the channel. A
  channel that has none (an earlier release's) gets one when it next opens.
  Purging a channel removes its folder, and moving it away removes it from the
  old machine; only a folder directly in `Channels` is ever removed.
  The runtime's database (its channels, chats, memories) is in the server's
  data folder (`channels/`); what runs the runtime (sockets, logs, which channel a
  move holds) is kept outside it. Work a restart or a move interrupted goes on
  once the server is connected, or after 20 seconds: its files and credentials
  come from the server.
- **Moving a channel** takes one channel to another machine, in this order:
  its machine stops the channel (running turns are interrupted; Pi Durable
  picks them up wherever it starts next); writes out its rows and its folder
  and sends them in pieces, each checked by digest; the target starts its own
  runtime if it has none, reads the channel in, makes it a folder of its own
  in its folders root with the files it had, starts it and confirms its
  library holds every chat of it; the target writes itself as the channel's
  machine; the old machine removes its copy. Any failure before the switch
  leaves the channel where it was: the target removes what it received and
  the old machine starts it again and ends its open chats, which the apps open
  again as they are now. Each side records its step, and a channel
  a step holds is not opened when the runtime starts, so a restart ends in one
  of those two states and never runs it on both. One move runs at a time on a
  machine. Sign-ins that are per machine are made again on the new one.
- Until the switch, the old machine asks the target how it stands every few
  seconds. A target that hears nothing of the move for a minute gives it
  back. An old machine that cannot reach the target starts the channel again
  only once the target has said it gave the move back, or 90 seconds after it
  last asked it anything else. Once the target has begun to switch, nothing
  gives the move back, and an old machine that lost the reply waits for the
  target's answer. Before the switch the target saves the channel's chats but
  not its row, and a server saves nothing more of a channel whose row names
  another machine.
- A channel's new machine saves its chats under sessions of its own, under a
  stint new each time the channel arrives, and carries over what the person
  set on the old ones: title, Trash, project, pin and read state. Deleting a
  thread deletes it in the runtime, which records that first: from then on it
  refuses messages to the thread and stops its work, again when the channel next
  opens, here or where it moved, if that was cut short. The deletion does not
  wait for the work to stop. The runtime names the channel's deleted threads to
  the server, each with the time it was deleted, on every connection and
  whenever they change. The server deletes the copy it has of any, so none comes
  back or is left behind, and records the deletion once in
  `deleted_channel_threads`, by channel and conversation, as the thread's session
  is another on each machine. A library that knows of a deletion holds no copy of
  the thread: those it has go, and one that comes later, from the runtime, a move
  or another machine, is not saved. A channel chat's session id ends with its
  channel and conversation, so this needs no other row and the order does not
  matter. Purging the channel keeps the record; the runtime first saves what the
  library lacks, and refuses the purge when it cannot or when the channel's
  deletions changed meanwhile. The deleted threads, their times and
  the delivery ids of reports go with a channel that moves. A machine that
  receives a channel refuses to delete its threads or to purge it until the move
  is committed: a move given back could not take that back.

## Sign-ins and secrets

- A running chat can call `request_secret`, a channel's main chat or thread
  too. Only the card description is live prompt state. The UI submits values
  directly to the session owner with `SubmitSecret`, or to the server of the
  channel's machine with `AnswerChannelSecret`. They never travel as a prompt
  answer, a chat message, a runtime event or an argument to an agent tool.
  Stop, timeout, decline and turn end close the prompt. A retry key lasts for
  that turn.
- A channel's cards stay in its machine's server. The channels runtime
  never hears of a card or its value, only the tool's result, and neither
  `ChannelsCall` nor a Woven tool can answer one. As with a chat's card, the
  server takes the word of a program running as the person that it is their
  app. Every app that follows the channels shows the card in the chat that
  asked; the first answer closes it for all.
- A channel's card belongs to the turn that asked, which the runtime names on
  each Woven tool call. The runtime says each turn's end itself
  (`turn.ended`), apart from which chats are running, as those can show two
  turns in a row as one. The server marks a turn over as it hears of a Stop,
  its end, any Woven call of a later turn of the chat or the runtime
  stopping, in the order of the runtime's messages, so a request still on its
  way then opens nothing. A call of an earlier turn ends nothing. An app drops a card with the connection it came over, and answers
  only over that connection.
- By default the owner keeps a value in memory for at most 24 hours.
  Only that session, or that one channel chat, can call `use_secret` with the
  returned reference. Moving or deleting the channel, or deleting the
  thread, closes its cards and drops its references.
  The owner removes it before trying the approved operation, even on
  failure. The operation is fixed before asking. A Mac can import the
  selected PKCS#12 bytes into Keychain. A local UI can approve saving a
  secret to an existing MCP gateway field through the gateway's save
  request. Its normal sealed sync and destination checks apply.
- Explicit file delivery instead returns paths to owner-only files outside
  the workspace. Processes running as that user can read and copy them.
  The owner schedules removal after 24 hours and resumes cleanup on start.
  No reference can be exchanged for a file.

- Harness CLIs keep their own sign-ins on each machine.
- Subscription sign-ins (ChatGPT, Claude, Grok) are per machine: each is the
  sign-in of the harness installed there that owns it (Codex, Claude Code,
  Grok Build), kept where that harness keeps it. They are never in the
  library. Subscriptions & API Keys and the harness's agent page show the
  same sign-in, and a change on either is a change to the harness.
- The Claude subscription is the sign-in of the Claude Code installed on that
  machine, for Pi Durable and channels alike. The server keeps only a marker for
  it, which follows what Claude Code reports whenever sign-ins are listed,
  and shows the account Claude Code names. Signing in or reconnecting runs
  the Claude Code harness's own `claude auth login`, with its link and pasted
  code shown in the app, so it works on a machine without a browser; Remove
  runs `claude auth logout`.
  A Claude API key is the separate Anthropic provider, which never runs
  Claude Code.
- The ChatGPT and Grok subscriptions are Codex's and Grok Build's sign-ins.
  Signing in runs the harness's own sign-in, its link shown in the app, and
  a sign-in that is cancelled, fails or expires leaves the harness's sign-in
  as it was. ChatGPT's is Codex's app server sign-in (`account/login/start`),
  never `codex login`, which deletes Codex's sign-in as it starts. Asked for
  from the Mac's own app it is the browser sign-in, whose page returns to
  Codex on that Mac; from another machine it is the device code sign-in with
  a one-time code (the browser sign-in is refused there), and a refused or
  expired code names ChatGPT's setting that allows it. Grok is always the
  device code sign-in (`grok login --device-auth`), which keeps Grok Build's
  file until it succeeds. Remove runs the harness's logout. The server reads the
  current access token from the harness (Codex through its app server, told
  to use OpenAI's models so another configured provider cannot hide the
  sign-in; Grok Build from its sign-in file), keeps no copy, and gives it to
  Pi Durable and channels in memory without a refresh token.
- Only the harness renews a borrowed token. When one nears its end the server
  asks the harness to renew it in the background, one renewal at a time, and
  hands out the token it has while that lasts. Only a request with no token
  to use waits for the harness, briefly, and only a request for that
  provider: Pi Durable and channels name the provider they need, so an API key
  never waits on a harness. Pi Durable and channels ask the server again and never
  renew one themselves. Runtime statuses use the last reading; the sign-in
  list asks the harnesses again. A sign-in shows as ended, to sign in again,
  only when Codex, asked to renew, has no token, which it does only when
  ChatGPT refused the renewal. A harness that does not answer, or a token
  not renewed (offline, or Grok Build, which never says why), shows as not
  checked, to try again or sign in again. Each renewal and failed renewal is
  written to the server's log with the new token's end, never the token.
- API keys for Pi Durable and channels, and the GitHub SSH key and access token,
  sync. Each is sealed separately for each machine with that machine's public
  key, so only that machine can open its copy.
- Local model servers with a Tailscale IP address or a full `.ts.net` name
  sync across Macs, Linux machines, iPhones and iPads. A short HTTP name
  that resolves to a single Tailscale address is saved by that address.
  Other addresses, including loopback, stay in the machine's private store.
  Each host publishes its saved tailnet servers under their existing
  provider identifiers. The desktop server listens before doing this and
  retries if DNS or private storage was unavailable. Each server has its
  own row. Each model's context window and output override sync separately.
  A background check writes only the catalog and keeps the last one if
  this machine cannot reach a shared server. Removing the server removes
  the catalog, overrides and sealed keys.
- Each model server key is sealed for every device and bound to the server
  and its URL. Replacing a key selects a fresh set of sealed copies. When
  another device joins, any holder of the current key can seal a copy for
  it. An iPhone or iPad keeps its private key in its Keychain and publishes
  the public key in its device row. Only model servers use it. The other
  shared secrets still go only to Macs and Linux machines.
- Each server offers a private socket that signs with the GitHub SSH key.
  Agents never receive the key file.
- Agents reach GitHub with the usual commands. Each server puts `gh` and `ssh`
  launchers first on its children's `PATH`. Plain `ssh` reads Woven's
  configuration, which sends github.com to the socket and leaves every other
  host to the person's own settings, as git does. Channel tools get the same environment.
- The in-app browser's sign-ins sync while the synced setting
  `browser.signInSync` is on (it is unless turned off). Each cookie is sealed
  for each Mac and each Linux machine granted background access, as an API
  key is, in `browser_cookies` under a digest of its domain, path and name.
  Background workers receive opened cookies over private pipes. Linux
  refuses the cookie RPCs. Only a Mac's own window may use those RPCs and
  each request carries a key the server
  keeps in the Keychain, which gives it only to this same signed program,
  never to another program of the same user. Chromium keeps them in memory.
  Turning sync off clears what is shared. Loopback cookies never leave
  the browser profile they were set in. See
  [the embedded browser](design/embedded-browser.md).
- The same socket gives GitHub CLI and Git's HTTPS credential helper the
  GitHub token when they run. The server checks access on the machine. The launcher supplies
  `GH_TOKEN` to the GitHub CLI process, and Git receives the token over its
  credential helper pipe for HTTPS requests to github.com. A process with
  permission to use the socket can read the token. Woven writes no token
  file and never supplies the token to a model provider.

## Mac specifics

macOS grants permissions to the signed app. So the server, although it is
separate code in `server/` and a separate process, is started from the app's
own signed program. The person grants each permission once. See
[Mac access](MAC_ACCESS.md).

The app runs that program with `--server` as a per-user launchd agent, which
it loads with `launchctl bootstrap` and starts with `kickstart`. Quitting the
app leaves the server and its sessions running. macOS credits the agent's
background activity to the app that loaded it, so after a quit the Dock shows
Woven Matter as running in the background. Choosing **Stop Running in
Background** there, or turning the app off under Background App Activity in
System Settings, stops the server and whatever it is running. Opening the app
starts it again.

The server gets its release from its own bundle. The launchd job stays the
same across releases. The relaunched window asks the old local server to
restart before subscribing. If an update installs on quit, the server can
also notice the new release on disk. Both requests go through the same
server control so only launchd replaces the process. When the job itself
must change, the app waits for launchd to unload it before replacing the
file. A window reopened during that wait can finish the change. The window
shows the workspace once it has read the first project and chat lists.

The app updates through Sparkle. Another Mac's UI can ask this Mac's server to
update it (`UpdateApp`): the server opens the app if it is closed and hands the
request to it, and the app downloads the newest release, installs it with no
window and relaunches. A Linux machine's server is updated by a Mac's server
over SSH, to the release that Mac carries.

## Development

`scripts/build_and_run.sh --instance NAME` builds the app and starts it with
its own bundle identifier, data folder and server. It never reads or changes
the data of an installed app. Its server stays off the tailnet and never asks
Tailscale, as does a debug `woven-server` not told where to listen.

- `--loopback PORT` opens it on `127.0.0.1` alone, to programs on this Mac.
  This is what the Simulator connects to, and how two instances link
  (`tailnet-peer-ports` in the data folder). Only debug builds have it, only
  for a named instance. A debug build in the Simulator connects to it when
  launched with `WOVENMATTER_CONNECT_LOOPBACK`, and then reaches nothing else:
  it has a data folder of its own, and saved, listed and entered addresses
  count only on `127.0.0.1`. Launched without it, only tailnet addresses count.
- `--port PORT` puts it on the live tailnet on that port. Use it only to try
  something with another computer, a real iPhone or iPad, or Tailscale itself.

## Tests

The test suite is small on purpose. A test earns its place by covering
behaviour that would hurt if it broke: sync converging, a transcript being
saved once, an owner being the only writer, a session surviving a restart. One
test per behaviour, at the level where the behaviour lives. No tests for
removed features, for wording, or for how code is arranged. Tests use a
stand-in runtime and never call a provider. They use a stand-in tailnet and
never ask the Tailscale of the machine they run on. `scripts/test-changes.sh` runs
them.
