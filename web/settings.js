// Settings and Usage, as the Mac shows them, for what a browser can reach:
// synced settings, each machine's runtimes and storage, devices, dictations,
// and usage read from the library and every reachable machine.
import { el, icon, button, iconButton, toast, runtimeIcon, shortDate } from './ui.js'
import { call } from './client.js'

// MARK: Shared data

import { runtimes as RUNTIMES, toolGroups as TOOL_GROUPS, standardTools as STANDARD_TOOLS } from './runtimes.js'
const runtimeName = runtime => RUNTIMES.find(([key]) => key === runtime)?.[1]
  ?? { piCLI: 'Pi CLI', channels: 'Channels' }[runtime] ?? runtime

const THEMES = [
  { key: 'light', title: 'Light', rail: '#F3F4F5', workspace: '#FCFCFD', accent: '#004225' },
  { key: 'green', title: 'Green', rail: '#E4ECE8', workspace: '#FFFFFF', accent: '#004225' },
  { key: 'cognac', title: 'Cognac', rail: '#FFFFFF', workspace: '#F7F6F3', accent: '#9A5A2A' },
  { key: 'neutralDark', title: 'Dark', dark: true, rail: '#111113', workspace: '#060607', accent: '#8BBC9E' },
  { key: 'dark', title: 'Dark Green', dark: true, rail: '#242A24', workspace: '#1B1D1A', accent: '#8BBC9E' },
  { key: 'darkCognac', title: 'Dark Cognac', dark: true, rail: '#282220', workspace: '#1C1918', accent: '#D7A477' },
]
const isDarkTheme = theme => THEMES.find(item => item.key === theme)?.dark === true

const LAYOUTS = [
  { value: 'single', label: 'Single', detail: 'Open the content sidebar in place of the navigation sidebar.' },
  { value: 'split', label: 'Split', detail: 'Keep navigation and content sidebars visible on opposite sides.' },
  { value: 'adaptive', label: 'Adaptive', detail: 'Keep navigation visible and open the content sidebar beside it.' },
]

const PI_DEFAULTS = { providers: ['openai-codex', 'openai', 'openrouter', 'opencode-go', 'xai', 'xai-api',
  'claude-subscription', 'anthropic'], models: [], fallbackModels: [], searchProvider: 'exa', codeMode: 'on',
  subagentConcurrency: 8, contextWindows: {} }

const object = value => value && typeof value === 'object' && !Array.isArray(value) ? value : null
const string = value => typeof value === 'string' && value ? value : null
const same = (a, b) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null)
const platformName = platform => ({ mac: 'Mac', linux: 'Linux', iphone: 'iPhone', ipad: 'iPad' })[platform] ?? 'Machine'

/// Synced settings from ctx, with each write shown at once until ctx catches up.
function settingsStore(ctx) {
  const written = new Map()
  function get(key) {
    const current = ctx.settings.find(setting => setting.key === key)?.value
    const write = written.get(key)
    if (!write) return current
    if (same(current, write.value) || Date.now() - write.at > 15000) {
      written.delete(key)
      return current
    }
    return write.value
  }
  async function set(key, value) {
    const saved = await call('settings.set', { key, value })
    written.set(key, { value: saved?.value ?? value, at: Date.now() })
    ctx.refresh?.().catch(() => {})
  }
  return { get, set }
}

function withTimeout(promise, ms) {
  if (!ms) return promise
  let timer
  return Promise.race([promise, new Promise((_, reject) => {
    timer = setTimeout(() => reject(Error('The machine took too long to answer.')), ms)
  })]).finally(() => clearTimeout(timer))
}

const relativeFormat = new Intl.RelativeTimeFormat(undefined, { numeric: 'auto' })
function relative(ms) {
  const seconds = (ms - Date.now()) / 1000
  for (const [unit, size] of [['year', 31536000], ['month', 2592000], ['week', 604800], ['day', 86400],
    ['hour', 3600], ['minute', 60]]) {
    if (Math.abs(seconds) >= size) return relativeFormat.format(Math.round(seconds / size), unit)
  }
  return relativeFormat.format(0, 'second')
}

function bytes(value) {
  if (value == null) return null
  const units = ['bytes', 'KB', 'MB', 'GB', 'TB', 'PB']
  let size = Math.max(0, value), unit = 0
  while (size >= 1000 && unit < units.length - 1) { size /= 1000; unit++ }
  return (unit === 0 ? size : size.toFixed(size >= 100 ? 0 : 1)) + ' ' + units[unit]
}

// MARK: Settings controls

function page(title, { detail, back, backTitle = 'Settings' } = {}, ...content) {
  return el('div', { className: 'set-page' },
    el('header', { className: 'set-head' },
      back && el('button', { type: 'button', className: 'icon-button set-back', title: 'Back to ' + backTitle,
        'aria-label': 'Back to ' + backTitle, onclick: back }, icon('arrow-left')),
      el('h1', {}, title),
      detail && el('p', { className: 'set-detail' }, detail)),
    content)
}

function section(title, detail, ...rows) {
  return el('section', { className: 'set-section' },
    (title || detail) && el('div', { className: 'set-section-head' },
      title && el('h2', {}, title), detail && el('p', { className: 'set-detail' }, detail)),
    el('div', { className: 'set-rows' }, rows))
}

function row(title, detail, ...controls) {
  return el('div', { className: 'set-row' },
    el('div', { className: 'set-row-text' }, el('div', { className: 'set-row-title' }, title),
      detail && el('div', { className: 'set-row-detail' }, detail)),
    controls.length > 0 && el('div', { className: 'set-row-control' }, controls))
}

function destination({ title, detail, status, tone, glyph, onclick }) {
  return el('button', { type: 'button', className: 'set-dest', onclick },
    el('span', { className: 'set-dest-icon' }, glyph),
    el('span', { className: 'set-dest-text' }, el('span', { className: 'set-row-title' }, title),
      detail && el('span', { className: 'set-row-detail' }, detail)),
    status && statusPill(status, tone),
    el('span', { className: 'set-chevron' }, icon('chevron-right', 12)))
}

const statusPill = (text, tone = 'neutral') => el('span', { className: 'set-status set-tone-' + tone }, el('i'), text)
const note = text => el('p', { className: 'set-note' }, text)
const failure = text => el('p', { className: 'set-error' }, text)
const empty = text => el('p', { className: 'set-empty' }, text)
const quiet = (label, onclick, disabled = false) => {
  const node = button(label, onclick, null, 'set-quiet')
  node.disabled = disabled
  return node
}

function toggle(label, checked, onchange, disabled = false) {
  return el('input', { type: 'checkbox', role: 'switch', className: 'set-switch', checked, disabled,
    'aria-label': label, onchange: event => onchange(event.target.checked) })
}

function select(label, options, value, onchange, disabled = false) {
  return el('select', { className: 'set-select', 'aria-label': label, disabled,
    onchange: event => onchange(event.target.value), value },
  options.map(option => el('option', { value: option.value }, option.label)))
}

function segmented(label, options, value, onchange) {
  return el('div', { className: 'set-seg', role: 'radiogroup', 'aria-label': label },
    options.map(option => el('button', { type: 'button', role: 'radio', title: option.title ?? option.label,
      className: option.value === value ? 'selected' : '', 'aria-checked': String(option.value === value),
      onclick: () => option.value !== value && onchange(option.value) }, option.label)))
}

// MARK: Settings

