# Embedded browser and Computer Use

For the browser's controls, see
[Notes and data](../guide/notes-and-data.md#browse-beside-your-work). Permissions
are in [Mac access](../MAC_ACCESS.md).

## Ownership

`WorkspaceAssetSession` owns the browser tabs, independently of chats, so
switching chats, resizing or hiding the pane never destroys a page. `AssetPane`
draws the tab strip and toolbar; `DesktopNotePane` supplies the note editor.
Up to ten browser tabs can be open. Popups open as tabs in the same strip.

The browser is Chromium through CEF (`app/Browser`). Helpers start the macOS
sandbox before loading CEF. Pages have no Woven bridge, no remote debugging
port and no certificate-error bypass. A download the person starts uses a save
dialog and never opens by itself.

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
a quit that arrives during it waits for it to return. A tab Chromium cannot
start closes with the reason. A bot's link then opens in the default browser,
unless the person stopped it or entered another address. An agent's `open`
returns the tab at once; its actions wait for the page, and report the reason
if it could not start.

A page loading on its own never takes the keyboard from the address field or
a chat's composer. An unsubmitted address comes back when the field is focused
again; meanwhile the field shows the page's own address.

## Profile and passwords

The browser runs on an in-memory profile, so cookies and site data last only
until the app quits.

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
address again in a new page. The address field names the machine when it is
not this Mac, and the browser menu's **Localhost on** moves the tab. Such a
tab has none of the sign-ins made in this Mac's own tabs.

Website passwords are not saved or filled. Before
starting Chromium the app turns off Keychain prompts for the whole process, and
the bridge refuses to start without that policy.

## Agents

The Woven MCP's `browser` and `computer` tools are defined once in the server
(`server/Sources/WovenServerKit/Tools/Catalog.swift`). Because macOS ties these
permissions to the app, the server hands each call to the newest connected UI
on its own Mac and waits up to 90 seconds for the answer; with no UI connected
the call fails at once. A Linux machine has no UI, so these tools fail there.
`WovenAutomationHost` carries out one call at a time, stops an action after 25
seconds and refuses results over 1 MiB.

- **browser** drives the tabs in that Mac's window; the person sees them. For
  each action the app runs the bundled Node with `browser-runtime.mjs` from
  `default-agent/`, which drives the one page with Playwright over CDP that the
  app relays to CEF. The helper gets only that page. Agent downloads go to a
  private temporary folder under opaque identifiers. A tab an agent opens
  belongs to the agent's machine, so a dev server it serves on `localhost`
  opens as it is (see below).
- **computer** controls the Mac's apps through the bundled Cua Driver
  (`app/Automation/cua-version.json` records its release and checksums). The
  app starts the driver itself so macOS credits its grants to Woven Matter,
  gives each session its own connection, and never hands agents the driver's
  socket. Every action except `status` needs Screen Recording and
  Accessibility.

When the person sends a message with the pane open, `WorkspaceVisibleContext`
records the open notes and apps (id, title, kind, last edit) and browser tabs (HTTP(S) URL
without user information or fragment, and title), marking the selected tab. It
carries no artifact or web page contents, and no cookies.

## Build and maintenance

`app/Browser/cef-version.json` records the exact CEF build and each Mac
architecture's archive SHA-1; builds use only that record.
`scripts/prepare-browser.sh` downloads and checks the archive, builds the
wrapper and bridge, and bundles and signs Chromium, the helpers and license
notices. It needs CMake 3.21 or later (`WOVENMATTER_CMAKE` selects one) and
caches downloads in `~/Library/Caches/WovenMatter/CEF` or
`WOVENMATTER_CEF_CACHE_DIR`. The app's Xcode build runs it.

Dependency maintenance moves to the newest stable CEF, because Chromium ships
security fixes only on its current major (see
[the dependency policy](../DEPENDENCIES.md)). Chromium lacks some proprietary
Chrome services, codecs and DRM.

## Tests

The CMake project has opt-in fixtures that are not part of the normal build:
`WovenBrowserLifecycleTests`, which never loads Chromium, and
`WovenBrowserPasswordTests` and `WovenBrowserAutomationTests`, which run real
CEF with a disposable profile, a mock Keychain and a hidden window.
`scripts/test-browser-passwords.py` and `scripts/test-browser-automation.py`
run the last two against a built app. Never point browser tests at the person's
own Keychain, profile or provider accounts.
