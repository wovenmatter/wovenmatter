# Embedded browser and Computer Use

For the browser's controls, see
[Notes and data](../guide/notes-and-data.md#browse-beside-your-work). Permissions
are in [Mac access](../MAC_ACCESS.md).

## Ownership

`WorkspaceAssetSession` keeps a tab strip per primary chat and owns the pages
above the view hierarchy. Switching chats, resizing or hiding the pane never
destroys a page. Selection and visibility stay with each strip on this Mac. `AssetPane`
draws the tab strip and toolbar; `DesktopNotePane` supplies the note editor.
Each chat can open up to ten browser tabs. Popups follow the opening page,
even if another chat is on screen. The primary draft keeps its own strip until
its first send succeeds, when its tabs join the new chat.

The browser tabs are one set on every Mac, in the synced table `browser_tabs`
(ARCHITECTURE: the in-app browser): each tab's address, title, the machine
whose localhost it reaches, the chat it belongs to, and the Mac whose page
last reported its address. Each Mac shows the tabs of the chosen chat.
Permanently deleting a chat releases its tabs: the live pages close locally,
and their addresses join older unassigned tabs. A missing chat alone is not
proof of deletion: the chat and its tabs can sync in either order. Only after
the server accepts a claim does the tab join its new chat. Authorized outside
MCP clients share a separate strip, not a chat’s or the unassigned tabs.

The localhost destination appears in its menu. A tab opens its page on a Mac only once it
is chosen there or an agent uses it there; a page already open, and not
loading, goes where another Mac went since it last followed. Native tab sync
carries no pixels or page
state beyond the address and the address keeps no user information
or fragment. A page records its address only when it went somewhere itself,
not where following another Mac led it, and its title only while this Mac is
the one that last showed the tab, so two Macs showing one tab never send it
back and forth. Closing a tab, by the person, an agent or the page, closes it
on every Mac; quitting closes no tab.

The browser is Chromium through CEF (`app/Browser`). Helpers start the macOS
sandbox before loading CEF. Pages have no Woven bridge, no remote debugging
port and no certificate-error bypass. A download the person starts uses a save
dialog and never opens by itself.

Chromium renders PDFs from the original response. Its built-in viewer needs
two internal navigations, both in child frames. Only the viewer's entry page
and a stream named by a UUID under that page are allowed. The tab keeps the
document's address. Downloads still use Chromium's download handler.

The context menu uses Chromium's hit test. A linked image has independent
link and image actions. Only the copy command uses the unfiltered link.
Links and media open in the background on the opener's machine with the
same tab limit as popups. An explicit menu save asks the person where to
save the file even when an agent is using the tab.
Chromium retains control of editing, spelling and renderer-supplied menus.

A new tab shows at once, and an address typed into it while Chromium starts is
kept and loaded once its browser exists. Chromium starts only while a tab waits
for it, in three steps. macOS checks the framework file off the main thread:
over a second the first time after an install or update, and dyld would hold
its lock, which the main thread also takes, all that time. The check reads only
a thin 64-bit Mach-O whose signature fields fit the file, and its results are
ignored; the real load still goes through dyld's own checks. The app asks for
the check ten seconds after launch too, once per process; that loads nothing
and starts no process. Loading the framework and `CefInitialize`, about 50 ms
each, then run on the main thread in separate run loop passes, each from a
one-shot before-waiting observer ordered after Core Animation's commit
observer. That ordering is observed, not a promise that a frame was displayed
or that input was handled in between. A framework that fails to load can be
tried again; a failed `CefInitialize` is final until Woven Matter restarts, and
a quit that arrives during it waits for it to return. A new tab Chromium
cannot start closes with the reason, on every Mac; a tab that was there
before stays, for another Mac, and opens here again only once chosen again. A
link followed in a chat or channel then opens in the default browser, unless the
person stopped it or entered another address. A `localhost` link to another
machine does not: the default browser would reach this Mac's `localhost`. An
agent's `open` returns the tab at once; its actions wait for the page, and
report the reason if it could not start.

A page loading on its own never takes the keyboard from the address field or
a chat's composer. An unsubmitted address comes back when the field is focused
again; meanwhile the field shows the page's own address.

## Profile, sign-ins and passwords

Chromium's profiles stay in memory and write nothing to disk: Chromium cannot
seal site data at rest, and a saved profile would need the Keychain, which the
app never opens for it. Site storage lasts until the app quits. Cookies, which
hold most sign-ins, are kept by this Mac's server instead and shared with
every Mac and authorized Linux host, session cookies included, which therefore outlast a quit, while
**Sync browser sign-ins** (Settings → Browser, the synced setting
`browser.signInSync`) is on, which it is unless turned off, as the GitHub
credentials are for each new place. Turning it off clears what the Macs
share, so turning it on again starts from what each Mac's browser holds.

- **At rest.** Each cookie is one row of `browser_cookies`, sealed separately
  for each recipient with its public key as a sealed secret is
  (ARCHITECTURE, Sign-ins and secrets). Revoking a Linux grant clears that
  host's sealed values, including late arrivals from offline peers. A row's name is a
  SHA-256 digest of the cookie's domain, path and name, and a sealed value
  opens only under its own row's name.
- **Into Chromium.** Only this Mac's own window asks its server for the
  cookies (`ListBrowserCookies`), opened. Each sign-in request carries the
  window's key: a random secret the server makes once and keeps in the
  Keychain, which gives it, without a prompt, only to this same signed
  program, as it does the machine's private key. Another program of the same
  user, or another machine, is refused, as is every caller while the switch
  is off. Every profile, this Mac's and each other
  machine's, imports them before its first page opens; the browser asks for
  them only once it has started. If the window key or server is unavailable
  at startup, the browser retries on the three-second timer while sync is on.
- **Out of Chromium.** CEF reports no cookie changes, so the UI reads every
  profile every three seconds and after each page load, and sends what pages
  set or removed (`SaveBrowserCookies`) to its server, which answers what
  every Mac now shares. The window compares that answer with what each
  profile reported for the submitted keys. This carries a refreshed session
  to idle profiles without writing it back over a newer change in the source
  profile. Each change names the
  cookie this Mac last agreed on with its server, and the server keeps the
  change only while it still holds that, so a Mac that has not yet heard of a
  newer sign-in does not undo it. Nothing is agreed until the server accepts
  it; what it did not take is read and sent again. A cookie that expired is
  not a removal: each Mac lets it expire, and the server leaves an expired
  copy out of what it answers without clearing it, so another Mac's newer
  copy stays. An expiry a site pushes back on
  each request is sent again only once it has moved by an hour, or a tenth of
  its time left. A cookie kept apart per site (partitioned), which appears
  more than once in a profile, is not shared. A profile that loses every one
  of five or more cookies at once was lost rather than signed out: it gets
  every sign-in back instead of signing every Mac out.
  Quitting sends what was set since the last read first, for at most two
  seconds.
- **Loopback stays apart.** Cookies of `localhost`, names under `.localhost`,
  `127.x` and `::1` belong to one machine's dev servers. They are never sent
  to the server, which refuses them too, so they stay in the profile they were
  set in until the app quits.
- **Never shown.** Cookie values are not logged; `BrowserCookie`'s
  description leaves the value out. They are not in `WorkspaceVisibleContext`,
  tool results or anything sent to an agent. An agent's page script reads only
  what the page itself can (`document.cookie`, without HttpOnly cookies).
- **Clear Browser Data…** in the browser menu removes every cookie from every
  profile now, and, while sign-ins are shared, from every Mac.

A tab whose localhost is another machine's (ARCHITECTURE: the in-app
browser's loopback) uses that machine's own in-memory request context,
created the first time one of its tabs opens. Its proxy preference is
`socks5://127.0.0.1:PORT`, the server's proxy for that machine, with the
bypass list `*;<-loopback>`: `<-loopback>` removes Chromium's implicit bypass
of loopback, and as the later rule it wins over `*`, which keeps every other
host direct. A PAC script cannot do this, since Chromium bypasses loopback for
PAC regardless. `<-loopback>` also sends link-local addresses to the proxy,
which refuses them. The context's pages wait until its proxy is set; a page's
request context cannot change, so moving a tab to another machine opens its
address again in a new page. The browser runs on the viewing Mac. The
selected machine appears only in **Localhost on** in the browser menu.
Profiles share sign-ins except for loopback cookies.

Website passwords are not saved or filled. Only the synthetic password test
helper installs the form listener that offers to save a password. Before
starting Chromium the app turns off Keychain prompts for the whole process, and
the bridge refuses to start without that policy.

## Agents

The Woven MCP's `browser` and `computer` tools are defined once in the server
(`server/Sources/WovenServerKit/Tools/MachineCatalog.swift`). For native window
actions the selected Mac's server hands the call to its connected UI and
waits up to 90 seconds for the answer.
`WovenAutomationHost` carries out one browser call per chat at a time. Computer
use stays exclusive. It stops an action after 25 seconds and refuses results
over 1 MiB.

- **browser** drives the calling chat's tabs, even when another chat is on screen. For
  each action the app runs the bundled Node with `browser-runtime.mjs` from
  `default-agent/`, which drives the one page with Playwright over CDP that the
  app relays to CEF. The helper gets only that page. Agent downloads go to a
  private temporary folder under opaque identifiers. A tab an agent opens
  belongs to the agent's machine, so a dev server it serves on `localhost`
  opens as it is (see below). Tabs are the same on every Mac, so a tab an
  agent opened through one Mac's window is there, by the same `tabId`, when
  its calls go to another; the app opens it at its address first.
- **computer** controls the Mac's apps through the bundled Cua Driver
  (`app/Automation/cua-version.json` records its release and checksums). The
  app starts the driver itself so macOS credits its grants to Woven Matter,
  gives each session its own connection, and never hands agents the driver's
  socket. Every action except `status` needs Screen Recording and
  Accessibility.

When the person sends a message with the pane open, `WorkspaceVisibleContext`
records the open notes and apps (id, title, kind, last edit) and browser tabs (HTTP(S) URL
without user information or fragment, and title), marking the selected tab,
including tabs not opened on this Mac yet. It carries no artifact or web page
contents, and no cookies.

## Build and maintenance

`app/Browser/cef-version.json` records the exact CEF build, each Mac
architecture's archive SHA-1 and the Apple silicon media build's SHA-256.
`scripts/prepare-browser.sh` downloads and checks the archive, builds the
wrapper and bridge, and bundles and signs Chromium, the helpers and license
notices. It needs CMake 3.21 or later (`WOVENMATTER_CMAKE` selects one) and
caches downloads in `~/Library/Caches/WovenMatter/CEF` or
`WOVENMATTER_CEF_CACHE_DIR`. The app's Xcode build runs it.

Dependency maintenance moves to the newest stable CEF, because Chromium ships
security fixes only on its current major (see
[the dependency policy](../DEPENDENCIES.md)). H.264 video and AAC audio
need a build of Chromium that recognizes those streams. Native tabs use
the page's own player, including Media Source Extensions. Chromium sends
H.264 to VideoToolbox. The [Mac media patch](../../app/Browser/mac-media.patch)
extends Chromium's AudioToolbox decoder to handle ordinary AAC alongside
xHE-AAC. It uses Chromium's ADTS parser to recognize framed audio from
streams and passes the raw packet to AudioToolbox. For HE-AAC it chooses
the richest playable format signalled in the stream configuration, so
the decoder reconstructs the high frequencies. The same sandbox applies.
Enabling these formats also lets web pages use available macOS H.264
and AAC encoders through WebCodecs. Camera and microphone access still
require the usual permissions.
VideoToolbox on Apple silicon needs GPU decoding and supports 8-bit AVC
Baseline through High, from 64 × 64 to 4096 × 4096. There is no bundled
fallback if the GPU is unavailable. This covers media element playback.
Web Audio's `decodeAudioData` still lacks AAC and WebCodecs needs an AAC
configuration. The headless shell is separate.

When updating the SDK, run `python3 scripts/browser-media.py build DIRECTORY`
on the Apple silicon release Mac with Xcode's Metal Toolchain component,
CMake and ffmpeg with the aac, aac_at and h264_videotoolbox encoders.
The silent playback test uses the clock of a working audio output.
Choose a new directory without spaces
on a volume with room for a full Chromium checkout and build. Allow several
hours. The script reads both source commits from the verified SDK, takes
depot_tools from CEF and the build tools from Chromium's DEPS, applies
the Mac patch and builds CEF. Check the patch against the new upstream
code each time. Like CEF's default automation this build does not download
optional optimization profiles. The script checks the build settings and dependency graph
and runs the playback test before writing the pin. The checksum covers the
framework, license, credits and a local record of the source revisions,
patch, Xcode, SDK and build flags. Only the framework and notices ship.

The script keeps `media-<checksum>` in the CEF cache and a verified copy in
`~/Library/Developer/Woven Matter/BrowserMedia` or `WOVENMATTER_CEF_MEDIA_DIR`.
To move it to another Mac, use `ditto` to copy the whole directory into
that Mac's CEF cache. Xcode verifies the first copy it finds against the
committed checksum. A mismatch stops both configurations. If neither copy
exists, Release fails and Debug uses stock CEF without H.264 and AAC.
Only an [explicit omission in maintenance](../DEPENDENCIES.md#build-selections-and-compatibility-boundaries)
selects stock CEF for Release. To stage the same output again
from the completed build, run `python3 scripts/browser-media.py record DIRECTORY`.
Review and test any changed checksum with the SDK update. Never commit the
build output.

## Tests

The CMake project has opt-in fixtures that are not part of the normal build:
`WovenBrowserLifecycleTests`, which never loads Chromium, and
`WovenBrowserPasswordTests` and `WovenBrowserAutomationTests`, which run real
CEF with a disposable profile, a mock Keychain and a hidden window.
`scripts/test-browser-passwords.py` and `scripts/test-browser-automation.py`
run the last two against a built app. With just the CMake build folder and
app path, the automation fixture checks cookie import and removal, the
absence of password capture, context menus and PDF rendering without
running Playwright. For each media build, build a development app, build the
`WovenBrowserAutomationTests` target in its CEF CMake folder and run
`python3 scripts/test-browser-automation.py CEF_CMAKE_BUILD BUILT_APP --media`.
The fixture generates a one-second 720p clip and a 440 Hz tone locally.
For HE-AAC it adds a 14 kHz tone above the base layer's frequency range.
It checks frames and measures the tones without playing sound through the
speakers. It covers direct MP4, combined and separate MediaSource tracks
with AAC-LC and HE-AAC, and HLS with MPEG-TS and fragmented MP4 segments.
Recording the pin tests the flat framework automatically. Repeat the check
against the signed, packaged app before proposing the pin.
Never point browser tests at the person's
own Keychain, profile or provider accounts.

## Background browsing and live control

Each authorized caller runs Chromium on the machine running its session or
channel. The same tool uses this path for explicit background actions, unattended
starts and starts without a reachable window. Native tab IDs remain native.
The host supports six workers with twelve tabs each. Idle workers expire
after thirty minutes. Pages, downloads and localhost cookies are disposable.

The app carries the Mac headless shell and Playwright. A Linux machine
downloads the shell for its architecture at install, checks it against the
SHA-256 the app carries and keeps it until the version changes. It runs from
`~/.local/share/woven-server/browser/<version>/chrome-headless-shell` (a
development instance's unit folder adds its name), and the release's
`default-agent/bin/browser` is a symlink to that folder. A path-based AppArmor
profile must match that real path and allow for the version changing. Before enabling Linux, the Mac asks the server
to open a blank sandboxed page without sign-ins. Missing libraries or a
blocked sandbox prevent the grant. On distributions supported by Playwright,
an administrator can review the required packages from the installed resources
directory with `node/bin/node default-agent/node_modules/playwright-core/cli.js install-deps --dry-run chromium`.
The host must allow sandboxed Chromium user namespaces under its local
security policy. Woven leaves that policy and administrative privileges to
the operator. The launch check can be repeated with
`node/bin/node default-agent/src/background-browser.mjs --check`.

Chromium uses an isolated context and private debugging pipe. Only the
server opens sealed cookie rows, then passes changes over worker stdio.
The worker reports changes on actions and periodic reads using the same
comparison rules as the desktop. Linux keeps the private key in a file
readable by the service user. Any program with that user's privileges can
use the key. Revocation takes effect when received and cannot recall copies
already read.

Live browsers uses a signed local request and, for another machine, a
server-to-server relay. The window asks for one JPEG at a time. Chromium
keeps the newest frame, skips unchanged frames, caps each viewer's transfer
per second and detaches after three seconds without requests. One controller
holds the worker for ten seconds, renewed by viewing the controlled tab.
During control the agent can list tabs only. Release, expiry or closing the
tab lets the agent continue on the same page. Input never enters the library.