export function mountSettings(root, ctx) {
  root.classList.add('set-root')
  const store = settingsStore(ctx)
  const cache = new Map()
  const drafts = new Map()
  let route = { page: 'landing' }
  let destroyed = false
  let deferred = false
  const scroller = el('div', { className: 'set-scroll scroll' })
  root.append(scroller)

  const me = () => ctx.machines.find(status => status.isThisMachine)
  const machine = id => ctx.machines.find(status => status.machine.id === id)
  const target = id => id && id !== me()?.machine.id ? id : undefined

  function load(key, fetch) {
    let entry = cache.get(key)
    if (!entry) {
      entry = { loading: true }
      cache.set(key, entry)
      fetch().then(value => Object.assign(entry, { loading: false, value, error: null }),
        error => Object.assign(entry, { loading: false, error }))
        .finally(() => cache.get(key) === entry && render())
    }
    return entry
  }
  function forget(prefix) {
    for (const key of [...cache.keys()]) if (key.startsWith(prefix)) cache.delete(key)
    render()
  }
  const runtimes = id => load('runtimes:' + (target(id) ?? 'local'), () => call('runtimes.list', { checkForUpdates: false }, target(id)))
  const configuration = (runtime, id) => load('config:' + runtime + ':' + (target(id) ?? 'local'),
    () => call('runtimes.configuration', { runtime }, target(id)))

  function go(next) {
    route = next
    cache.clear()
    render(true)
    scroller.scrollTop = 0
  }
  const landing = () => go({ page: 'landing' })

  async function save(key, value) {
    try {
      await store.set(key, value)
    } catch (error) {
      toast(error)
    }
    render(true)
  }

  function render(force = false) {
    if (destroyed) return
    const active = document.activeElement
    if (!force && root.contains(active) && active.matches('input:not([type=checkbox]), textarea')) {
      deferred = true
      return
    }
    const top = scroller.scrollTop
    scroller.replaceChildren(view())
    scroller.scrollTop = top
  }
  root.addEventListener('focusout', () => {
    if (deferred) setTimeout(() => { deferred = false; render() })
  })

  function view() {
    switch (route.page) {
      case 'general': return general()
      case 'agents': return agents()
      case 'harness': return harness(route)
      case 'devices': return devices()
      case 'device': return machine(route.machineID) ? device(machine(route.machineID)) : devices()
      case 'dictation': return dictation()
      case 'analytics': return analytics()
      default: return landingPage()
    }
  }

  function landingPage() {
    const rows = [
      ['General', 'Version, appearance, and conversation titles.', 'settings', 'general'],
      ['Agents', 'Pi Durable, Codex, Claude Code, Grok Build, and OpenCode.', 'bot', 'agents'],
      ['Devices', 'Your Macs, Linux machines and the iOS beta.', 'container', 'devices'],
      ['Dictation', 'Your previous dictations.', 'mic', 'dictation'],
      ['Analytics and Privacy', 'How Woven Matter handles app analytics.', 'chart-line', 'analytics'],
    ]
    return page('Settings', {}, el('div', { className: 'set-list' }, rows.map(([title, detail, glyph, name]) =>
      destination({ title, detail, glyph: icon(glyph, 15), onclick: () => go({ page: name }) }))))
  }

  // MARK: General

  function general() {
    const here = me()
    const version = here?.appVersion
    return page('General', { back: landing },
      section(null, null, row(version === 'dev' ? 'Woven Matter development build' : version ? 'Woven Matter ' + version : 'Woven Matter',
        here ? 'Running on ' + here.machine.name + '. Use Updates in the Mac app to update your machines.' : null)),
      section('Appearance', null,
        el('div', { className: 'set-themes', role: 'radiogroup', 'aria-label': 'Theme' },
          [false, true].map(dark => el('div', { className: 'set-theme-row' },
            THEMES.filter(theme => Boolean(theme.dark) === dark).map(themeButton)))),
        row('Sidebar layout', LAYOUTS.find(layout => layout.value === ctx.layout)?.detail,
          segmented('Sidebar layout', LAYOUTS, ctx.layout, value => { ctx.setLayout(value); render(true) }))),
      titlesSection(here))
  }

  function themeButton(theme) {
    const selected = ctx.theme === theme.key
    return el('button', { type: 'button', role: 'radio', 'aria-checked': String(selected), 'aria-label': theme.title,
      className: 'set-theme' + (selected ? ' selected' : ''), onclick: () => { ctx.setTheme(theme.key); render(true) } },
    el('span', { className: 'set-theme-preview', style: { background: theme.workspace } },
      el('span', { className: 'set-theme-rail', style: { background: theme.rail } }),
      el('span', { className: 'set-theme-lines' }, [23, 38, 30].map((width, index) => el('i', {
        style: { width: width + 'px', background: theme.accent, opacity: index ? '0.35' : '1' } }))),
      selected && el('span', { className: 'set-theme-check' }, icon('check', 10))),
    el('span', { className: 'set-theme-title' }, theme.title))
  }

  function titlesSection(here) {
    const enabled = store.get('titles.enabled') !== false
    const model = string(store.get('titles.model')) ?? 'gpt-6-luna'
    const thinking = string(store.get('titles.thinking')) ?? 'medium'
    const codex = runtimes().value?.find(status => status.runtime === 'codex')
    const signedIn = codex?.signedIn === true
    const account = !runtimes().value ? 'Checking…' : !codex?.installed ? 'Codex isn’t installed'
      : signedIn ? 'Signed in' : 'Not signed in'
    const rows = [
      row('Generate titles', null, toggle('Generate titles', enabled, value => save('titles.enabled', value))),
      destination({ title: 'Codex account', glyph: runtimeIcon('codex', 15), status: account,
        tone: !codex ? 'neutral' : signedIn ? 'good' : 'warning',
        onclick: () => go({ page: 'harness', runtime: 'codex', scope: 'global', back: { page: 'general' }, backTitle: 'General' }) }),
    ]
    if (enabled && signedIn) {
      const options = configuration('codex')
      const choices = (list, selected) => {
        const ids = (list ?? []).map(option => option.id)
        return (ids.includes(selected) ? ids : [selected, ...ids]).map(id => ({ value: id,
          label: list?.find(option => option.id === id)?.name ?? id }))
      }
      const thinkingLabel = id => ({ value: id, label: id[0].toUpperCase() + id.slice(1) })
      rows.push(
        row('Model', null, select('Title model', choices(options.value?.models, model), model,
          value => save('titles.model', value))),
        row('Thinking level', null, select('Title thinking level',
          choices(options.value?.thinkingLevels, thinking).map(option => thinkingLabel(option.value)), thinking,
          value => save('titles.thinking', value))),
        el('div', { className: 'row' }, quiet(options.loading ? 'Checking…' : 'Refresh options',
          () => forget('config:codex'), options.loading)))
      if (options.error) rows.push(failure(options.error.message))
      else if (!options.loading && !options.value) rows.push(note('Start a chat with Codex on this machine to see its options.'))
    } else if (enabled && codex) rows.push(note('Sign in to Codex to choose a model and thinking level.'))
    return section('Conversation titles', 'Names new chats from their first message using your Codex account on '
      + (here?.machine.name ?? 'this machine') + '. Otherwise a chat is named with the message’s first words.', rows)
  }

  // MARK: Agents

  function runtimeState(status, loading) {
    if (!status) return [loading ? 'Checking' : 'Unavailable', 'neutral']
    if (!status.installed) return ['Not installed', 'neutral']
    if (status.installingAdapter) return ['Setting up', 'neutral']
    if (status.adapterInstalled === false) return ['Adapter required', 'warning']
    if (status.signedIn === false) return ['Sign in required', 'warning']
    if (status.signedIn) return ['Signed in', 'good']
    return ['Installed', status.runtime === 'piDurable' ? 'good' : 'neutral']
  }

  function agents() {
    const list = runtimes()
    return page('Agents', { back: landing },
      el('div', { className: 'set-list' }, RUNTIMES.map(([runtime, title]) => {
        const [status, tone] = runtimeState(list.value?.find(item => item.runtime === runtime), list.loading)
        return destination({ title, status, tone, glyph: runtimeIcon(runtime, 15),
          onclick: () => go({ page: 'harness', runtime, scope: 'global', back: { page: 'agents' }, backTitle: 'Agents' }) })
      })),
      list.error && failure(list.error.message))
  }

  function harness(current) {
    const { runtime, machineID } = current
    const scoped = machineID ? machine(machineID) : null
    const scope = current.scope ?? 'global'
    const statusMachine = scope === 'global' ? me()?.machine.id : scope
    const ownHere = me() && store.get(`agentDefaults.${runtime}.${me().machine.id}`) != null
    const picker = !machineID && (ctx.machines.length > 1 || scope !== 'global' || ownHere)
    const detail = scoped ? 'In ' + scoped.machine.name + '.'
      : runtime === 'piDurable' ? 'An agent for every device, powered by the Pi Durable SDK.' : null
    return page(runtimeName(runtime), { detail, back: () => go(current.back ?? { page: 'agents' }), backTitle: current.backTitle ?? 'Agents' },
      picker && section(null, null, row('Applies to', scope === 'global' ? 'Every device without its own settings.' : null,
        select('Applies to', [{ value: 'global', label: 'All devices' },
          ...ctx.machines.map(status => ({ value: status.machine.id, label: status.machine.name }))], scope,
        value => { route = { ...current, scope: value }; render(true) }))),
      statusSection(runtime, statusMachine),
      runtime === 'piDurable' && piModels(scope),
      defaultsSection(runtime, scope),
      runtime === 'piDurable' && piMore(scope))
  }

  function statusSection(runtime, machineID) {
    const list = runtimes(machineID)
    const status = list.value?.find(item => item.runtime === runtime)
    const [label, tone] = runtimeState(status, list.loading)
    const name = machine(machineID)?.machine.name
    return section('Status', name ? 'On ' + name + '.' : null,
      row('Status', status?.detail, statusPill(label, tone)),
      status?.version && row('Version', null, el('span', { className: 'set-value' }, status.version)),
      status?.adapterVersion && row('Adapter', null, el('span', { className: 'set-value' }, status.adapterVersion)),
      list.error && failure(list.error.message))
  }

  /// The defaults keys of a runtime in a scope, and whether that machine follows every machine's.
  function defaultsState(runtime, scope) {
    const sharedKey = 'agentDefaults.' + runtime
    const key = scope === 'global' ? sharedKey : sharedKey + '.' + scope
    const shared = object(store.get(sharedKey)) ?? {}
    const own = scope === 'global' ? shared : object(store.get(key))
    const usesShared = scope !== 'global' && (runtime === 'piDurable'
      ? store.get('piDurable.' + scope) == null : own == null)
    const stored = scope === 'global' ? shared : own ?? {}
    return { key, shared, stored, resolved: scope !== 'global' && own == null ? shared : stored, usesShared }
  }

  async function saveDefault(runtime, scope, field, value) {
    const { key } = defaultsState(runtime, scope)
    const next = { ...(object(store.get(key)) ?? {}) }
    if (field === 'model' && next.model !== value) delete next.thinking
    if (value == null) delete next[field]
    else next[field] = value
    await save(key, Object.keys(next).length === 0 && scope === 'global' ? null : next)
    if (field === 'model') forget('config:' + runtime)
  }

  async function setSharing(runtime, scope, shared) {
    const { key } = defaultsState(runtime, scope)
    try {
      if (runtime === 'piDurable') {
        await store.set('piDurable.' + scope, shared ? null : { ...PI_DEFAULTS, ...(object(store.get('piDurable')) ?? {}) })
      }
      await store.set(key, shared ? null : { ...(object(store.get('agentDefaults.' + runtime)) ?? {}) })
    } catch (error) {
      toast(error)
    }
    render(true)
  }

  function defaultsSection(runtime, scope) {
    const state = defaultsState(runtime, scope)
    const machineID = scope === 'global' ? undefined : scope
    const options = configuration(runtime, machineID)
    const config = options.value
    const locked = state.usesShared
    const inherited = 'Use agent default'
    const labelOf = (list, id) => list?.find(option => option.id === id)?.name ?? id
    function choice(title, field, list) {
      const value = string(state.stored[field])
      const effective = string(state.resolved[field])
      const ids = (list ?? []).map(option => option.id)
      const values = ['', ...(value && !ids.includes(value) ? [value] : []), ...ids]
      const detail = effective ? value == null ? 'Current default: ' + labelOf(list, effective)
        : list?.find(option => option.id === effective)?.detail : null
      return row(title, detail, select(title, values.map(id => ({ value: id, label: id ? labelOf(list, id) : inherited })),
        value ?? '', next => saveDefault(runtime, scope, field, next || null), locked))
    }
    const model = string(state.resolved.model) ?? config?.model
    const levels = (model && config?.modelThinkingLevels?.[model]) ?? config?.thinkingLevels
    const tools = Array.isArray(state.resolved.tools) ? state.resolved.tools
      : Array.isArray(store.get('tools.defaults')) ? store.get('tools.defaults') : STANDARD_TOOLS
    const toolsOn = tools.some(tool => tool !== 'goals')
    const count = TOOL_GROUPS.filter(([key]) => tools.includes(key)).length
    const setTools = list => saveDefault(runtime, scope, 'tools', [...new Set(list)].sort())
    return section('Defaults for new chats', 'You can change these in each chat.',
      scope !== 'global' && row('Use shared chat settings', state.usesShared
        ? 'Models, thinking, permissions, and tool defaults follow All devices.' : 'Defaults apply only to this device.',
      toggle('Use shared chat settings', state.usesShared, value => setSharing(runtime, scope, value))),
      choice('Permissions', 'permission', config?.permissionModes),
      runtime !== 'piDurable' && choice('Model', 'model', config?.models),
      choice('Thinking level', 'thinking', levels),
      config && !config.permissionModes?.length && note('Permissions are managed by this agent.'),
      config && !levels?.length && note('This model has no thinking-level options.'),
      el('details', { className: 'set-summary' },
        el('summary', {}, icon('chevron-down', 12), el('span', { className: 'set-row-title' }, 'Woven MCP'),
          el('span', { className: 'spacer' }), el('span', { className: 'set-value' }, count ? `${count} of ${TOOL_GROUPS.length} tools` : 'Off')),
        el('div', { className: 'set-rows' },
          row('Enable Woven MCP', null, toggle('Enable Woven MCP', toolsOn,
            value => setTools(value ? STANDARD_TOOLS : []), locked)),
          toolsOn && TOOL_GROUPS.map(([key, title]) => row(title, null, toggle(title, tools.includes(key),
            value => setTools(value ? [...tools, key] : tools.filter(tool => tool !== key)), locked))),
          note('Scheduled task access, session limits, and connected apps are set in Settings → MCP → Woven MCP in the Woven Matter app.'))),
      el('div', { className: 'row' }, quiet(options.loading ? 'Refreshing…' : 'Refresh options',
        () => forget('config:' + runtime), options.loading)),
      options.error ? failure(options.error.message)
        : !options.loading && !config && note(`Start a chat with ${runtimeName(runtime)} on this machine to see its options.`))
  }

  function piSettings(scope) {
    const own = scope === 'global' ? null : object(store.get('piDurable.' + scope))
    return { ...PI_DEFAULTS, ...(object(store.get('piDurable')) ?? {}), ...(own ?? {}) }
  }

  function writePi(scope, patch) {
    return save(scope === 'global' ? 'piDurable' : 'piDurable.' + scope, { ...piSettings(scope), ...patch })
  }

  function piModels(scope) {
    const state = defaultsState('piDurable', scope)
    const options = configuration('piDurable', scope === 'global' ? undefined : scope)
    const models = options.value?.models ?? []
    const value = string(state.resolved.model)
    const ids = models.map(model => model.id)
    return section('Models', null, row('Default model', null, select('Default model', [{ value: '', label: 'First available model' },
      ...(value && !ids.includes(value) ? [{ value, label: value }] : []),
      ...models.map(model => ({ value: model.id, label: model.name || model.id }))], value ?? '',
    next => saveDefault('piDurable', scope, 'model', next || null), state.usesShared)))
  }

  function piMore(scope) {
    const settings = piSettings(scope)
    const locked = defaultsState('piDurable', scope).usesShared
    const count = Math.min(24, Math.max(2, Number(settings.subagentConcurrency) || 8))
    return section('More', null,
      row('Code mode', 'Runs JavaScript that calls the agent’s tools, and each call keeps its normal permissions. On adds code mode alongside the other tools. Only routes all tool calls through code mode. Off uses standard tool calls. Changes apply between turns.',
        select('Code mode', [['on', 'On'], ['only', 'Only'], ['off', 'Off']].map(([value, label]) => ({ value, label })),
          settings.codeMode, value => writePi(scope, { codeMode: value }), locked)),
      row('Subagents', 'Active per conversation. Applies to new conversations. The parent agent does not count.',
        select('Maximum active subagents per conversation', Array.from({ length: 23 }, (_, index) =>
          ({ value: String(index + 2), label: 'Up to ' + (index + 2) })), String(count),
        value => writePi(scope, { subagentConcurrency: Number(value) }), locked)))
  }

  // MARK: Devices

  function machineStatus(status) {
    if (status.isThisMachine) return ctx.connected ? ['Ready', 'good'] : ['Offline', 'warning']
    if (status.online && !status.syncs) return ['Can’t sync', 'warning']
    return status.online ? ['Online', 'good'] : ['Offline', 'warning']
  }

  const whereIs = status => status.address ? status.address + (status.port ? ':' + status.port : '')
    : platformName(status.machine.platform)

  function devices() {
    const here = me()
    const others = ctx.machines.filter(status => !status.isThisMachine)
      .sort((a, b) => a.machine.name.localeCompare(b.machine.name))
    const open = status => () => go({ page: 'device', machineID: status.machine.id })
    const phones = load('devices', () => call('devices.list'))
    const hereTitle = here?.machine.platform === 'mac' ? 'This Mac' : 'This machine'
    return page('Devices', { back: landing },
      section(hereTitle, 'Add it to projects from the sidebar.', here
        ? destination({ title: here.machine.name, detail: hereTitle, glyph: icon('monitor', 15),
          status: machineStatus(here)[0], tone: machineStatus(here)[1], onclick: open(here) })
        : row(hereTitle, null, statusPill('Starting'))),
      section('Other devices', 'Agents and files on your other machines.', others.length
        ? el('div', { className: 'set-list' }, others.map(status => destination({ title: status.machine.name,
          detail: whereIs(status), glyph: icon(status.machine.platform === 'linux' ? 'terminal' : 'monitor', 15),
          status: machineStatus(status)[0], tone: machineStatus(status)[1], onclick: open(status) })))
        : empty('No other devices yet.'), note('Add a device from Settings → Devices in the Woven Matter app on a Mac.')),
      section('iOS', 'Woven Matter for iPhone and iPad is in beta and available only through TestFlight.',
        phones.error && failure(phones.error.message),
        (phones.value ?? []).map(status => row(status.device.name, status.lastSyncedAt
          ? 'Last synced ' + relative(status.lastSyncedAt) + '.' : 'Not synced yet.')),
        phones.value?.length === 0 && empty('No iPhone or iPad yet.')))
  }

  function device(status) {
    const id = status.machine.id
    const [label, tone] = machineStatus(status)
    const storage = status.online || status.isThisMachine
      ? load('storage:' + id, () => call('machines.storage', {}, target(id))) : null
    const custom = string(store.get('device.name.' + id))
    const own = status.machine.ownName ?? (custom ? null : status.machine.name)
    const draft = drafts.get(id)
    const input = el('input', { type: 'text', className: 'set-input', placeholder: own ?? '', maxLength: 100,
      'aria-label': 'Appears as', value: draft ?? custom ?? '',
      oninput: event => { drafts.set(id, event.target.value); saveName.disabled = stored(event.target.value) === (custom ?? '') },
      onkeydown: event => { if (event.key === 'Enter') saveName.click() } })
    const stored = text => {
      const name = text.trim().slice(0, 100)
      return name === own ? '' : name
    }
    const saveName = quiet('Save', async () => {
      const name = stored(input.value)
      input.disabled = saveName.disabled = true
      try {
        await store.set('device.name.' + id, name || null)
        drafts.delete(id)
      } catch (error) {
        toast('Couldn’t save the name. ' + error.message)
      }
      render(true)
    }, stored(draft ?? custom ?? '') === (custom ?? ''))
    const list = !status.isThisMachine && status.online ? runtimes(id) : null
    return page(status.machine.name, { detail: whereIs(status), back: () => go({ page: 'devices' }), backTitle: 'Devices' },
      section(null, null,
        row('Status', !status.isThisMachine && status.online && !status.syncs
          ? 'It runs another release, with a different library. Update the machine that’s behind.' : null,
        statusPill(label, tone)),
        row('Appears as', 'How this device is named everywhere.', input, saveName)),
      !status.isThisMachine && section('Agents', null,
        !list ? empty('Start this device or refresh to check for agents.')
          : list.loading ? empty('Checking…')
            : list.error ? failure(list.error.message)
              : el('div', { className: 'set-list' }, RUNTIMES.map(([runtime, title]) => {
                const entry = list.value?.find(item => item.runtime === runtime)
                if (!entry) return null
                const [text, state] = runtimeState(entry)
                return destination({ title, detail: entry.version ?? null, status: text, tone: state,
                  glyph: runtimeIcon(runtime, 15), onclick: () => go({ page: 'harness', runtime, machineID: id, scope: id,
                    back: { page: 'device', machineID: id }, backTitle: status.machine.name }) })
              }))),
      section('Details', null,
        row('Platform', null, el('span', { className: 'set-value' }, platformName(status.machine.platform))),
        status.appVersion && row('Woven Matter', null, el('span', { className: 'set-value' }, status.appVersion)),
        status.address && row('Address', null, el('span', { className: 'set-value' }, whereIs(status))),
        storage && row('Storage', null, el('span', { className: 'set-value' }, storage.loading ? 'Checking…'
          : storage.value ? `${bytes(storage.value.availableBytes)} available of ${bytes(storage.value.capacityBytes)}` : 'Unavailable'))))
  }

  // MARK: Dictation and analytics

  function dictation() {
    const index = route.index ?? 0
    const size = 20
    const records = load('dictation:' + index, () => call('dictation.list', { limit: size + 1, offset: index * size }))
    const shown = (records.value ?? []).slice(0, size)
    const turn = next => () => { route = { ...route, index: next }; render(true); scroller.scrollTop = 0 }
    return page('Dictation', { back: landing, detail: 'Dictate into conversations and notes from the Woven Matter app on a Mac.' },
      section('History', 'Your completed dictations. Click an entry to see it in full.',
        records.error && failure(records.error.message),
        records.loading && empty('Loading…'),
        records.value && shown.length === 0 && empty('Completed dictations will appear here when you stop recording.'),
        shown.map(record => el('div', { className: 'set-dictation' },
          el('button', { type: 'button', className: 'set-dictation-text', title: 'Show in full',
            onclick: event => event.currentTarget.classList.toggle('open') }, record.text),
          el('div', { className: 'row set-row-detail' },
            el('span', {}, shortDate(record.recordedAt) + ' · ' + (machine(record.machineID)?.machine.name ?? 'Removed machine')),
            el('span', { className: 'spacer' }),
            iconButton('Copy', 'copy', async () => {
              await navigator.clipboard.writeText(record.text)
              toast('Copied')
            })))),
        (index > 0 || (records.value?.length ?? 0) > size) && el('div', { className: 'row set-pager' },
          Object.assign(iconButton('Previous page', 'arrow-left', turn(index - 1)), { disabled: index === 0 }),
          el('span', { className: 'set-row-detail' }, 'Page ' + (index + 1)),
          Object.assign(iconButton('Next page', 'arrow-right', turn(index + 1)), { disabled: (records.value?.length ?? 0) <= size }))))
  }

  function analytics() {
    const link = (label, href) => el('a', { href, target: '_blank', rel: 'noopener noreferrer' }, label)
    const enabled = store.get('analytics.enabled') !== false
    return page('Analytics and Privacy', { back: landing, detail: 'We collect analytics to estimate daily, weekly, and monthly active users and to check that our update process is working correctly. We record app opens, qualifying activity, and update progress, without collecting the details of your actions.' },
      section('Woven Matter app analytics', 'Analytics use a random ID shared by the devices connected to your library, along with basic app, system, and update version information. Creating or editing content, starting a session, or sending a message counts as active use; simply opening the app or running it in the background does not. Analytics do not include your content, messages, or credentials. Information you send to connected third-party services, including cloud inference providers, is governed by their privacy policies. App analytics are on by default. You can disable them for your library by turning off “Share product analytics” at the bottom of this page. Offline devices receive the choice when they reconnect.'),
      section('Approximate country only', 'PostHog receives a network IP to process an analytics request and infer approximate country. We configure it to discard stored client IP data and retain only country location fields. City, region, postal code, coordinates, and location time zone are excluded. App country reflects your Macs’ connections, which can differ from a connected device’s location. VPNs and proxies can change the reported country.'),
      section('Processor, retention, and contact', 'We use PostHog Cloud in the United States to process app analytics. Access within Woven Matter is restricted to authorized team members. PostHog and its service providers process the data to provide the service. The service’s reporting window and deletion behavior follow its published retention documentation; a reporting window is not a promise of automatic deletion. Turning collection off does not erase previously delivered events. For privacy questions or deletion requests, email support@wovenmatter.com.',
      el('div', { className: 'set-links' },
        link('support@wovenmatter.com', 'mailto:support@wovenmatter.com'), link('Privacy policy', 'https://wovenmatter.com/privacy'),
        link('PostHog privacy policy', 'https://posthog.com/privacy'),
        link('PostHog retention documentation', 'https://posthog.com/docs/data/events-retention'))),
      section(null, null, row('Share product analytics', null,
        toggle('Share product analytics', enabled, value => save('analytics.enabled', value)))))
  }

  render(true)
  return {
    update() { render() },
    destroy() { destroyed = true },
  }
}

