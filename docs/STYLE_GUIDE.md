# Woven Matter UI style guide

Match the existing app and reuse its shared components. Keep this guide current
when an intentional design change is accepted.

- **macOS menu bar:** keep File, Edit, Appearance, Window, and Help after the app
  menu. File contains New Chat, New Channel (⌥⌘N), New Note, New Browser Tab, Start/Stop Dictation,
  and Refresh. Route creation through the selected project's existing
  flows. Preserve native Undo/Redo and clipboard commands in Edit; keep theme and
  sidebar layout in Appearance. Do not add a separate View or Workspace menu.
  Keep Window for native close, minimize, zoom, layout, and window-switching
  controls. Harness setup belongs in Settings. Disable macOS window tabbing so
  Window does not offer tab-management commands; in-app browser tabs are separate.
- **Colors and geometry:** use `WovenTheme`, `WovenPalette`,
  `WovenMetrics` in [WovenStyle.swift](../app/App/Views/WovenStyle.swift),
  and `DesktopShapes` in `DesktopDesign.swift`. Preserve the
  Green and Cognac light themes. Dark Green (formerly Dark) keeps its warm
  charcoal workspace and forest rails. Light and Dark use neutral surfaces
  with green actions. Dark Cognac pairs warm charcoal with copper accents.
  In General, align the light previews above their dark counterparts. Each
  preview selects a complete theme in one click. Keep the same names and
  order in Appearance. Use the palette for raised surfaces and its color
  scheme for native controls and shared ink.
  The selected theme controls native appearance on macOS, iPhone, and iPad.
  Filled primary actions retain British Racing Green. Keep spacing, radii, and
  surface treatments consistent with adjacent screens; keep exact values in code.
- **Chat interactions** use a quiet sentence-case heading above a rounded,
  bordered surface. Keep choices in full-width rows with their descriptions.
  Scroll long lists inside the card so the actions stay visible. A private
  request has a masked field with a reveal control, Save securely beside
  the field and Decline beside the destination and access disclosure.
- **Typography:** use the macOS system font and the existing size/weight
  hierarchy. Use monospaced text for code and monospaced digits for aligned
  numeric displays.
- **Text links:** use `WovenPalette.success` (`#0D8F5A`) for conversation
  Markdown links, note links, and SwiftUI external-link labels. The shared token
  supplies lighter green in dark themes. Links in notes and replies have no
  underline. Links in text show the arrow pointer, not the text I-beam.
- **Composer selectors:** use title-case popout headings, such as `Thinking Level`,
  without all-caps styling or expanded letter spacing. Keep saved-default actions
  out of the conversation selector popouts. Composer model buttons show only the
  model name and version; connection attribution belongs in the model popout.
  Permission menus offer only Full access and, where the harness has one, its
  auto mode under the harness's own name (Codex Approve for me, Claude Code and
  Grok Build Auto). List Full access first; it is the default everywhere. Never
  offer an ask-for-approval mode.
  From left to right the selectors are model, thinking level, permissions, then
  Tools. Only Codex, Claude Code and Grok Build have a permission selector.
  Permission buttons have a shield icon and use the fullest label that fits,
  then explicit shorter labels, then the icon alone. Never ellipsize these
  labels or collapse distinct modes
  such as Auto and Auto Accept into the same text. Popouts retain full labels
  and descriptions. On iPhone, keep the composer controls on one compact row:
  add, model name, thinking level, permission key, tools icon, and send. Keep
  permission and tool labels inside their popouts so the model and thinking
  selection stay visible. Keep the dictation microphone beside the text entry
  area above this row. A chat's composer draws its model, thinking level,
  permission, Tools and project controls in its first frame, with the values
  it starts with; a control that cannot be used yet shows disabled, never
  appears later.
  Below the models, the model popout offers the current model's speeds
  that the account's subscription includes, always as a Speed list with
  Standard first, never a switch. A model with one speed shows none.
  A chat picks its harness in the model popout: below the models, a
  row of the harnesses installed on its machine, the chat's own selected,
  one not ready dimmed with why ("Signed out") and opening its settings.
  In a chat that has started, picking another harness waits for Send: the
  composer shows that harness and the choices its next message takes,
  a "Context handoff pending" row above it names the change
  ([logo] Model level → [logo] Model level) with a close button that keeps
  the chat where it is, and Send stays disabled while a turn runs or a
  question waits. A model or level picked on the chat's own harness applies
  at once. Its project picker
  reads No project when none is chosen and lists No project, then every
  project in the sidebar's order; a chat
  already made lists those with a folder on its device. While its machine reads a harness's models the model
  popout says "Loading models…".
- **Composer setup notices:** explain missing model configuration in a full-width
  quiet action above the input. Use regular-weight secondary text at footnote
  size, allow wrapping, and open Pi Durable settings in the relevant device
  scope (on an Apple device, Subscriptions & API Keys).
- **Components:** reuse the shared cards, selectors, search fields, and button
  styles in `WovenStyle.swift` and `DesktopDesign.swift`, and the page/row
  patterns in
  [SettingsComponents.swift](../app/App/Views/SettingsComponents.swift).
  Preserve intentional differences such as borderless Usage sections.
- **Mobile chats.** Use the same chat and harness names on every device.
  New Chat lists No project and each project. Above the composer, offer
  the project and its devices, including this iPhone or iPad when linked,
  each once under its own name. Every Mac and Linux device is listed, online or
  offline; an offline device's agents are off and its saved chats stay readable.
  On a Mac, Settings → Devices keeps every saved device with its connection
  state; each device's page, this Mac's included, shows its status, then
  **Appears as**: its name everywhere, which leaves the machine's own name as it
  is and goes back to it when emptied. Never add an "Unavailable device" group: chats whose
  device is not listed stay in All projects. A message sent to a Mac or Linux
  session shows at once with quiet caption progress ("Sending to …",
  "Starting on …"), never a spinner. A chat starts with its first message,
  wherever it is begun; a chat not started yet already offers its model and
  thinking level. On-device Pi Durable uses only the Apple device's own sign-ins, in
  Settings → Subscriptions & API Keys: model providers, web search
  keys (Exa, Brave Search, Firecrawl) and shared tailnet model servers. Do not add data-sharing
  prompts: connecting a provider is the user's choice to use it. Its composer
  notice reads "Sign in to a model provider to use Pi Durable", then "Add a web
  search key for answers from the web" until a key is saved. With no Mac the app
  is complete: chats, the phone's own projects, notes and apps, Settings,
  and no blocking screens, error banners or "not reachable" wording.
- **Agent naming:** use **Pi Durable** for the agent in navigation, settings,
  conversation labels, and actions. Use **Pi Durable SDK** for the underlying SDK
  in technical descriptions and version/update controls. Keep the agent name
  stable across model and provider changes.
- **Settings pages:** keep the landing list and drill-down navigation; do not add a
  tab row or segmented control that switches between pages or page areas. Pages use a
  720-point column. `SettingsSection` is a 14-point heading, at most one sentence,
  then rows, separated by spacing without cards or divider lines. `SettingsRow` puts
  a 13-point title and 11.5-point secondary line on the left and the control on the
  right. `SettingsSummaryRow` shows a title, its current value, and a chevron, and
  opens details on request; `SettingsSummaryLink` is the same row for navigation.
  Collapse related options into one summary row rather than listing switches on the
  page, and prefer one dropdown to a pair of switches. Use `SettingsPicker` for
  dropdowns and `SettingsStatus` (dot and text) for readiness. Use the `Font.settings*`
  tokens and palette tokens, not literal sizes, `.secondary`, or `.red`. Hide
  what does not apply. Each capability has one home; other pages show status and link to it.
- **Settings navigation:** group Pi Durable, Codex, Claude Code, Grok Build, and
  OpenCode under **Settings → Agents**. Agent pages return to Agents unless
  opened from a device's page. Spell **OpenCode** as one word throughout
  the app. Order the main Settings page as General, Updates, Permissions & Access,
  Subscriptions & API Keys, GitHub, Agents, Channels, Browser, MCP, Devices, Apple
  Devices, Background Server, Dictation, then Analytics and Privacy. **MCP** opens
  two pages, Woven MCP and MCP Gateway. Subscriptions & API Keys, Permissions &
  Access, Woven MCP, Channels, and Updates return to the page whose link opened them.