// MARK: Usage

const PROVIDERS = [
  ['codex', 'Codex', 'Codex / OpenAI', '#0D8F5A', '#45AB7F', 'https://chatgpt.com/codex/settings/usage'],
  ['claude', 'Claude', 'Claude', '#C46B3C', '#D98852', 'https://claude.ai/settings/usage'],
  ['grok', 'Grok', 'Grok / xAI', '#0B93A8', '#36A9B4', 'https://grok.com/?_s=usage'],
  ['cursor', 'Cursor', 'Cursor', '#4D69D8', '#6F86E2', 'https://cursor.com/dashboard?tab=usage'],
  ['opencode-go', 'OpenCode Go', 'OpenCode Go', '#8E2F9E', '#DDA0E4', 'https://opencode.ai/auth'],
  ['openrouter', 'OpenRouter', 'OpenRouter', '#E05D8B', '#E8789F', 'https://openrouter.ai/settings/credits'],
  ['unknown', 'Unknown', 'Unknown', '#8A8F98', '#B0B5BE', null],
].map(([id, name, billing, light, dark, dashboard]) => ({ id, name, billing, light, dark, dashboard }))
const provider = id => PROVIDERS.find(item => item.id === id) ?? PROVIDERS.at(-1)

const RANGES = {
  last7Days: ['7D', '7 days', 7 * 86400e3], last30Days: ['30D', '30 days', 30 * 86400e3],
  last90Days: ['90D', '90 days', 90 * 86400e3], allTime: ['All', 'All time'],
  last24Hours: ['24H', '24 hours', 86400e3], today: ['Today', 'Today'], yesterday: ['Yest.', 'Yesterday'],
}
const hourly = range => range === 'today' || range === 'yesterday' || range === 'last24Hours'
const EARLIEST_USAGE = Date.UTC(2023, 0, 1)
const UNPRICEABLE = new Set(['<synthetic>', 'synthetic', 'opus', 'sonnet', 'haiku', 'fable'])

function interval(range, now = Date.now()) {
  const today = new Date(now)
  today.setHours(0, 0, 0, 0)
  if (range === 'today') return [today.getTime(), now]
  if (range === 'yesterday') {
    const yesterday = new Date(today)
    yesterday.setDate(yesterday.getDate() - 1)
    return [yesterday.getTime(), today.getTime()]
  }
  if (range === 'allTime') return [0, now]
  return [now - RANGES[range][2], now]
}

function providerOf(runtime, model) {
  if (runtime === 'codex') return 'codex'
  if (runtime === 'claudeCode') return 'claude'
  if (runtime === 'grokBuild') return 'grok'
  const prefix = model.split('/')[0].toLowerCase()
  const routes = { openai: 'codex', 'openai-codex': 'codex', anthropic: 'claude', claude: 'claude', xai: 'grok',
    grok: 'grok', openrouter: 'openrouter', 'opencode-go': 'opencode-go', opencode: 'opencode-go' }
  if (routes[prefix]) return routes[prefix]
  const lower = model.toLowerCase()
  if (lower.startsWith('gpt') || lower.startsWith('o3') || lower.startsWith('o4')) return 'codex'
  if (lower.startsWith('claude')) return 'claude'
  if (lower.startsWith('grok')) return 'grok'
  return 'unknown'
}

function sample(group, index) {
  const bare = group.model.split('/').pop() || group.model
  const family = bare.replace(/-\d{8}$/, '')
  const harness = runtimeName(group.runtime)
  const id = provider(providerOf(group.runtime, group.model)).id
  const amounts = group.amounts
  return { id: group.machineID + ':' + index, provider: id, timestamp: group.latest, machineID: group.machineID,
    sessionID: group.sessionID ?? (group.nativeSessionID ? group.runtime + ':' + group.nativeSessionID : ''),
    wovenSessionID: group.sessionID ?? null, model: group.model, family: family || 'Unknown', harness,
    application: group.inWoven ? 'Woven Matter' : harness, input: amounts.input, cacheRead: amounts.cacheRead,
    cacheWrite: amounts.cacheWrite, output: amounts.output, requests: amounts.requests,
    cost: amounts.cost > 0 ? amounts.cost : null }
}

const totalTokens = item => item.input + item.cacheRead + item.cacheWrite + item.output

function summarize(samples) {
  const sum = { input: 0, cacheRead: 0, cacheWrite: 0, output: 0, requests: 0, cost: null, sessions: 0 }
  const sessions = new Set()
  for (const item of samples) {
    sum.input += item.input; sum.cacheRead += item.cacheRead; sum.cacheWrite += item.cacheWrite
    sum.output += item.output; sum.requests += item.requests
    if (item.cost != null) sum.cost = (sum.cost ?? 0) + item.cost
    sessions.add(item.sessionID)
  }
  sum.sessions = sessions.size
  sum.tokens = totalTokens(sum)
  return sum
}

function rateFor(table, model) {
  let key = model.trim().toLowerCase()
  if (key.includes('[')) key = key.slice(0, key.indexOf('['))
  const bare = key.split('/').pop()
  if (!bare || UNPRICEABLE.has(bare)) return null
  if (table[key] || table[bare]) return table[key] ?? table[bare]
  const routed = bare.startsWith('cursor-') ? bare.slice(7) : bare
  if (table[routed]) return table[routed]
  const undated = routed.replace(/-\d{8}$/, '')
  return table[undated] ?? table[undated.replaceAll('.', '-')] ?? null
}