- **Updates:** the one home for versions and updates.
  - **The top row:** "This Mac · Woven Matter X" ("Woven Matter development
    build" in development), always subtitled "This updates the Woven Matter
    desktop app on this Mac.", with **Check for updates** and, when a newer
    release is out, **Update this Mac**, the page's one primary button.
  - **Three rows with a compact Update each:** "Update everything", "Update
    just Woven Matter", and "Update just the harnesses", each subtitled with
    what it covers across your machines. No full-width buttons, and never
    "fleet".
  - **Your machines:** no subtitle. One expandable row per machine, named as on
    the tailnet, this Mac first, then other Macs, then other machines. The
    closed row shows only its name, its Woven Matter or Woven server version,
    **Channels** on each machine that runs channels, and a status; it has no Update
    button. Opened, it lists "Update everything on this machine", "Update just
    Woven Matter", then each harness, each with its own **Update**. A harness
    installed with Homebrew or npm says so after its version, and Pi Durable
    says "Managed by Woven Matter". One Woven Matter can't update says how to
    update it in place of the button, with "Update by hand" when a newer release
    is known. Channels never
    show a version of their own; they update with Woven Matter on their machine.
  - **Updates run side by side:** starting one never disables the others. Only
    the rows an update covers show "Updating…"; a button whose parts are all
    already updating waits.
  - **Plain copy:** subtitles are full sentences saying what the row updates.
    No "How it works" section; the rows explain themselves.
  - **No update counts:** each row says "Update available" itself.
  Work an update would stop is named in one alert before anything starts; Linux
  harness downloads are reviewed in one confirmation per update. Other pages
  show only a "Can't sync right now" link here, while a machine runs a release
  whose library has another shape.
- **General:** the Woven Matter version first (no heading), as one whole-row link
  that highlights on hover and opens Updates, with one line saying updates live
  there. Then Appearance and Conversation titles. Other settings live on the page
  for what they affect.
- **Browser:** Open Links, then Appearance with one Dark mode switch. Open Links
  defaults to the in-app browser. Dark mode defaults off and tells every tab's
  pages, including frames, to prefer dark colors; it does not restyle pages.
  Summary rows whose value would be unclear before opening (Agent icons) show a
  one-line description
  instead. Conversation titles show the Codex account they use and link to its page.
- **Analytics and Privacy:** the last Settings page. It is the app part of the
  privacy policy at wovenmatter.com/privacy in the policy's own words, without
  the website parts, then the contact and policy links, and at the bottom the
  one switch, which applies to the library. Change the page and the policy
  together.
- **Channels:** a Channels row with the channel icon sits in the navigation rail's top actions,
  below Inbox and above the Projects heading. It opens the channel list where a project's
  contents open, in its place, and changes the main area as opening a project does;
  opening a project replaces the channel list again. The row is selected while the list is
  open. The list's header reads "Channels" with the channel count; right-click
  it or the Channels row for New group… and Channel settings…. A channel's row shows its icon (the one the person
  chose, or `bot`) and name with the last message's time at the far right, then one line of that message under them. The last message
  is the newest sent or received in its main chat or, while its threads are hidden, in any
  of them. It
  opens its main chat; a chevron inside the row reveals its threads, pinned first and then newest
  created. Thread dropdowns start closed. A channel's row and its thread rows show the working
  sweep, unread dot and active timer icon chat rows show, and "Needs approval" in warning's ink while a private card
  waits there (on the channel's row, at the end of its second line), as its Inbox row does; while its threads are hidden, the channel's row shows
  theirs too. A group's channels are not indented. New channel asks for a name and which
  online machine it "Runs on" (This Mac first and chosen); with no channel anywhere, it is
  the list's only row, and the channel it makes greets the person. File > New Channel asks
  the same in a sheet, whatever the sidebar shows.
  The search field sits under the header as in a project. It finds channels by name and
  threads by title, and either by its last message, on every machine, one that is away too.
  A thread it finds shows under its channel, even where the threads or the group are folded,
  and nothing folds while searching. New channel and groups without a match are hidden; with
  no match the list says "No channels match".
  The list shows New channel, the channels
  outside groups, then the groups, which sit together with no space between them, 8 points
  below the channel rows above them. The groups and the order sync, the same on every
  machine. A channel's context menu is Rename, Change icon, Move up, Move down, Move to group, Move to
  (the other machines; offline ones disabled), Export messages and Delete…; Move up or down at the end of a
  list is disabled. Moving to another machine is only in that menu: the list has no machine
  headings to drag onto. While a channel moves its row says "Moving" with how far.
  A thread's menu, here, in Recents and in the Inbox, has Rename, Export messages and Delete…
  after its pin. Delete asks first, since a thread has no Trash, and is disabled while the thread runs; it and
  Rename are disabled while the channel's machine is away.
  Wording: a channel whose models are all at a usage limit is
  "out of usage" everywhere (its sidebar row, the banner in its main chat, the profile
  editor), one on a fallback model says "Fallback". Woven MCP access is "revoked" and
  "reinstated", for one channel or for every channel on a machine (the older hold,
  "Woven MCP revoked"), never paused. Text says "channels" or "your channels", not "channels on this
  Mac": a machine is named only where the user picks it, goes to it, or it is the thing
  that is unavailable. Everything about channels is native and uses the
  components regular chats and Settings use: the shared transcript text, user bubble and
  composer, and Settings sections and rows. A thread sits beside its channel's main chat
  at 760 points and wider. Message actions appear on hover. On iPhone and iPad they stay in
  view under each channel's reply (copy, and Start thread or Reply in thread), a thread opens as
  its own page, and the Channels tab lists the channels in the sidebar's order. Each channel runs on one machine.
  **Settings → Channels** lists no machines: a "Your name" row, then the Woven MCP access
  link, then summary links to Profiles and Channels. Profiles ends with Available models,
  whose last row links to Subscriptions & API Keys. Channels start only from New channel.
  A profile's Speed, a list with Standard first, sits below its main model's Reasoning, only for a
  model that offers more than one. A saved speed the model doesn't offer stays in the list, marked
  "(not available)", also when another main model is picked: only the person changes it.
  Profiles and channels are summary rows that open for editing, and Back from them returns
  to Channels. A channel's rows are Name (Rename), Icon (its icon and Choose…, which opens
  the icon picker) and Profile. Profiles and settings are the same on every machine. The channels update
  with the app.
  Channels' Woven MCP access lives in Settings → MCP → Woven MCP; Channels
  shows it as one summary link. Channels use Subscriptions & API Keys on the
  machine they run on; there is no separate channel sign-in.
- **Harness setup:** use compact rows grouped on the theme-whisper surface for
  both harness installation and Pi Durable setup, with the same typography,
  padding, inset dividers, and quiet actions. Keep provider setup limited to
  OpenAI, Anthropic, Grok, OpenRouter, and OpenCode; web-search setup shows only
  the Exa key form. Both are optional and also accessible from Settings →
  Subscriptions & API Keys.