/// A cost the provider reported wins, scaled across the list-price split.
function estimate(samples, table) {
  const total = { input: 0, cacheRead: 0, cacheWrite: 0, output: 0, reported: 0, cacheSavings: 0, priced: 0, unpriced: 0 }
  const rates = new Map()
  for (const item of samples) {
    if (!rates.has(item.model)) rates.set(item.model, rateFor(table, item.model))
    const rate = rates.get(item.model)
    const tokens = totalTokens(item)
    const reported = item.cost != null && Number.isFinite(item.cost) && item.cost > 0 ? item.cost : null
    if (!rate) {
      if (reported) { total.reported += reported; total.priced += tokens } else total.unpriced += tokens
      continue
    }
    const parts = { input: item.input * rate.input, cacheRead: item.cacheRead * rate.cacheRead,
      cacheWrite: item.cacheWrite * rate.cacheWrite, output: item.output * rate.output }
    const list = parts.input + parts.cacheRead + parts.cacheWrite + parts.output
    total.priced += tokens
    if (reported && list <= 0) { total.reported += reported; continue }
    const scale = reported ? reported / list : 1
    for (const key of Object.keys(parts)) total[key] += parts[key] * scale
    total.cacheSavings += item.cacheRead * Math.max(0, rate.input - rate.cacheRead) * scale
  }
  total.total = total.input + total.cacheRead + total.cacheWrite + total.output + total.reported
  total.hasPrice = total.priced > 0
  total.unpricedShare = total.priced + total.unpriced > 0 ? total.unpriced / (total.priced + total.unpriced) : 0
  return total
}

const usdFormat = new Intl.NumberFormat(undefined, { style: 'currency', currency: 'USD', minimumFractionDigits: 2, maximumFractionDigits: 2 })
const usdWhole = new Intl.NumberFormat(undefined, { style: 'currency', currency: 'USD', maximumFractionDigits: 0 })
const usdFine = new Intl.NumberFormat(undefined, { style: 'currency', currency: 'USD', minimumFractionDigits: 3, maximumFractionDigits: 3 })
function tokens(value) {
  for (const [size, suffix] of [[1e9, 'B'], [1e6, 'M'], [1e3, 'K']]) {
    if (value >= size) return (value / size).toFixed(1) + suffix
  }
  return Math.round(value).toLocaleString()
}
const usd = value => value > 0 && value < 0.01 ? '<$0.01' : usdFormat.format(value)
const shortUSD = value => value >= 1000 ? '$' + tokens(value).replace('.0', '') : value >= 100 ? usdWhole.format(value) : usd(value)
const percent = fraction => Math.round(fraction * 100) + '%'
const count = (value, unit) => value.toLocaleString() + ' ' + unit + (value === 1 ? '' : 's')

function resetText(at, now = Date.now()) {
  const seconds = (at - now) / 1000
  if (seconds <= 0) return 'Resets soon'
  const minutes = Math.ceil(seconds / 60)
  if (minutes < 60) return `Resets in ${minutes}m`
  if (minutes < 1440) return `Resets in ${Math.floor(minutes / 60)}h` + (minutes % 60 ? ` ${minutes % 60}m` : '')
  const date = new Date(at)
  if (seconds < 7 * 86400) return 'Resets ' + date.toLocaleString([], { weekday: 'short', hour: 'numeric' })
  return 'Resets ' + date.toLocaleDateString([], { month: 'short', day: 'numeric' })
}

/// Every machine's readings as one list of accounts, as UsageLimit.merged does.
function mergeLimits(readings) {
  const order = []
  const accounts = new Map()
  const whole = new Set(readings.flatMap(reading => reading.limits)
    .filter(limit => limit.account && !limit.account.startsWith('/')).map(limit => limit.provider + '\n' + limit.account))
  const account = limit => {
    if (!limit.account.startsWith('/')) return limit.account
    const matches = [...whole].filter(key => key.startsWith(limit.provider + '\n') && key.endsWith(limit.account))
    return matches.length === 1 ? matches[0].slice(limit.provider.length + 1) : limit.account
  }
  for (const { machineID, limits } of readings) {
    for (const limit of limits) {
      if (!limit.account && limit.error != null) continue
      const key = limit.provider + '\n' + (limit.account ? account(limit) : 'machine:' + machineID + '\n' + limit.accountLabel)
      const merged = accounts.get(key)
      if (!merged) {
        order.push(key)
        accounts.set(key, { limit, machineIDs: [machineID] })
        continue
      }
      if (!merged.machineIDs.includes(machineID)) merged.machineIDs.push(machineID)
      const current = merged.limit
      const better = (current.error != null) !== (limit.error != null) ? limit.error == null : limit.checkedAt > current.checkedAt
      if (better) merged.limit = limit
    }
  }
  return order.map(key => accounts.get(key))
}

const svg = (tag, attrs = {}, ...children) => {
  const node = document.createElementNS('http://www.w3.org/2000/svg', tag)
  for (const [key, value] of Object.entries(attrs)) if (value != null) node.setAttribute(key, value)
  node.append(...children.flat(Infinity).filter(Boolean))
  return node
}

function niceMax(value) {
  if (value <= 0) return 1
  const power = 10 ** Math.floor(Math.log10(value))
  return [1, 2, 2.5, 5, 10].map(step => step * power).find(step => step >= value)
}

function readStored(key, allowed, fallback) {
  try {
    const value = localStorage.getItem('woven.usage.' + key)
    return allowed.includes(value) ? value : fallback
  } catch { return fallback }
}
function remember(key, value) {
  try { localStorage.setItem('woven.usage.' + key, value) } catch { /* Private browsing keeps the default. */ }
}

export function mountUsage(root, ctx) {
  root.classList.add('usage-root')
  const state = {
    page: readStored('page', ['analytics', 'limits'], 'analytics'),
    range: readStored('range', Object.keys(RANGES), 'last30Days'),
    style: readStored('chart-style', ['lines', 'bars'], 'lines'),
    metric: readStored('chart-metric', ['tokens', 'apiEstimate'], 'tokens'),
    filters: { search: '', machines: new Set(), providers: new Set(), model: '', harness: '' },
    data: null, error: null, refreshing: false, lastRead: 0, sessionsShown: 12,
    prices: { table: null, fetchedAt: null, error: null, loading: false },
    limits: null, limitsLoading: false, phones: [],
  }
  let generation = 0, limitGeneration = 0, destroyed = false, wasConnected = ctx.connected, frame = 0

  const toolbar = el('div', { className: 'toolbar usage-toolbar' })
  const banner = el('div', { className: 'usage-banner-slot' })
  const body = el('div', { className: 'usage-body' })
  const search = el('input', { type: 'search', className: 'usage-search', placeholder: 'Search',
    title: 'Search model, harness, or app', 'aria-label': 'Search usage',
    oninput: event => { state.filters.search = event.target.value; renderAnalytics() } })
  const asideBody = el('div', { className: 'usage-aside-body' })
  const aside = el('aside', { className: 'usage-aside scroll' }, search, asideBody)
  const main = el('div', { className: 'usage-main scroll' })
  const split = el('div', { className: 'usage-split' }, aside, main)
  const limitsView = el('div', { className: 'usage-limits scroll' })
  root.append(toolbar, banner, body)
  const resize = new ResizeObserver(() => {
    cancelAnimationFrame(frame)
    frame = requestAnimationFrame(() => state.page === 'analytics' && renderMain())
  })
  resize.observe(main)

  const dark = () => isDarkTheme(ctx.theme)
  const color = id => dark() ? provider(id).dark : provider(id).light
  const machineName = id => ctx.machines.find(status => status.machine.id === id)?.machine.name
    ?? state.phones.find(status => status.device.id === id)?.device.name ?? 'Removed machine'

  // MARK: Loading

  async function refresh({ limits = false, silent = false } = {}) {
    const current = ++generation
    state.lastRead = Date.now()
    if (!silent) { state.refreshing = true; render() }
    try {
      const range = state.range
      const [start, end] = interval(range)
      const report = await call('usage.read', { start, end: range === 'yesterday' ? end : end + 1000,
        periodSeconds: hourly(range) ? 3600 : 86400, timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone })
      if (current !== generation || destroyed) return
      state.data = { range, generatedAt: Date.now(), report, samples: report.groups.map(sample) }
      if (!silent) state.error = null
    } catch (error) {
      if (!silent && current === generation) state.error = error.message
    } finally {
      if (current === generation) { state.refreshing = false; render() }
    }
    if (limits) readLimits()
  }

  async function readLimits() {
    const current = ++limitGeneration
    state.limitsLoading = true
    render()
    const machines = ctx.machines
    const asks = machines.map(status => status.isThisMachine || status.online
      ? withTimeout(call('usage.limits', {}, status.isThisMachine ? undefined : status.machine.id),
        status.isThisMachine ? 0 : 45000).then(limits => ({ limits }), error => ({ error }))
      : Promise.resolve(null))
    const answers = await Promise.all(asks)
    if (current !== limitGeneration || destroyed) return
    state.limitsLoading = false
    const local = answers[machines.findIndex(status => status.isThisMachine)]
    if (local?.error) {
      state.error = local.error.message
      render()
      return
    }
    const readings = machines.map((status, index) => answers[index]?.limits && { machineID: status.machine.id, limits: answers[index].limits }).filter(Boolean)
    state.limits = {
      accounts: mergeLimits(readings).filter(merged => provider(merged.limit.provider).id === merged.limit.provider && merged.limit.provider !== 'unknown'),
      unreached: machines.filter((status, index) => !status.isThisMachine && !answers[index]?.limits).map(status => status.machine.name),
    }
    render()
  }

  async function loadPrices(force = false) {
    const prices = state.prices
    if (!force && (prices.table || prices.loading)) return
    prices.loading = true
    render()
    try {
      const table = await call('usage.prices', { refresh: force })
      prices.table = table.prices ?? {}
      prices.fetchedAt = table.fetchedAt
      prices.error = null
    } catch (error) {
      prices.error = error.message
    } finally {
      prices.loading = false
      render()
    }
  }

  // MARK: Frame

  function render() {
    if (destroyed) return
    renderToolbar()
    banner.replaceChildren(state.error ? el('div', { className: 'usage-banner row' }, icon('triangle-alert', 14),
      el('span', {}, state.error)) : '')
    if (state.page === 'analytics') {
      if (body.firstChild !== split) body.replaceChildren(split)
      renderAnalytics()
    } else {
      if (body.firstChild !== limitsView) body.replaceChildren(limitsView)
      renderLimits()
    }
  }

  function renderToolbar() {
    const busy = state.refreshing || state.page === 'limits' && state.limitsLoading
    const refreshButton = iconButton(busy ? 'Refreshing' : 'Refresh', 'rotate-ccw', () => {
      refresh({ limits: state.page === 'limits' })
      if (state.page === 'analytics' && state.metric === 'apiEstimate') loadPrices(true)
    })
    refreshButton.disabled = busy
    refreshButton.classList.toggle('usage-spinning', busy)
    toolbar.replaceChildren(...[el('h1', { className: 'usage-title' }, 'Usage'),
      segmented('Usage page', [{ value: 'analytics', label: 'Analytics' }, { value: 'limits', label: 'Limits' }], state.page, value => {
        state.page = value
        remember('page', value)
        if (value === 'analytics') refresh()
        else render()
      }),
      el('span', { className: 'spacer' }),
      state.page === 'analytics' && state.data && state.data.samples.length > 0
        && el('span', { className: 'usage-updated' }, 'Updated ' + relative(state.data.generatedAt)),
      refreshButton].filter(Boolean))
  }

  // MARK: Analytics

  function filtered({ machines = true, providers = true } = {}) {
    const { search: text, machines: hiddenMachines, providers: hiddenProviders, model, harness } = state.filters
    const query = text.trim().toLowerCase()
    return (state.data?.samples ?? []).filter(item =>
      (!machines || !hiddenMachines.has(item.machineID)) && (!providers || !hiddenProviders.has(item.provider))
      && (!model || item.family === model) && (!harness || item.harness === harness)
      && (!query || [item.model, item.family, item.harness, item.application].some(value => value.toLowerCase().includes(query))))
  }
  const table = () => state.metric === 'apiEstimate' ? state.prices.table : null
  const value = (samples, priced = table()) => priced ? estimate(samples, priced).total : summarize(samples).tokens
  function display(samples, priced = table()) {
    if (!priced) return tokens(summarize(samples).tokens)
    const cost = estimate(samples, priced)
    return cost.hasPrice ? shortUSD(cost.total) : ''
  }

  function renderAnalytics() {
    const asideTop = aside.scrollTop
    asideBody.replaceChildren(el('div', { className: 'usage-aside-groups' }, filterColumn()))
    aside.scrollTop = asideTop
    renderMain()
  }

  function filterRow(title, swatch, amount, on, onclick, detail, help) {
    return el('button', { type: 'button', className: 'usage-filter' + (on ? '' : ' off'), title: help ?? title,
      'aria-pressed': String(on), onclick },
    el('i', { className: 'usage-swatch', style: on ? { background: swatch } : { borderColor: 'var(--muted)' } }),
    el('span', { className: 'usage-filter-text' }, el('span', {}, title), detail && el('small', {}, detail)),
    amount && el('span', { className: 'usage-filter-value' }, amount))
  }

  function machineSummaries() {
    const newest = state.data?.report.newestByMachine ?? {}
    const rows = ctx.machines.map(status => {
      const id = status.machine.id
      const kind = status.isThisMachine ? 'this' : status.online && !status.syncs ? 'cannotSync'
        : status.online ? 'synced' : newest[id] == null ? 'waiting' : 'unavailable'
      return { id, name: status.machine.name, kind, syncedAt: newest[id] }
    }).sort((a, b) => (b.kind === 'this') - (a.kind === 'this'))
    return [...rows, ...state.phones.map(status => ({ id: status.device.id, name: status.device.name,
      kind: status.lastSyncedAt == null && newest[status.device.id] == null ? 'waiting' : 'synced',
      syncedAt: newest[status.device.id] }))]
  }

  function filterColumn() {
    const filters = state.filters
    const all = state.data?.samples ?? []
    const unhidden = filtered({ providers: false })
    const withoutMachines = filtered({ machines: false })
    const details = { waiting: 'Waiting to connect', cannotSync: 'Can’t sync right now', unavailable: 'Not reachable' }
    const helps = { this: 'Usage from this machine.', waiting: 'Usage from this machine hasn’t arrived yet.',
      cannotSync: 'It runs another release, with a different library. Update the machine that’s behind to include its usage.',
      unavailable: 'This machine couldn’t be reached.' }
    const present = new Set([...all.map(item => item.provider), ...filters.providers])
    const flip = (set, key) => () => { if (!set.delete(key)) set.add(key); renderAnalytics() }
    const choose = (label, allLabel, key, values) => {
      const options = [...new Set([...values, ...(filters[key] ? [filters[key]] : [])])]
        .sort((a, b) => a.localeCompare(b, undefined, { sensitivity: 'base' }))
      return el('label', { className: 'usage-choose' }, el('span', {}, label),
        select(label, [{ value: '', label: allLabel }, ...options.map(option => ({ value: option, label: option }))],
          filters[key], next => { filters[key] = next; renderAnalytics() }))
    }
    const group = (title, ...children) => el('div', { className: 'usage-group' }, el('h3', {}, title), children)
    const active = filters.search || filters.machines.size || filters.providers.size || filters.model || filters.harness
    return [
      group('Range',
        segmented('Range', ['last7Days', 'last30Days', 'last90Days', 'allTime'].map(key =>
          ({ value: key, label: RANGES[key][0], title: RANGES[key][1] })), state.range, setRange),
        segmented('Range', ['last24Hours', 'today', 'yesterday'].map(key =>
          ({ value: key, label: RANGES[key][0], title: RANGES[key][1] })), state.range, setRange)),
      group('Machines', machineSummaries().map(summary => {
        const amount = display(withoutMachines.filter(item => item.machineID === summary.id))
        const help = [summary.name + '.', helps[summary.kind], summary.syncedAt ? 'Last updated ' + relative(summary.syncedAt) + '.'
          : summary.kind !== 'this' ? 'No usage has arrived yet, which doesn’t mean there isn’t any.' : null].filter(Boolean).join(' ')
        return filterRow(summary.name, 'var(--ink)', withoutMachines.some(item => item.machineID === summary.id) ? amount : null,
          !filters.machines.has(summary.id), flip(filters.machines, summary.id), details[summary.kind], help)
      })),
      present.size > 0 && group('Providers', PROVIDERS.filter(item => present.has(item.id)).map(item => {
        const on = !filters.providers.has(item.id)
        const mine = unhidden.filter(entry => entry.provider === item.id)
        return filterRow(item.name, color(item.id), mine.length ? display(mine) : null, on, flip(filters.providers, item.id),
          null, (on ? 'Hide ' : 'Show ') + item.name)
      })),
      group('Filter', choose('Model', 'All models', 'model', all.map(item => item.family)),
        choose('Harness', 'All harnesses', 'harness', all.map(item => item.harness))),
      active && el('button', { type: 'button', className: 'usage-link', onclick: () => {
        Object.assign(filters, { search: '', model: '', harness: '' })
        filters.machines.clear()
        filters.providers.clear()
        search.value = ''
        renderAnalytics()
      } }, 'Clear filters'),
    ]
  }

  function setRange(range) {
    if (range === state.range) return
    state.range = range
    remember('range', range)
    refresh()
  }

  function renderMain() {
    const top = main.scrollTop
    main.replaceChildren(el('div', { className: 'usage-report' }, report()))
    main.scrollTop = top
  }

  function controls() {
    return el('div', { className: 'row usage-controls' },
      segmented('Chart metric', [{ value: 'tokens', label: 'Tokens' }, { value: 'apiEstimate', label: 'API estimate' }], state.metric, metric => {
        state.metric = metric
        remember('chart-metric', metric)
        renderAnalytics()
      }),
      segmented('Chart style', [{ value: 'lines', label: 'Lines' }, { value: 'bars', label: 'Bars' }], state.style, style => {
        state.style = style
        remember('chart-style', style)
        renderMain()
      }))
  }

  function report() {
    const data = state.data
    if (!data) return el('div', { className: 'usage-top' }, el('div', { className: 'usage-hero row' },
      el('span', { className: 'usage-figure muted' }, '–'), el('span', { className: 'spacer' }), controls()),
    el('div', { className: 'usage-chart-empty' }, state.refreshing ? 'Reading usage…' : 'Usage hasn’t been read yet.'))
    const samples = filtered()
    const summary = summarize(samples)
    const priced = table()
    const cost = priced && estimate(samples, priced)
    const apiMode = state.metric === 'apiEstimate'
    const detail = [apiMode && 'At API list prices, not your bill', count(summary.sessions, 'session'),
      count(summary.requests, 'model call'), summary.cost != null && (summary.cost < 1 ? usdFine : usdFormat).format(summary.cost) + ' direct spend',
      cost && cost.unpriced > 0 && percent(cost.unpricedShare) + ' of tokens unpriced'].filter(Boolean).join(' · ')
    const figure = apiMode ? cost ? cost.hasPrice ? usd(cost.total) : 'Unpriced' : '–' : tokens(summary.tokens)
    return [
      el('div', { className: 'usage-top' }, el('div', { className: 'usage-hero row' },
        el('span', { className: 'usage-figure' }, figure,
          (!apiMode || cost?.hasPrice) && el('small', {}, apiMode ? 'est.' : 'tokens')),
        el('span', { className: 'spacer' }), controls()),
      el('p', { className: 'usage-hero-detail' }, detail),
      apiMode && !priced ? pricesUnavailable()
        : samples.length === 0 ? el('div', { className: 'usage-chart-empty' },
          el('strong', {}, data.samples.length ? 'No usage matches these filters' : 'No attributable usage in this range'),
          el('span', {}, data.samples.length ? 'Clear filters or broaden the time range.' : 'Source coverage below shows what Woven Matter found.'))
          : chart(samples, data)),
      samples.length > 0 && [breakdown(summary, cost, samples), providerList(samples), modelList(samples), sessionList(samples)],
      coverage(data),
      el('footer', { className: 'usage-footer' },
        apiMode && state.prices.fetchedAt && el('p', {}, 'API estimates use public list prices from LiteLLM, updated '
          + relative(state.prices.fetchedAt) + '. They are not your bill.'),
        el('p', {}, 'Usage tracking saves totals and metadata, not prompts or chat contents.')),
    ]
  }

  function pricesUnavailable() {
    const prices = state.prices
    return el('div', { className: 'usage-chart-empty' }, prices.error
      ? [el('strong', {}, 'Model prices couldn’t be downloaded'),
        el('span', {}, 'API estimates need LiteLLM’s public price list. Your usage isn’t sent anywhere.'),
        button('Try again', () => loadPrices(true))]
      : prices.loading ? el('span', {}, 'Loading model prices…')
        : [el('strong', {}, 'Model prices aren’t loaded'),
          el('span', {}, 'API estimates need LiteLLM’s public price list. Your usage isn’t sent anywhere.'),
          button('Load prices', () => loadPrices())])
  }

  function chart(samples, data) {
    const hours = hourly(data.range)
    const bucket = time => {
      const date = new Date(time)
      if (hours) date.setMinutes(0, 0, 0)
      else date.setHours(0, 0, 0, 0)
      return date.getTime()
    }
    const step = date => {
      const next = new Date(date)
      if (hours) next.setHours(next.getHours() + 1)
      else next.setDate(next.getDate() + 1)
      return next.getTime()
    }
    const [start, end] = interval(data.range, data.generatedAt)
    const earliest = data.range === 'allTime'
      ? Math.max(Math.min(...samples.map(item => item.timestamp), data.generatedAt), Math.min(EARLIEST_USAGE, data.generatedAt)) : start
    const first = bucket(earliest)
    const last = Math.max(first, bucket(end - 1))
    const columns = []
    for (let cursor = first; cursor <= last && columns.length < 5000; cursor = step(cursor)) columns.push({ start: cursor, groups: new Map() })
    const index = new Map(columns.map((column, position) => [column.start, position]))
    for (const item of samples) {
      const key = Math.min(Math.max(bucket(item.timestamp), first), last)
      const column = columns[index.get(key) ?? (key <= first ? 0 : columns.length - 1)]
      if (!column.groups.has(item.provider)) column.groups.set(item.provider, [])
      column.groups.get(item.provider).push(item)
    }
    const priced = table()
    for (const column of columns) {
      column.values = new Map([...column.groups].map(([id, items]) => [id, value(items, priced)]))
      column.total = [...column.values.values()].reduce((sum, amount) => sum + amount, 0)
    }
    const totals = id => columns.reduce((sum, column) => sum + (column.values.get(id) ?? 0), 0)
    const ids = PROVIDERS.map(item => item.id).filter(id => totals(id) > 0).sort((a, b) => totals(b) - totals(a))
    const bars = state.style === 'bars'
    const peak = niceMax(Math.max(0, ...columns.map(column => bars ? column.total : Math.max(0, ...column.values.values()))))
    const width = Math.max(320, Math.min(1000, (main.clientWidth || 760) - 40)), height = 220
    const left = 52, right = 8, top = 10, bottom = 24
    const plotWidth = width - left - right, plotHeight = height - top - bottom
    const slot = plotWidth / columns.length
    const x = position => left + slot * (position + 0.5)
    const y = amount => top + plotHeight * (1 - amount / peak)
    const axis = amount => priced ? amount >= 1000 ? '$' + tokens(amount).replace('.0', '') : '$' + (Number.isInteger(amount) ? amount : amount.toFixed(2))
      : amount === 0 ? '0' : tokens(amount).replace('.0', '')
    const label = time => hours ? new Date(time).toLocaleTimeString([], { hour: 'numeric' })
      : new Date(time).toLocaleDateString([], { month: 'short', day: 'numeric' })
    const ticks = [0, 0.25, 0.5, 0.75, 1].map(fraction => peak * fraction)
    const every = Math.max(1, Math.ceil(columns.length / Math.max(2, Math.floor(plotWidth / 80))))
    const series = ids.map(id => {
      if (bars) return null
      const points = columns.map((column, position) => `${x(position).toFixed(1)},${y(column.values.get(id) ?? 0).toFixed(1)}`)
      return svg('polyline', { points: points.join(' '), fill: 'none', stroke: color(id), 'stroke-width': 2,
        'stroke-linejoin': 'round', 'stroke-linecap': 'round' })
    })
    const stacks = bars ? columns.map((column, position) => {
      let base = 0
      const barWidth = Math.max(1, Math.min(28, slot * 0.7))
      return [...ids].reverse().map(id => {
        const amount = column.values.get(id) ?? 0
        if (amount <= 0) return null
        const rect = svg('rect', { x: (x(position) - barWidth / 2).toFixed(1), y: y(base + amount).toFixed(1), width: barWidth.toFixed(1),
          height: Math.max(0.5, y(base) - y(base + amount)).toFixed(1), fill: color(id), rx: 1.5 })
        base += amount
        return rect
      })
    }) : []
    const format = amount => priced ? usd(amount) : tokens(amount)
    const hover = columns.map((column, position) => svg('rect', { x: (left + slot * position).toFixed(1), y: top, width: slot.toFixed(1),
      height: plotHeight, class: 'usage-hover' }, svg('title', {}, [label(column.start),
      ...ids.filter(id => column.values.get(id)).map(id => provider(id).name + ': ' + format(column.values.get(id))),
      ids.length > 1 && column.total ? 'Total: ' + format(column.total) : null].filter(Boolean).join('\n'))))
    return el('div', { className: 'usage-chart' }, svg('svg', { width, height, viewBox: `0 0 ${width} ${height}`, role: 'img',
      'aria-label': (priced ? 'API estimate' : 'Tokens') + ' over time by provider' },
    ticks.map(amount => [svg('line', { x1: left, x2: width - right, y1: y(amount), y2: y(amount), class: 'usage-grid' }),
      svg('text', { x: left - 8, y: y(amount) + 3.5, 'text-anchor': 'end', class: 'usage-axis' }, axis(amount))]),
    columns.map((column, position) => position % every === 0 && svg('text', { x: x(position), y: height - 6,
      'text-anchor': 'middle', class: 'usage-axis' }, label(column.start))),
    stacks, series, hover))
  }

  function breakdown(summary, cost, samples) {
    const entries = cost ? [
      ['Cached input', usd(cost.cacheRead), null, cost.cacheRead, 0.28], ['Uncached input', usd(cost.input), null, cost.input, 0.6],
      ['Cache writes', usd(cost.cacheWrite), null, cost.cacheWrite, 0.42], ['Output', usd(cost.output), null, cost.output, 1],
      cost.reported > 0 && ['Reported', usd(cost.reported), 'Not split by type', cost.reported, 0.76],
      ['Cache savings', usd(cost.cacheSavings), 'vs. uncached'],
    ] : [
      ['Cached input', tokens(summary.cacheRead), summary.input + summary.cacheRead + summary.cacheWrite > 0
        ? percent(summary.cacheRead / (summary.input + summary.cacheRead + summary.cacheWrite)) + ' of input' : null, summary.cacheRead, 0.28],
      ['Uncached input', tokens(summary.input), null, summary.input, 0.6],
      ['Cache writes', tokens(summary.cacheWrite), null, summary.cacheWrite, 0.42],
      ['Output', tokens(summary.output), null, summary.output, 1],
      ['Model calls', summary.requests.toLocaleString(), 'Across ' + count(new Set(samples.map(item => item.family)).size, 'model')],
    ]
    const shown = entries.filter(Boolean)
    const total = shown.reduce((sum, entry) => sum + (entry[3] ?? 0), 0)
    return el('section', { className: 'usage-section' },
      total > 0 && el('div', { className: 'usage-composition' }, shown.filter(entry => entry[3] > 0).map(entry =>
        el('i', { title: entry[0], style: { flexGrow: String(entry[3] / total), opacity: String(entry[4]) } }))),
      el('div', { className: 'usage-numbers' }, shown.map(([title, amount, detail, share, ink]) => el('div', { className: 'usage-number' },
        el('span', { className: 'usage-number-title' }, share != null && el('i', { style: { opacity: String(ink) } }), title),
        el('strong', {}, amount), detail && el('small', {}, detail)))))
  }

  function amountCell(samples) {
    const priced = table()
    if (!priced) return el('span', { className: 'usage-amount' }, tokens(summarize(samples).tokens))
    const cost = estimate(samples, priced)
    return el('span', { className: 'usage-amount' }, cost.hasPrice ? usd(cost.total) : el('span', { className: 'muted' }, 'Unpriced'),
      el('small', {}, tokens(summarize(samples).tokens)))
  }

  function providerList(samples) {
    const total = value(samples) || 1
    const groups = PROVIDERS.map(item => [item, samples.filter(entry => entry.provider === item.id)]).filter(([, items]) => items.length)
      .sort((a, b) => value(b[1]) - value(a[1]))
    return el('section', { className: 'usage-section' }, el('h3', {}, 'By provider'),
      groups.map(([item, items]) => {
        const summary = summarize(items)
        return el('div', { className: 'usage-line' },
          el('i', { className: 'usage-swatch', style: { background: color(item.id) } }),
          el('span', { className: 'usage-line-text' }, el('span', {}, item.name),
            el('small', {}, count(summary.sessions, 'session') + ' · ' + count(summary.requests, 'call'))),
          el('span', { className: 'usage-share' }, el('i', { style: { width: Math.max(2, value(items) / total * 100) + '%', background: color(item.id) } })),
          amountCell(items))
      }))
  }

  function modelList(samples) {
    const families = new Map()
    for (const item of samples) {
      if (!families.has(item.family)) families.set(item.family, [])
      families.get(item.family).push(item)
    }
    const rows = [...families].sort((a, b) => value(b[1]) - value(a[1]))
    return el('section', { className: 'usage-section' }, el('h3', {}, 'By model'),
      rows.map(([family, items]) => {
        const summary = summarize(items)
        const variants = [...new Set(items.map(item => item.model))]
        const ids = [...new Set(items.map(item => item.provider))]
        return el('div', { className: 'usage-line', title: 'Variants: ' + variants.join(', ') },
          el('span', { className: 'usage-dots' }, ids.map(id => el('i', { className: 'usage-swatch', style: { background: color(id) } }))),
          el('span', { className: 'usage-line-text' }, el('span', {}, family),
            el('small', {}, count(summary.sessions, 'session') + ' · ' + count(summary.requests, 'call')
              + ' · ' + [...new Set(items.map(item => item.harness))].join(', '))),
          amountCell(items))
      }))
  }

  function sessionList(samples) {
    const groups = new Map()
    for (const item of samples) {
      const key = `${item.machineID}:${item.sessionID}:${item.family}:${provider(item.provider).billing}`
      if (!groups.has(key)) groups.set(key, [])
      groups.get(key).push(item)
    }
    const thisID = ctx.machines.find(status => status.isThisMachine)?.machine.id
    const rows = [...groups.values()].map(items => {
      const latest = items.reduce((a, b) => b.timestamp > a.timestamp ? b : a)
      return { items, latest }
    }).sort((a, b) => b.latest.timestamp - a.latest.timestamp)
    const visible = rows.slice(0, state.sessionsShown)
    return el('section', { className: 'usage-section' },
      el('div', { className: 'row' }, el('h3', {}, 'Sessions and attribution'), el('span', { className: 'spacer' }),
        el('small', { className: 'muted' }, `Showing ${visible.length} of ${rows.length}`)),
      visible.map(({ items, latest }) => {
        const session = latest.wovenSessionID && ctx.sessions.find(entry => entry.id === latest.wovenSessionID)
        const attribution = []
        for (const part of [latest.machineID !== thisID ? machineName(latest.machineID) : null, latest.harness,
          latest.application, provider(latest.provider).billing]) {
          if (part && part !== 'Unknown' && !attribution.includes(part)) attribution.push(part)
        }
        const title = session?.title || latest.family
        const content = [el('span', { className: 'usage-line-text' }, el('span', {}, title),
          el('small', {}, [session ? latest.family : null, ...attribution].filter(Boolean).join(' · '))),
        el('small', { className: 'usage-when' }, shortDate(latest.timestamp)), amountCell(items)]
        return session
          ? el('button', { type: 'button', className: 'usage-line usage-session', title: 'Open chat', onclick: () => ctx.openChat(session) }, content)
          : el('div', { className: 'usage-line' }, content)
      }),
      rows.length > visible.length && el('button', { type: 'button', className: 'usage-link', onclick: () => {
        state.sessionsShown += 25
        renderMain()
      } }, 'Show more'))
  }

  function coverage(data) {
    const byMachine = new Map()
    for (const item of data.samples) {
      if (!byMachine.has(item.machineID)) byMachine.set(item.machineID, [])
      byMachine.get(item.machineID).push(item)
    }
    const rows = [...byMachine].map(([id, items]) => ({ name: machineName(id), sessions: new Set(items.map(item => item.sessionID)).size,
      records: items.length })).sort((a, b) => a.name.localeCompare(b.name))
    return el('details', { className: 'usage-section usage-coverage', open: data.samples.length === 0 },
      el('summary', {}, icon('chevron-down', 12), el('h3', {}, 'Source coverage')),
      rows.length ? rows.map(source => el('div', { className: 'usage-line' },
        el('span', { className: 'usage-line-text' }, el('span', {}, source.name),
          el('small', {}, 'Woven library · ' + count(source.sessions, 'session') + ' · ' + count(source.records, 'record'))),
        el('span', { className: 'set-status set-tone-good' }, el('i'), 'Available')))
        : el('p', { className: 'muted' }, 'No machine has recorded usage in this range.'))
  }

  // MARK: Limits

  function renderLimits() {
    const top = limitsView.scrollTop
    const limits = state.limits
    const content = []
    if (!limits) {
      content.push(el('div', { className: 'usage-account' }, el('div', { className: 'usage-account-head row' },
        el('strong', {}, 'Your machines'), el('span', { className: 'muted' }, state.limitsLoading
          ? 'Checking your machines’ accounts…' : state.error ? 'Accounts could not be checked. Review the error above.'
            : 'Asks each machine for the limits of the accounts signed in there.'),
        el('span', { className: 'spacer' }),
        !state.limitsLoading && button('Check accounts', () => readLimits()))))
    } else {
      if (limits.accounts.length === 0) content.push(el('p', { className: 'muted' }, 'No accounts are signed in on the machines reached.'))
      content.push(limits.accounts.map(account))
      if (limits.unreached.length) content.push(el('p', { className: 'usage-unreached',
        title: 'Accounts signed in only on these machines are not shown until they are online.' }, 'Couldn’t reach: ' + limits.unreached.join(', ')))
    }
    limitsView.replaceChildren(el('div', { className: 'usage-limits-page' }, content))
    limitsView.scrollTop = top
  }

  function account(merged) {
    const limit = merged.limit
    const item = provider(limit.provider)
    const machines = merged.machineIDs.map(machineName)
    const parts = []
    if (limit.accountLabel && limit.accountLabel !== item.name && limit.accountLabel !== item.billing) parts.push(limit.accountLabel)
    if (limit.plan) parts.push(limit.plan)
    if (machines.length) parts.push(machines.join(', '))
    if (!parts.length) parts.push(limit.error ? 'Needs attention' : 'Signed in')
    const windows = limit.windows ?? []
    const spending = limit.spending ?? []
    const hasLimits = windows.length || limit.cap || spending.length
    const bar = (remaining, pace) => el('span', { className: 'usage-bar' },
      remaining > 0 && el('i', { style: { width: `max(6px, ${remaining * 100}%)`, background: color(item.id) } }),
      pace != null && el('b', { style: { left: `calc(${pace * 100}% - 2.5px)` } }))
    const now = Date.now()
    return el('div', { className: 'usage-account' },
      el('div', { className: 'usage-account-head row', title: machines.join(', ') },
        el('i', { className: 'usage-swatch', style: { background: color(item.id) } }),
        el('strong', {}, item.name),
        el('span', { className: 'usage-account-parts' }, parts.join(' · '),
          limit.error && parts[0] !== 'Needs attention' && el('span', { className: 'usage-warning' }, ' · Needs attention')),
        el('span', { className: 'spacer' }),
        item.dashboard && el('a', { href: item.dashboard, target: '_blank', rel: 'noopener noreferrer', className: 'usage-link' }, 'Open dashboard')),
      hasLimits ? el('div', { className: 'usage-windows' },
        windows.map(window => {
          const remaining = Math.max(0, 100 - window.usedPercent) / 100
          const length = (window.windowMinutes ?? 0) * 60000
          const left = window.resetsAt != null ? window.resetsAt - now : null
          const pace = length > 0 && left != null && left >= 0 && left <= length ? left / length : null
          return el('div', { className: 'usage-window', title: `${Math.round(remaining * 100)}% left`
            + (pace != null ? `, ${Math.round(pace * 100)}% of the window left. The line marks even spending.` : '') },
          el('span', { className: 'usage-window-label' }, window.label), bar(remaining, pace),
          el('strong', {}, Math.round(remaining * 100) + '% left'),
          el('small', {}, window.resetsAt != null ? resetText(window.resetsAt, now) : ''))
        }),
        limit.cap && (() => {
          const cap = limit.cap
          const used = cap.limit - cap.remaining
          const period = (cap.period ? cap.period + ' ' : '') + 'key limit'
          return el('div', { className: 'usage-window' }, el('span', { className: 'usage-window-label' }, period[0].toUpperCase() + period.slice(1)),
            bar(cap.limit > 0 ? Math.max(0, cap.remaining / cap.limit) : 0, null),
            el('strong', {}, cap.remaining <= 0 ? '0 left' : usdFormat.format(cap.remaining) + ' left'),
            el('small', {}, usdFormat.format(used) + ' of ' + usdFormat.format(cap.limit)))
        })(),
        spending.map(spend => el('div', { className: 'usage-window' }, el('span', { className: 'usage-window-label' }, spend.label),
          el('strong', { className: 'usage-spend' }, spend.dollars > 0 && spend.dollars < 0.01 ? 'Under $0.01' : usdFormat.format(spend.dollars)))),
        limit.error && el('p', { className: 'usage-warning row' }, icon('triangle-alert', 12), limit.error))
        : el('p', { className: 'usage-account-detail muted' }, limit.error ?? ''))
  }

  // MARK: Lifecycle

  call('devices.list').then(list => { state.phones = list ?? []; render() }, () => {})
  render()
  refresh()

  return {
    update() {
      const reconnected = ctx.connected && !wasConnected
      wasConnected = ctx.connected
      if (reconnected) refresh()
      else if (ctx.connected && state.page === 'analytics' && !state.refreshing && Date.now() - state.lastRead > 15000) refresh({ silent: true })
      else render()
    },
    destroy() {
      destroyed = true
      resize.disconnect()
      cancelAnimationFrame(frame)
    },
  }
}