- **Subscriptions & API Keys:** provider sign-ins, API keys, web search keys, and
  local model servers have one home, used by Pi Durable, Usage, and channels. Each
  provider is one summary row showing what is connected. Choose the web search
  provider on its row, beside its key. A new account offers Choose chat models, and
  connecting one on this Mac turns on its limit checks. Keep the "Sign in on"
  selector visible: every machine keeps its own sign-ins, and each must stay
  reachable. The ChatGPT, Claude and Grok subscriptions are the Codex, Claude
  Code and Grok Build sign-ins on that machine, so their rows and those agent
  pages show and change the same sign-in; Remove confirms that it signs the
  harness out too. Other harness sign-ins live on their own agent pages.
  Local model servers show which addresses sync. Removal confirms whether
  it applies to all devices or just the selected device.
  A local model server's row opens to its URL and last check with Check again,
  Replace key and Remove…, then its models spaced apart: each model's display
  name (the server's `name`, else one read from its id) over its exact ID in
  small selectable monospace with a copy button, then the context
  window and maximum output tokens with each source (Reported by server,
  Your override, or Missing). Say which missing limits must be entered or
  reported before use. Each override clears independently. One editor opens
  at a time on the theme-whisper surface and explains when the limit applies.
- **GitHub:** one SSH key, access token, and git identity for agents and channels
  across machines. The SSH key section shows the key's name and fingerprint
  with a Ready status, the public key in monospace, then Copy public key, Add
  key on GitHub, and Remove key. Generate a key (Replace with a new key, after
  asking) and Paste an existing private key follow. Access token shows Saved
  with Replace token and Remove token, or offers Add token. Always show
  Create token on GitHub as a quiet link to GitHub's fine-grained token page.
  Use a secure field for entry and clear it after saving. Git identity is a
  Name and Email form with Save identity. Blank fields keep each machine's
  own git settings. With either credential, Where credentials go lists New
  places get credentials, then each machine (This Mac first, other Macs,
  Linux machines) with its channels
  indented beneath it, each with a switch on the right. Turning off a machine
  also turns off its channels. One note explains that access stops for new
  credential requests after the change syncs. The landing row shows which
  credentials are present. New chats, last, has one Start in dropdown (Local
  or New worktree, New worktree by default), then one dropdown per project in
  a git repository (Default, Local or New worktree), with no notes.
- **Agent setup:** Pi Durable links to Subscriptions & API Keys with a one-line
  description and how many are connected, then shows Models, Defaults for new
  chats, and More. Models holds the default model, In the composer, and Fallbacks. Add
  models opens the provider catalog with its filters and paging in a sheet. Guided
  setup opens that sheet after a successful sign-in or key addition.
- **Usage:** account setup lives in Subscriptions & API Keys, linked from Limits. A
  fixed header holds the title, the Analytics / Limits / Resources switch, and refresh. Machine
  analytics never depends on limits-account switches or credentials.
  No rule lines separate the header, filter column, and report; spacing does that.
  While a range has no data yet, the page keeps its full layout with muted placeholders
  and never reads as zero. Analytics keeps a fixed filter column to the left of its scrolling report: search,
  range, machine rows, provider rows, then compact Model, Harness, and Reasoning
  dropdowns. Machine and provider rows are an intentional exception to switches for
  multi-select toggles: click a row to show or hide it; a hidden row keeps its place
  with a hollow swatch and muted text. Provider rows are the graph's legend. A machine
  whose usage may be missing or old says why in its row, never showing zero. The report runs graph, breakdown
  numbers, by provider, by model, sessions, then collapsed source coverage. Sections
  stay borderless with hairline rows. Provider colors follow the provider, never rank;
  neutral ink shows token types. Graphs default to layered lines with a Bars switch and
  to Tokens with an API estimate switch. A period keeps a minimum width, so long ranges
  scroll sideways under a fixed y-axis and open on the latest period, with edge fades
  and earlier/later buttons in place of a scrollbar. Label estimates; never mix them
  into direct spend. Unknown prices read Unpriced, never $0.
  Limits uses one-column rows for each saved account: window, bar, amount left, reset.
  Bars show what is left, with a tick where even spending would be. Signed-out providers
  share one line. Unavailable data is never shown as zero usage or a full allowance.
  Resources lists devices in borderless rows, this Mac first. Each row
  names the device and shows its thermal reading or
  connection state. CPU, memory and storage bars fill as use rises and stack
  in a narrow window. Mark high use with an icon as well as color. Missing
  readings say Unavailable, and an offline row shows no old readings.
- **Tool defaults:** settings say Woven MCP and show effective defaults,
  rather than an off-looking inheritance switch. Composer controls retain Tools.
  **Settings → MCP → Woven MCP** holds tool defaults, connected apps, channels, and outside
  agents; agent pages show one Woven MCP summary row for their own defaults.
  **Settings → MCP → MCP Gateway** holds one "Give agents these servers" switch,
  the servers (each row its name, address, and one status or action: Sign in,
  Signed in, Add key, Not reachable, Ready or Off, with Edit, Turn off, Sign out
  and Remove in its menu), Add server, which opens the form in place, and "Found
  in your agents" with an Add on each.
  Its Channels section has **Give channels Woven MCP**, a **Tools for every channel** summary
  row with the same group switches as the tools for new chats, and one summary
  link per channel ("Same as every channel", "Own tools · n of 8 on" or "Revoked"). A
  channel's page is the one home for its access (**Revoke**, **Reinstate**) and its
  own tools, behind one "Use the tools for every channel" switch. While the master
  switch is off everything stays editable, with one note that it applies when
  channels get Woven MCP again.
- **Permissions & Access:** Keychain and every macOS permission Woven Matter uses
  live on this one Settings page, directly after General. It opens with one sentence:
  agents on this Mac or the user's other machines stop at a prompt here without
  these permissions. Everything is one section: a header with how many are not
  allowed yet and one **Allow all** button, then one row per permission with its
  System Settings name, one line saying only what it does (no instructions), and a
  quiet "Allowed" check or its own **Allow** button. Allow all brings up each prompt in turn with no steps, Skip or
  Stop. A row shows **Reopen** only when macOS needs the app reopened. Other
  settings that depend on a permission (Dictation, Computer Use) show a one-line
  status with a Permissions & Access link instead of their own controls; the
  Settings landing row shows "All allowed" or "N to allow" as its status. Sessions
  show no notice for missing permissions. Consent is not verification.
- **Harness lists:** Agents and device pages use flat rows: logo, name,
  status, and a chevron to the agent page. Versions, installation, sign-in, updates,
  and diagnostics live only on the agent page. Other devices have no global
  enable switch; saved devices reconnect using silent Keychain reads.
  Installed harnesses are available automatically on every device.
  Do not add harness enable/disable, Use harness, or per-harness sidebar visibility
  controls. Installation, sign-in, and connection status communicate readiness.
  Save remote agents in the library when installed and show them on
  launch, including while disconnected or awaiting sign-in. Background readiness
  checks gate execution, never sidebar membership.
- **Harness accounts:** sign-in belongs to each harness settings page, scoped to
  This Mac or a named device. The device list shows status and links
  to that scoped page. Never label credentials present as verified sign-in.
  Sign-in happens in the app, never in Terminal, except OpenCode's key picker: the
  same panel as Subscriptions & API Keys (Open sign-in page, Copy link, the one-time
  code with Copy code, and a field for a page's code), using the regular browser
  sign-in on this Mac and each harness's headless sign-in on remote machines. A
  signed-in account shows its name or email with **Remove account**; **Sign in**
  shows only when nothing is signed in. There is no "Change sign-in".
  New devices offer skippable, reopenable setup with only Pi Durable
  selected by default. Installs run each vendor's official installer with no review
  step; the only question is **Replace OpenCode 1?** when OpenCode 2 would replace it.
- **Software ownership:** each Software row says whose each part is, one line
  each: "Codex CLI is yours, installed with Homebrew at …", "Codex ACP adapter is
  managed by Woven Matter." Name the installer only when it is proven. Give the
  command to run when Woven Matter can't update a CLI or check for its updates.
- **Chat defaults:** use Defaults for new chats on every harness page. Group
  thinking level and permissions together, with one short explanation.
- **Agent pages:** one page with no area switcher: the harness's account ("Codex
  account"), Software, then Defaults for new chats, using the same layout for every harness. Pages have one Applies to
  selector, hidden when there is no other device or local override. Keep Use shared
  chat settings inside Defaults for new chats. Changing chat inheritance must not
  change credential selection. Pi Durable uses the sign-ins of the machine it runs on,
  managed in Subscriptions & API Keys; show their labels. Never show
  key/token values or infer names that a harness does not expose.
- **Pi Durable updates:** use the same compact Software row as other harnesses:
  embedded SDK versions on one summary line, installed status, and one Check for
  updates / Update action per device. Update all outdated components in one staged activation. Shared scope
  lists local and remote installations; an individual scope shows that installation.
  Keep progress and errors with their device and preserve operation state when
  a remote row is collapsed.
- **Settings disclosures:** use `SettingsDisclosureGroupStyle` throughout settings
  editors so the chevron, label, and remaining header width all toggle expansion.
  `SettingsPage` supplies this by default; standalone settings sheets apply it
  explicitly. Keep this behavior for new sections, including nested Executor controls.
  The style propagates to nested provider, credential, account, and Executor
  defaults disclosures, device overrides, local model servers, fallback models,
  and device synchronization.
  OpenAI, Anthropic, and Grok show their subscription first, with API keys folded
  under a Use an API key disclosure that opens when a key is saved.
  Each subscription shows one account with Reconnect/Remove, without
  Add account, priority labels, or ordering controls. Show the subscription identity
  without primary/backup wording. API-key lists show Primary followed by numbered
  backups. Mobile permits one subscription connection per provider per device,
  with reconnect through the saved connection.
  OpenRouter, OpenCode, Exa, Brave, and Firecrawl show API-key controls directly when expanded.
  Keep their content at the same indentation as the content
  inside the nested credential groups.
- **Icons:** use the existing `LucideIcon` glyphs and bundled harness
  logos, matching nearby icon sizes and stroke weights. A channel's icon is
  one of the few hundred Lucide icons in `ChannelIcon.all`, chosen in the icon
  picker from Change icon in its sidebar menu or Icon in its settings: a
  popover titled "Icon for" the channel, a Search icons field that matches the
  start of an icon's name or Lucide's words for it, and a grid of 16-point
  icons whose names show on hover. Choosing one, or Return for the first
  match, applies it at once and leaves the picker open, so the person can see
  it on the channel and try others; clicking outside closes it. The current
  one is filled.
  Channels have no icon colors. Add a channel icon by its line in
  `ChannelIcons.swift` and `scripts/lucide-icons.py`, never by hand. Pi Durable’s color and
  black-and-white variants share the same circular black badge, padding, and mark
  bounds.
- **Asset and browser toolbars:** keep the tab strip and address row the same
  height, with matching button frames and minimal space between hover fills and
  dividers. Use the shared asset-toolbar metrics, including for tab-close and
  sidebar reveal buttons. Keep a single ellipsis menu without a second chevron.
- **Sidebar foregrounds:** use `WovenPalette.foreground` (`#0A1F16` in light themes, cream in dark themes) for text and interface icons in both rails, including section headings, metadata, and pinned indicators. Keep colored agent/harness logos in their original colors; monochrome marks use a contrasting foreground in dark themes. Shared controls use the sidebar foreground environment only inside the rails.
- **Sidebar labels:** capitalize only the first word of every label in both rails:
  rows, section headings, context menu items, popover titles and their buttons,
  button help and status words (New chat, New channel, Scheduled tasks, All
  projects, New project, Add device…, Pinned chats, Channel
  settings…, Out of usage). Names keep their capitals: Trash, and anything the user names (a channel's name). Empty-list rows (No pinned chats,
  No recent items) end without a period; full sentences keep theirs. Docs and
  other screens that name a sidebar label use its exact capitalization.
- **Words:** use these the same way in the app, the docs, and everything an agent
  or a channel reads.
  - **Machine:** a Mac or Linux computer on your tailnet, with or without Woven
    Matter. Say machine when the text is about the thing itself: adding or
    removing it, updating, restarting, storage, the tailnet, sync, usage per
    machine.
  - **Device:** a machine as the person works with it: what a project has a
    folder on, what a chat runs on, and Settings → Devices. Add device picks and inspects
    a machine, then sets Woven Matter up on it. iPhones and iPads are **Apple
    devices** (Settings → Devices → iOS).
  - **Project:** one name in the sidebar, with a folder on each of its devices
    and one device its default.
  - **Folder:** a directory on one device, in one project. Change folder… picks
    another directory for a device.
  - **Host:** not a word for a machine: no machine is the channels' host, and never a
    verb: a machine runs agents.
  - **Library:** the database that holds everything and syncs across machines.
  - **A channel's folder:** the directory a channel works in on its machine. Never its
    workspace.
  - Keep "This Mac" where the text is about the Mac itself, and All projects as
    the choice of no project.
- **Devices:** Settings → Devices lists This Mac as a status row and the other devices
  as rows that open their detail. Forms for adding
  a device open from Add device. Another device shows status with a Manage
  menu, its agents, and Details; do not lay actions out as a strip of buttons.
  Dev devices include `(Dev)` and their instance name. Hide retained snapshot
  owners and stopped Dev connections from the active inventory.
- **iOS:** Below the machines on Settings → Devices, label the iPhone and iPad beta
  as available only through TestFlight. Show only the iOS heading and this
  description by default. Clicking anywhere on the header expands or collapses
  the connection details and device list. Show this Mac’s QR code on a white tile,
  Copy connection link, and the selectable short code and tailnet address.
  The QR code and button use the same link, with the development app scheme
  for development builds. Without a tailnet address, explain how to get one.
  List each connected device by name with its kind, last sync and Remove…,
  which asks before deleting its chats and folders from every machine.
  On a Mac an Apple device's chats show the harness and device name,
  with saved items and a composer enabled while the device is connected.
  Offer the same devices in project and chat controls. Apple devices manage
  their own folders. Hide their container paths and directory pickers.
- **Machines:** every machine on your tailnet that runs the Woven server reaches all
  the others; do not add per-machine permissions or execution-sharing switches.
- **Project sidebar:** one Projects heading, collapsing like Recents, holds the
  All projects row, New project, every project, then Trash, all at
  one level and row height apart, with no extra space before Trash. There are no device sections. Pinned projects lead the list without a
  separate Pinned section. Do not list agents in the sidebar. New project asks for a
  device first, then creates a directory there or links an existing one. A project's
  menu has Pin, Move up, Move down, Rename, Export content, Devices… and Remove
  project…. Its page shows its devices under its chat count; clicking them, or
  Devices…, lists each device with its folder, marks the default, and offers
  Add device…, Make default, Change folder…, Reference locations… and Unlink. A new
  chat in a project starts on its default device while that is online, else on its
  first online device. The composer’s project and device menus move an existing
  chat. In a Git repository, Local or New worktree follows the device. It starts
  as Settings → GitHub says for the project, and changing it changes only that chat. Recents
  remains global and leaves out quiet subagents. A subagent waiting for approval
  still appears. Recents lists main chats and threads among the chats, once they have a
  message: a main chat with its channel's icon and menu, a thread with its channel's name at
  the right and a thread's menu. Recents rows show the unread dot chat rows show,
  and a main chat's or thread's row the active timer icon and the hover card it has in the channel list. Never add an
  Unassigned section: chats in no project appear in All projects and still have an
  execution owner. The number on a project's row counts its chats, notes and apps.
  Project hover cards match chat previews and show how many of each it has, and
  each device with its root directory and additional reference directories.
- **Drag to move:** whatever a Move up, Move down or Move to menu moves can also be
  dragged there, and the drop makes that menu's move: projects, pinned chats, notes
  and apps, Inbox pins, channel groups and channels reorder; chats, notes and apps drop onto a
  project or All projects; channels drop onto a group heading. The
  row lifts and follows the pointer; the rows part where it would land and it settles into
  that place. Over a row to drop into, that row is shaded, with no outline, and the lifted
  row shrinks under the pointer. Let go anywhere else, or press Escape, and it goes back; let
  go where it was picked up, at once, and it is a click. Holding a drag over a page's back
  button opens the projects. A move shows at once, before it is saved. Only a row that can
  go somewhere lifts. Add no drag handles or hints.
- **Navigation rail:** the header shows the cube from the app icon, then **Woven Matter**,
  with no count, level with a content-rail page's title and in its font (13-point
  semibold). Beside the button that hides the sidebar, New chat and then New note look
  like a page's New and open a menu: No project, a separator, then the projects in the
  Projects section's order. The chat or note starts in the one chosen, and the sidebar
  stays where it is.
  These New buttons show their names in a small label under them soon after the pointer
  rests on them. The header and the top actions, Projects and Recents
  sections are one section gap apart: 30 points from the center of the row above to the
  center of the next heading. Inbox's hover starts as far below the logo as the
  Projects heading starts below Channels' hover (13 points). Both rails' headers share one
  layout: 32-point buttons 16 points from the top and 12 from the side, 4 points apart,
  8 points between a button or the logo and the title, and the titles' first lines level.
  The logo sits on the rows' icon line. On a content-rail page, what follows the header
  starts 8 points below its title and count; the switch, the search field and the list are 8 points apart. List headings (Pinned, Working,
  Settled) are the 26-point headings with a trailing chevron; the line under pinned items
  has 8 points above and below. Chat rows in projects and the Inbox show the project or
  channel and linked pull request beside it, with the time at the far right. In the Inbox
  the settle action takes the time's place on hover. The title has the middle line to itself.
  The bottom line shows the device at the left and harness logo at the right. Channel list,
  note and app rows are 54 points tall with 12 points inside. Empty and status rows are
  at least a row tall. A row's time, like every time
  something happened, is the time of day today and the weekday for the six days before; older
  ones show the date. Message times, histories and "Edited", "Added" or "checked" stamps keep
  the time beside the weekday and date. The top actions are Inbox and Channels, which open in the content rail, as
  a project does; opening an item from them opens it in the main area. The pages that fill the window sit along the bottom of the
  navigation rail as 32-point icon buttons, their 14-point icons in the text color like New
  chat's, with their names on hover, left to right:
  Settings, Library, Scheduled tasks, Usage, then a globe that opens a new browser
  tab and, only while an update is available, an update button that opens Settings → Updates.
  While Update shows, the buttons share the available width.
  The icon bar is only on the navigation
  rail, never on a project, the Inbox or another content-rail page.
- **Content rail pages:** a project (or All projects) and the Inbox share one shape:
  the header's title and count, then **New** and the filter in its corner, then the
  search field, then the list, in every layout; with a back button, Hide sidebar follows
  them in the corner. A project's page has a Chats / Notes / Apps switch, its
  choices as tall as a sidebar row and the whole as tall as the search field, above the
  search field, 8 points apart; the count, the search, the list and New (a new chat, note or app in
  that project, its icon a square, a page or lines with a pen) follow it, and the filter applies only to chats. All projects lists
  every chat, note or app. Pinned items lead the list under a Pinned heading, with a
  line below them and no heading over the rest; with nothing pinned there is no line.
- **Inbox:** opens in the content rail as a project does. Its header reads **Inbox** and
  the number of chats in it; its New chat opens the navigation rail's project menu. Threads pinned in the Inbox lead
  the list under a Pinned heading with a line below, as in a project, and stay there
  while they work. Pin in a row's menu in the Inbox pins it there alone, and a pin in a
  project does not show in the Inbox. Next, with no heading, are the threads to settle: every
  chat and channel chat (a channel's main chat or own thread) from
  every project that is not pinned, settled or working, newest first,
  with the rows chats use. Below them, **Working** lists every other thread with a turn running,
  its own or a subagent's, those waiting on the person first; it is gone while nothing runs. On hover a row's time
  gives way to **Settle** (a check and the word), which is also in its context menu; settling
  marks it read and moves it to the top of **Settled**, most recently settled first.
  This shelf at the bottom is collapsed by default, shows ten rows and then Show more,
  and offers **Un-settle** on hover. Anything new in a settled thread brings it back.
  A new turn puts it in **Working**, then back in the main list when the turn and
  its subagents' turns end.
  Settling the open thread opens the next one, and
  settling a pinned thread unpins it in the Inbox for good: un-settling it, or something
  new in it, does not pin it again. The filter opens a popover of check rows: chats and
  channels, chats or channels; Device and Project for chats; Channel and Group for channels,
  Group hidden when there are none. Its rail row shows the
  unread count only when there is one.
- **Sidebar layouts:** Single, Split and Adaptive, Single by default. Single and
  Adaptive keep the one sidebar on the left; the back arrow points left.
- **Switches:** settings pages use `SettingsSwitchToggleStyle`, with the switch on the right edge of its row like every other control. Elsewhere, use `CompactSwitchToggleStyle` for boolean controls and multi-select toggles. It supplies compact native switches in a 28 × 16-point control frame before their labels on the left, in the shared forest-green action color and is the default at the app root. iPhone Tools popouts keep native switches at 65% scale inside 44 × 44-point touch frames, with labels on the left and padding around the scroll content. Markdown task-list markers remain document content.
- **Interaction:** keep controls compact, selection fills restrained, and focus
  styling quiet. Question cards, popovers and sheets use `quietTextInput()`
  for a neutral border. Clicking outside an input releases its caret and lets
  the clicked control act on the first click. Clicking within the input keeps
  native selection and editing.
  Shared controls distinguish enabled hover, press, selection,
  and disabled states without making quiet or icon actions look primary. Do not
  add persistent colored focus rings. Preserve keyboard navigation and accessible
  labels and states, and respect Reduce Motion and Reduce Transparency.
- **Text inputs:** use `WovenSearchField` for search and `.wovenInput()` for
  new text/secure fields, including desktop settings. These use
  plain native editing on the theme-whisper surface, matching sidebar chat search.
  Use `.plainTextInput()` for fields and editors with their own surface.
  Never use `.textFieldStyle(.roundedBorder)`, native blue focus outlines, or a
  custom bright focus border on app forms. Do not disable focus or keyboard
  navigation to hide a ring. Inspect both focused and unfocused states in every
  theme, including secure fields. Native system dialogs
  and document content are outside this rule.
- **Dark content:** apply the theme to app-owned surfaces, including native
  editors, tables, charts, sheets, and popovers. Adapt note ink and highlights
  for readability without saving display colors into document formatting.
  Preserve colored harness logos, webpages, and authored HTML; do not inject recoloring
  or inversion into their content.
- **Notes:** keep the header controls in this order from left to right: Undo,
  Redo, Version history, Format note, Microphone. Apps, which agents edit, use Undo, Redo, Version history; their
  Undo and Redo step through code changes. An app linked to data has one line
  above it, in muted 11-point text: "Live data from Studio", or in the warning
  color that the machine is offline and since when its data is, or what failed. Use the same compact
  icon button style and frames for the microphone and adjacent controls, without
  a divider. The note-body count sits at the bottom right, starts with words, and
  switches between words and characters when clicked. Keep it in one compact
  24-point bottom gutter outside the scrolling text, without stacking additional
  editor or footer padding beneath the note. Align the count button's right
  edge with the header controls using the same 12-point side inset.
  ⌘F opens a Find row under a note's header: the compact search field, the
  "2 of 5" count, previous and next, and close. Matches are drawn behind the
  text and never saved into it; the current one is stronger than the rest.
  Find adds no header button.
- **Notes and apps:** a project's Notes and Apps
  switch lists the notes and apps filed in it, and New there creates one in that project
  at once. Right-click a note or app for Move to project. Notes and apps are in the
  library, not on a device, so a project holds them whichever devices it has. Apps are
  interactive apps your agent builds, usually on live data; data connections are
  optional.
  Never call notes or apps assets or artifacts in the interface; the pane of tabs
  beside the chat is **tabs**. Neither is in the Library. Preserve the existing
  HTML sandbox. Describe an App
  connected to live data as a **Live App**. Keep **App** as the single creation
  option; Live is a description of the data connection, not another type. These
  experiences run inside Woven. An empty App shows **Ask an agent to build this**
  and points to the open chat, which builds it like any other edit; it has no
  message box of its own.
- **Library:** put the Vault / History switch beside the selected section’s
  search field in the first row. Leave space at the edges for any buttons
  that reveal hidden sidebars. Start with Vault and remember the choice
  per window. Each section keeps its own search and page.
- **Vault:** drop files and links anywhere on the list page. The paperclip
  opens a file picker alongside the link field. Both apps
  list the newest saves first. Each row opens a file preview or a link and
  has a menu to edit the title and note, copy a link or remove the item.
  On Mac the item opens on its own page in Vault. A single row holds
  the Settings back arrow, item title and actions. Back (⌘[) returns
  to the same search, page and scroll position. The
  Ask agent button on the row and the item page opens an unsent draft
  with the file or link.
- **History:** one stream of the links, images and files exchanged with agents.
  Under **Search History**, one row holds the Sender, Project, Agent type,
  Type (Links, Images, Files) and Time span menus, with the order menu at
  the right. Group the filters in a menu when space is tight. Each menu
  starts with its All choice ("All projects", "All types", "All time"), then
  a separator, then the choices. Project lists the projects with items by
  name, then No project, then Channels. Each menu's label is
  plain 12-point medium text saying what it shows ("All types", "Images",
  "Research", "2 places"), in the primary color while it narrows the list,
  and each choice in effect has a native checkmark. Choose to add a choice; a
  menu with nothing chosen shows everything. The stream shows 25 items a page
  with Dictation History's pager under them (first, previous, the page number,
  next); new filters or words go back to the first page. Clicking anywhere off
  the search field ends typing in it. Inside menus toggles use the native style, never the app's
  switches. A row offers Open for a link, Preview and Download for an image or
  file, and Show in conversation.
- **Conversation progress:** use the shared elapsed work header and static semantic
  icons with meaningful live text. On Send, a new or idle chat shows the message
  and Working with the running dots immediately. A new worktree gets a setup
  row under Working. The timer starts with the live turn.
  Do not show busy spinners in tool-call rows,
  work-group headers, reasoning indicators, or tool-detail loading. A turn's
  thinking, commentary and tool calls start folded behind its elapsed header
  (with a chevron), while it runs and once it ends, leaving the reply, an
  error, a proposed plan or an inline page in view; the header opens them, and
  open they stream in chronological order. While a turn runs with its work
  folded, the newest note the agent wrote stays where the reply goes, with the
  running dots under it, until its next note or its answer takes that place;
  the earlier notes go into the fold. Opened, the note shows in its place in
  the work. Channel chats use that same elapsed header, latest note and dots,
  but only the channel's progress messages unfold, never thinking or tool calls.
  A running channel reply's checklist shows as Tasks on the composer, as in chats,
  and hides while a private card is open; the tool call behind it stays hidden.
  A chat's or channel chat's goal is one bar directly above the composer, Pursuing goal, with
  Delete, and Expand for its words. On iPhone and iPad only channel chats have it, and the
  "/" list, at the top of the composer. A turn the goal starts says Goal continuation above
  its message, and that the goal was met or paused is one quiet line.
  The answer, files and visual replies stay in view. A failed turn's
  header keeps the compact red status; the error's own words under it are
  reading text, in a reply's size and ink. A finished turn's header shows its
  saved time, the same in every view. A turn in which the
  reader opened a row, group or thought while it ran stays open when it ends. Live tool calls append as
  separate rows in the conversation; never replace the preceding tool with the
  latest call. A new thinking, commentary,
  or other standalone event condenses only the preceding tool list into a
  reopenable disclosure. Show a runtime's own delegated work at its event position.
  Preserve the reader's position; follow new work
  or reasoning only from the live edge. Only the reader decides whether the
  transcript follows: scrolling away, opening or selecting something stops it,
  and scrolling back to the end or Latest reply resumes it; layout never does.
  A chat opens at its end, with the end of its last reply clear of the composer. Between a tool and the next visible output,
  use a static Thinking label, also while a delegated task still runs above
  the last finished row. Thinking is marked with a static brain. Channel chats
  omit this row. While a turn runs, one row of three small dots sits under the
  last thing it shows, starting where that thing's text starts, its strong dot
  stepping left to right, still under Reduce Motion: at the work lane's text edge, or at the reply's. The
  turn's fold at its end is instantaneous. Keep detail-loading text quiet ("Loading details…")
  and never add a separate mobile running spinner below the transcript. A turn opened before
  its tool calls have come whole shows that line, a row's height at the rows' text inset, in
  each tool group's place (in a running turn's live list, in each such call's place beside the
  calls already whole), with its commentary and thoughts around it as they will stay.
  While a long command or group summary is being prepared, the same line takes
  the label's place. Keep any open list or result below it in view.
- **Chat dividers:** what happened to a chat rather than in it is one
  `ConversationSystemDivider`: a hairline across the column with a label in
  its middle, one size below the reply in muted ink, and danger's ink when it
  failed. A context handoff reads "Context handoff [logo] Model level →
  [logo] Model level", with the notice's words in its tooltip; a model or
  thinking change on the same harness shows only what changed ("Low →
  Medium"). A harness and model are always one `HarnessModelLabel`: the
  harness's logo, then the model and level, its tooltip "Harness · Model"
  (a subagent's card, whose ring holds the logo, names the model beside it).
  Every assistant turn, finished or running, failed or tool-only, starts
  with the label of what it ran with, always shown, one size below the reply
  in muted ink; a running turn's shows the chat's live configuration.
- **Subagents:** a Woven session a chat started shows where it started as
  one `ConversationSubagentCard`: the harness logo in a thin ring of the
  status's color (primary while working, warning while it waits, success,
  danger, or muted), the title, then "Model level · Permission" by the
  names the composer's menus show, never identifiers, then the newest
  message on one quiet line. The title row ends with the status word
  (Working, Done, Failed, Stopped), or a warning capsule (Needs approval,
  Needs input), and how long its turns have run (12s, 4m, 1.3h, 12h),
  counting each second only while one runs. No spinner. The whole card
  opens the subagent; hovering a running one offers Stop. On Mac the card
  and overview show the outcome. Omit individual completion rows and their
  spacing. Keep the quiet row with the branch glyph and Open for questions,
  stop notices and reports from independently managed chats. On Mac, channel
  chats show the same card and overview for the sessions they started, called
  sessions, not subagents. They use the quiet row for those sessions' questions, and
  for a report whose card the chat does not have. On iPhone and iPad, chats and
  channels show a started session as one muted line, "Started “‹title›”.", and
  channels use the quiet row for every report and question. Channel chats also put
  "From ‹name›" above the bubble of any other message the person did not send, or "Timer" as chats do when a timer or wake-up sent it. The name opens the sender while it can be opened. A subagent's chat opens with
  `ConversationSystemDivider` "Subagent of ‹parent›", the parent's title
  opening it. Over the composer, a chat with subagents has one quiet line,
  "2 working · 1 waiting · 1 failed · 3 done · 7 subagents", that opens
  their whole tree, each row the card's content in two lines
  (logo ring, title, status, time; then "Model level · Permission · newest
  message"), the same summary as its footer, and "No subagents yet" once
  none is left. Sidebar and Inbox rows say "Needs approval" or "Needs
  input" in warning's ink while a subagent of the chat, however deep, waits
  (approval first). The channel glyph and count show how many are working.
  In projects, the count and chevron fold the branch. They sit just left of the
  harness logo, which stays at the far right, or of a subagent's status. The branch is
  open while the chat or any subagent below it works and folds once all are done.
  The person can open or fold it until it next starts or finishes.
  Each subagent gets one connected line with its harness logo, title and status.
  A search or read filter reveals matching paths. A pinned chat or one without its
  parent on the page gets a full row with a branch glyph for a subagent.
  All use the same chat hover card, with
  “Subagent of” and the parent title or “Managed by” and the manager title for
  an independent chat. The count has no separate hover card.
- **Pull requests:** a chat's linked pull request shows at the right of its
  Recents row and on the top line of its project and Inbox rows as the
  pull-request glyph and its number, in
  success's ink when checks pass, GitHub's merged purple when it merged,
  danger's when checks fail or it conflicts, muted when closed, else ink.
  News from GitHub is one quiet row with the glyph, what changed and Open.
- **Conversation layout:** agent chats and channel chats share one rhythm
  from `ConversationMetrics`; keep exact values there. Everything in an assistant
  turn starts at one left edge, and user messages, the assistant turn and the
  composer share one column and so one right edge. A long user message
  collapses to six lines only when that hides at least three more at its width;
  otherwise it shows whole, with no control. In a narrow column a user message
  keeps a smaller space on its left. Gaps come from roles: one gap
  between turns in both directions; work, reply, files and the changed-files card
  are sections; work-log entries sit closer, and rows inside a group closer
  still. Commentary sits close to the tools it introduces and further from the
  work before it. The work log is a secondary lane: everything in it is one
  size below the reply, commentary a step quieter than the reply's ink, tool
  labels quieter, reasoning quietest; a row whose call is still running, and
  the waiting Thinking row, take a step stronger ink until they finish, in
  place; its text starts at one inset, with only
  icons left of it, and open work ends a section and a half above the reply. A
  visual reply and the reply that explains it are one answer, a section apart;
  among work rows a visual reply keeps a reply's distance from the rows on
  either side, so none reads as its caption.
  Under the header, work, a visual reply or a reply that opens with a box
  starts a section below it, and reply text an entry gap, in every state; the
  work divider is drawn in the middle of that gap over foldable work that is
  showing, never over a Thinking row with nothing in it yet or the dots, so it
  never adds or removes height. A unit of work is a sentence of commentary and
  the tools it introduces, a section above it and a label gap inside; once
  the turn has settled, a thought row after a tool starts a section the same
  way (while it runs, rows keep the place of the "Thinking" row they replace); a
  thought that led to the sentence, untitled or only its title, has no row of
  its own: the sentence stays commentary, at the lane's text inset with no
  icon, and a chevron after it opens the reasoning. Elsewhere a thought that is
  only its title is its line in reasoning's ink at the text inset, with no icon
  and nothing to open; one that opens keeps the brain and a chevron, in
  reasoning's ink and regular weight. Anywhere else a thought keeps
  its row; none is ever lost. Tool rows are one line across the row, cut at the
  end, with the chevron right after the label; the
  full text is in their details, which open at the rows' text inset and wrap
  rather than scroll sideways. Every harness's tool rows use one grammar: a
  verb and a short object (Read docs/README.md, Listed sample, Searched for
  “x” in docs), paths relative to the folder the tool ran in, or else to the folder of the
  turn's first path, or else their last two components, and commands without
  the folder plumbing in front of them. While a long turn's first path is
  being found, paths may show their last two components. Once its folder is
  known, use it for the rest of the turn. A
  command shows as written only when its runtime titled the row with it;
  under a tool's name ("Bash") the row names only the program. A
  plain read-only shell search, listing or file read takes the same words as the
  file tool, since a row never claims what its command did not do: an option
  it does not know, or a search a runtime describes only in its own words,
  names no pattern or place ("Searched files"). An interpreter fed only a
  script reads as that ("Ran a Python script"); any other command shows its
  first line that does something (not a comment or `set`), every part of it,
  with an ellipsis only for the lines after it, and before the command is
  known, "Running a command", never a tool's name. A harness's own helper is
  named for what it does ("Looked up tools", "Loaded the dataviz skill"), a
  delegated task is one row named by its task ("Delegated “Fetch release
  notes”"); any other tool keeps its name. Verbs are past tense once done.
  Woven's visual tools have one label each, previewed or shown (shown only once
  the chat shows it), and a group
  names every kind of step in the rows' words ("Listed 1 folder and read 2
  files"), each file once, failures with the kind that failed ("1 edit failed",
  "Ran 2 commands, 1 failed", "2 commands failed") and a warning on the group
  when any row failed, two kinds of search each by name, a web search as one
  whatever its row's detail, and one or two tools by name when their rows show
  plain names (a step whose row is a phrase is counted, never quoted), never
  an unnamed action; one step of a kind is said in its own words where they
  are short ("searched palette.md"), two or more are counted by a noun ("ran 3
  searches"), never "1 time"; a
  narrow column takes the same facts in short ("1 folder listed · 2 files read"). Thinking looks the same everywhere.
  Live reasoning shows its last three lines as plain lines of one pitch, with
  no space between paragraphs or blocks, its cut top line fading out, under
  its title once it has one (the title is never prose in the trace); afterwards a
  thought with text is one closed row named by its title or leading heading,
  else "Thought", never by its raw text; one with no text draws nothing. A
  record such as an approval is named by status and action, with its own glyph. A visual
  reply shows its page alone, with no outline around it, the column wide or
  as wide as it asked to be; its title, unless the page starts with that same
  heading, is a caption above it, 14-point semibold, a label gap above
  it, one line cut at its end. Its controls float in its top corner and show
  on hover, while zoomed, or with focus. On Mac, Expand opens a resizable
  window over the dimmed chat, filling most of the workspace. Its title bar
  has its own zoom controls. Click the dimmed area, press Escape or close
  the window to return to the chat. Copy takes the whole answer: the
  visual reply's text, then the reply's. Images the agent handed back
  (`send_file`) show as pictures an entry gap under the reply, at its leading
  edge, as the person's show in their bubble. Under a message in an agent
  chat or channel chat, Copy and the saved timestamp appear on hover or when an
  action has keyboard focus. An agent's reply shows the saved end of its
  turn, even if the turn stopped or failed. Channel chats also show Start
  Thread between Copy and the timestamp when the message can start a thread.
  Both chats use the same icon button and reserve the action row's height even
  when it is hidden. In agent chats, the reply's file chips stay visible
  beside the actions in the wrapping row, an entry gap below the reply.
  A link in the text to one of those files opens it as its chip does, and
  one to a file without a chip stays plain text.
  In channel chats, the pictures and chips of handed-back files
  follow the channel's words. In agent chats and channel chats, selecting text
  in a reply shows a small Cite button under the end of the selection, one
  reply at a time; it opens a popover under it with an optional comment, Cancel
  and Save. Each saved citation waits as a chip before the composer's
  attachments (the cited words, then the comment, on one line each); clicking
  the chip opens the same popover with the cited text above the comment, both
  editable. It is sent as a quote, with its comment under it, before the
  message's text. A main chat and the thread beside it each keep their own
  citations. A reply's
  selection covers only the selected text, line by line, each line as tall as
  its text with half the line spacing above and below; a press between lines
  lands on the line whose text is nearer. Over a control drawn on a reply,
  such as Cite, the pointer is an arrow, not the text's I-beam. In reply text,
  lists sit tighter than paragraphs but clearly looser than a line: 8 under a
  top-level item of one line and 10 under one that wraps, 6 and 8 within a
  nested list, decided by the item above alone; two different lists in a row
  stand a section gap apart,
  every item keeps its marker, an item's later blocks (after its
  nested list too) start at its text indent, its level's item gap below what
  precedes them (a line of only links after a nested list, a citation, sits a
  label gap and a little raised under what it cites, with the wrapped-item gap
  below it), quoted text is a step quieter than the text around it (the
  step commentary takes), a task's box is one drawn square,
  filled with a check or outlined, headings attach to what follows them, and
  code, tables and quotes keep the same space on each side and start at their
  block's indent. A code line that wraps continues two cells right of its own
  indent, never past half the box, after a quiet wrap mark drawn in that
  indent. Short inline code in prose, and a short link with the brackets and
  punctuation around it, moves to the next line whole rather
  than break, unless it would take more than two thirds of that line. Inline code is shaded around its own text on each line, a
  little smaller than the text it sits in, in a table cell too. Table
  columns fit their content, never narrower than short code or a short value
  they keep whole; a table nearly as wide as the text fills it, and one too
  wide gives the rest to its widest column; when even their least does not
  fit, the widest give way and break, so no cell is cut off. A table too
  narrow for its content breaks code of several words between its words
  only where that makes it shorter, as laid out, and otherwise takes the
  room from its prose columns, moving a few points between its two widest
  prose columns when that saves a line. In a narrow column
  cells keep less padding. Each block's spacing depends only on the block before it, so streamed
  text never moves. Nothing moves when a turn settles: the dots hold the row
  Copy then takes, and parts with nothing to show draw nothing. In agent chats,
  channel chats alike, the transcript uses the panel's whole height:
  rows scroll up to the top edge, fading out over its last 6 points only, and
  down behind the glass composer, which shows them through it. At the ends of a
  chat the first row clears the floating buttons and the last rests above the
  composer. A channel's title and controls sit in the margins beside the
  messages. When space is tight, the title scrolls with the first message
  and the profile and thread buttons stack in the right margin. Model status
  appears above the composer. The button back to the latest reply is a small round one
  centred above the composer, on its own background. The composer is exactly
  as wide as the messages' column in every chat and channel chat; the
  panel buttons sit centred in the margins beside it, on its bottom row, and
  the rightmost floating header button sits directly above the right one.
- **Scrolling:** hide scrollbars throughout the app while preserving scrolling. Set
  `.scrollIndicators(.never)` on SwiftUI scroll views and editors, including
  sheets and popovers. Disable both scrollers on AppKit `NSScrollView` editors.
- **Layout:** use the existing sidebar, chat-panel, and compact/expanded composer
  patterns. Check affected views at narrow and wide widths and respect Reduce
  Motion and Reduce Transparency. Below the desktop breakpoint the rails hide on
  their own; a revealed rail docks beside the conversation with the same width,
  inset, and surface as at full width, and the conversation resizes rather than
  sliding, dimming, or clipping. Only one rail is shown there: Split shows the
  revealed side, and Adaptive shows one page with its back button.

Compare rendered changes with the existing screen or supplied design reference.
Code cleanup alone should not alter appearance or interaction.

## iPhone and iPad

Both Xcode targets compile `app/App/Views/WovenStyle.swift` and bundle
`app/App/SharedAssets.xcassets`. These are the canonical Lucide glyphs, harness
logos, Green/Cognac/Dark palettes, radii, search field, segmented selectors, and
primary/quiet/icon buttons. On a phone a segmented selector is as tall as the
search field, 44 points, as on the Mac it matches its search field.
Do not copy the icon catalog or introduce a parallel mobile palette. Desktop
runtime metadata and window-specific controls remain in `DesktopDesign.swift`.
The app draws chats, replies, work, notes and apps with the Mac's shared views.

- **Frame:** five destinations, Settings, Usage, Home, Library and Inbox, from
  left to right. The app opens on Home in the centre. On iPhone the icon-only
  bottom bar sits on the page itself, with no plate or divider. The five
  21-point icons share the available width evenly, up to 80 points apart,
  with touch targets at least 44 points square. The selected icon sits on a
  soft 58 by 34 point capsule centred 42 points above the bottom of the screen.
  The others are muted. Content ends 8 points above the capsule and fades
  beneath the bar over 12 points. The bar floats over the pages, hides while
  the keyboard is up, and leaves with the push of a chat, a channel's page, a note
  or an app, coming back on the way out. At regular width a leading rail lists
  the five by name in the same order and stays on every page. Each destination
  keeps its own stack, scroll position and drafts. A chat, channel, note or app
  opens on the stack of the tab the person is
  on, so back returns to where they were, and choosing the tab showing returns
  it to its root. Every root page starts with the same header: the title, and
  its actions at the trailing edge.
- **Open pages:** a chat, a channel's main chat or thread, a note and an app
  fill the screen with one header, as an open session looks: a round glass back
  button in the top-left corner, the title in a strong weight with a muted line
  under it beside the back button, and the page's actions in one glass group at
  the trailing edge. The edge swipe goes back. A page whose chat, note or app is
  trashed, or whose thread is deleted, anywhere closes.
- **Home:** the mark and "Woven Matter", with New Chat and New Note at the
  trailing edge as the Mac sidebar's icons; then Channels; then Projects as the
  Mac's sidebar has it: one heading holding All projects, New project, every
  project (pinned first) with how many chats, notes and apps it holds, and Trash, all at one
  level; then Recents, the newest chats, channel chats and notes, in a 760-point column.
  Headings fold. With no machine yet, one "Connect a device" row and one
  caption saying what a Mac adds follow the projects. A project's page has the
  Mac's Chats, Notes and Apps switch and its filter, the pinned ones under
  their own heading, its devices and their folders in its "…" menu, and one
  New in its header: a chat, note or app, as the switch shows.
- **New Chat and New Note:** native pop-out menus, never sheets. New Chat
  and New Note both list No project and every project. A chat opens at once with the harness last used.
- **Chat:** the open chat, or a new one. The subtitle says where an open chat
  runs ("Claude Code · Mac name", "Pi Durable · This iPhone"). A new chat has its project and
  device above the composer, as menus until its first message, and the model
  popout has the device's harnesses under the models, as the Mac's does; an
  open chat's harness is fixed. The "…" menu starts another new chat in the
  same project and holds the chat's own actions. The composer sits at the
  bottom with only the safe area under it.
- **Channels:** opened from Home: New channel and the channels in the Mac's
  order, under "Channels" and how many there are; a row opens its main chat
  and its chevron its threads. New channel asks which machine runs it when more
  than one could, then its name; a device never runs one. A machine that is
  away is named once above the rows. The search field above the list finds
  what the Mac's does. At regular width the list sits beside the
  open chat. An open channel has a chat's "…" menu: Rename, Move to (its machine
  checked; those offline or on a release that can't sync disabled, and saying which) and
  Delete…, which asks first and is disabled while the channel or a thread runs. All three are
  disabled while its machine is away or it moves; its subtitle then says how far, as its row
  does. An open thread's menu has its row's actions. A menu goes by what the device last heard;
  a change is made only by what the channel's machine answers as it is confirmed: one refused
  says which channel or thread, what was not done and why, and a refused rename keeps the name
  typed. A channel deleted from its menu closes its page; one
  deleted elsewhere says so there. With no channels it says what channels are, with New channel, or
  Connect a device while no machine is connected.
- **Inbox:** every chat and channel chat not yet settled, newest first,
  under "Inbox" and how many, with New Chat at the trailing edge of its header,
  a search field and one filter button. Its menu holds check rows in flat
  sections: Show; Device and Project; Channel and Group. Don't use submenus or
  toggles.
  Rows: agent logo or channel glyph; the title (semibold while unread) with a short
  time ("<1m", "12m", "3h"); then where it lives, with pin, running and unread
  marks; on hairlines that start under the text. Swipe from the trailing edge
  to Settle (a full swipe settles), from the leading edge to Pin. The context
  menu has Settle, Pin and the chat's actions as words only. Those pinned in
  the Inbox lead under a Pinned heading with a line below, with Move up and Move
  down in their menus; a pin in a project is another and doesn't show here, and
  settling unpins. The others with a turn running sit below under "Working · n",
  those waiting on the person first. "Settled · n" is a shelf
  folded at the bottom: ten rows, then Show more, and Un-settle by swipe or
  menu. Empty states: No chats yet, All settled, No chats match, Nothing to
  settle here (with Clear filters). The Inbox's icon in the bar and its row in
  the rail show the unread count only when there is one.
- **Notes and apps:** a note or an app opens as its own page, with the kind's controls in
  its header in the Notes order; renaming is in its "…" menu.
- **Library tab:** Vault and Scheduled Tasks as rows, as Home's Channels row,
  above the Library itself; each opens its page on the tab's stack.
- **Scheduled Tasks:** every task from the phone's library, as the Mac lists
  them: name, "Agent · Project", when it starts, how it repeats and
  how its last run went, and a switch. A task opens its details with Edit and
  Delete, which asks first; New task opens the Mac sheet's fields as a form.
  Tasks can be added and changed at any time, since they are in the phone's own
  library. With no Mac or Linux device connected, it says tasks run on one and offers
  Connect a device.
- **Library:** the Mac’s History stream under Search Library. The top-right menu
  holds order, sender, project, agent, item type and time span. All types
  clears the selection of Links, Images and Files, which can be combined.
  Show 25 items a page with the Mac's pager. A row shows an image's thumbnail or the link or
  file symbol, the site or the file's type and size, and its chat and time.
  Tapping opens a link in the browser and an image or file in a preview with
  the share button; its menu adds Open chat and Copy link.
- **Usage:** a tab with the Analytics and Limits switch fixed under the title.
  Analytics follows the Mac report's order: range, total, graph
  with its provider rows as the legend, token breakdown, then By machine and
  device, By agent and By model. A tap on a provider or machine hides or shows
  it, keeping its place with a hollow swatch. A tap on the graph shows a
  period's values. Show “This iPhone” or “This iPad” for this device. Group
  all Pi Durable usage under Pi Durable. API estimates use the price list an online machine downloads. Limits
  shows each account once, with its machines, remaining allowances, reset
  times and any spending the provider reports. Use the Mac's bars and pace
  marks, with the amounts above and reset times below. Name machines that
  could not be reached. With none connected, offer Connect a device.
- **Settings:** the first tab holds a list with an icon, a title and one
  line each: General (name, theme and version), Subscriptions & API Keys,
  Pi Durable, Devices and Dictation. A link from another page opens its
  Settings page on the tab showing, so back returns. Devices is the connect screen until a
  machine is connected. Offer Scan QR code, Link or code, and Name or IP.
  Once connected, list every machine with its status, Connect another device,
  and Disconnect, which asks first. Use "Connect", never pairing. Machines on any releases connect;
  one whose library has another shape reads "Can't sync right now", as on a Mac,
  and the Devices row says so.

The iOS app keeps Dynamic Type, including the shared transcript and user bubble,
and a 44-point minimum for shared touch controls; desktop sizing is unchanged.
Dark uses the same shared palette on both platforms. Native sheets, pickers,
switches, QR scanning and share controls retain iOS behavior. SF Symbols used by
desktop for HTML/file kinds, text formatting, and status controls
remain deliberate exceptions to Lucide.
