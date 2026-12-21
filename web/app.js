import { call, connect, start, subscribe } from './client.js'
import { el, toast } from './ui.js'
import { sidebar } from './sidebar.js'
import { mountChat } from './chat.js'
import { mountArtifact, mountLibrary } from './library.js'
import { mountSettings, mountUsage } from './settings.js'
import { mountSchedules } from './schedules.js'
import { mountDatabases } from './databases.js'
import { mountChannel } from './channels.js'

const views = {
  chat: mountChat, artifact: mountArtifact, library: mountLibrary, settings: mountSettings,
  usage: mountUsage, schedules: mountSchedules, databases: mountDatabases, channel: mountChannel
}
const status = document.querySelector('#status')
const main = document.querySelector('main')
const ctx = {
  connected: false, projectID: null, sessions: [], projects: [], artifacts: [], machines: [],
  saved: { channels: [], chats: [] }, settings: [], running: new Map(),
  setTheme(theme) {
    ctx.theme = document.documentElement.dataset.theme = theme
    localStorage.setItem('wovenmatter.theme', theme)
  },
  setLayout(layout) {
    ctx.layout = layout
    localStorage.setItem('wovenmatter.layout.sidebar-style', layout)
    rails.draw()
  },
  setRunning(id, running) {
    if (running === ctx.running.has(id)) return
    if (running) ctx.running.set(id, { run: 'running' })
    else ctx.running.delete(id)
    rails.draw()
  },
  refresh, navigate,
  async create(kind, projectID = ctx.projectID) {
    const { artifact } = await call('artifacts.create', { title: '', kind, projectID })
    await ctx.openArtifact(artifact)
    await refresh()
  },
  openArtifact: artifact => navigate('artifact', artifact),
  openChannel: target => target ? navigate('channel', target) : ctx.openChat(null),
  openChat(session, projectID = ctx.projectID) {
    if (session?.runtime === 'channels') {
      const target = ctx.saved.chats.find(c => c.session.id === session.id)
      if (target) return ctx.openChannel({ ...target, machineID: session.machineID,
        conversationID: target.kind === 'main' ? null : target.conversationID })
    }
    if (session && !ctx.sessions.some(s => s.id === session.id)) ctx.sessions.unshift(session)
    return navigate('chat', session, projectID)
  }
}
const rails = sidebar(ctx)
ctx.setTheme(localStorage.getItem('wovenmatter.theme') ?? 'green')
ctx.setLayout(localStorage.getItem('wovenmatter.layout.sidebar-style') ?? 'single')

let view, switching = false, lastRead
// Read once per activity timestamp. A manual Mark as unread on this same
// turn should persist until the conversation is opened again.
function markVisibleRead() {
  if (!ctx.connected || !ctx.sessionID || document.hidden || !document.hasFocus() || !main.clientWidth) return
  const item = ctx.sessions.find(s => s.id === ctx.sessionID)
  if (!item || item.archived || item.lastActivityAt === lastRead) return
  lastRead = item.lastActivityAt
  if (item.unread) call('sessions.update', { sessionID: item.id, read: true }).catch(toast)
}
window.addEventListener('focus', markVisibleRead)
document.addEventListener('visibilitychange', markVisibleRead)


async function navigate(page, item, projectID) {
  if (switching) return
  switching = true
  try {
    // A note can still be saving. If the save fails, keep the editor and draft.
    await view?.destroy?.()
    const pane = el('div', { className: 'pane' })
    main.querySelector('.pane')?.remove()
    main.append(pane)
    ctx.selected = item?.id ?? item?.session?.id
    ctx.sessionID = page === 'chat' ? item?.id : null
    ctx.page = page
    document.title = item?.title ? item.title + ' – Woven Matter' : 'Woven Matter'
    view = views[page](pane, ctx, item, projectID) ?? {}
    rails.opened()
    lastRead = undefined
    markVisibleRead()
  } catch (error) { toast(error) }
  finally { switching = false }
}

// Combine bursts of library events and read only the rows that may have changed.
// One refresh at a time keeps an older reply from overwriting newer state.
let loading, timer
const tables = new Set(), ids = new Set()
function changed(event) {
  for (const table of event.tables) tables.add(table)
  for (const id of event.sessions ?? [null]) ids.add(id)
  timer ??= setTimeout(() => {
    timer = null
    refresh(false).catch(toast)
  }, 100)
}

function refresh(full = true) {
  if (full) tables.add('*')
  if (!loading) loading = reload().finally(() => { loading = null })
  return loading
}

async function reload() {
  while (tables.size) {
    const read = new Set(tables), sessions = new Set(ids)
    tables.clear()
    ids.clear()
    const any = (...names) => read.has('*') || names.some(name => read.has(name))
    const changes = {}
    const subset = !read.has('*') && sessions.size && !sessions.has(null)
    const requests = []
    const get = (key, method, params) => requests.push(call(method, params).then(result => { changes[key] = result }))
    if (any('settings', 'sealed_secrets')) get('settings', 'settings.list')
    if (any('machines', 'projects', 'project_joins', 'folders', 'folder_references')) get('projects', 'projects.list')
    if (any('sessions', 'session_items', 'pull_requests')) get('sessions', 'sessions.list',
      { includeArchived: true, ids: subset ? [...sessions] : undefined })
    if (any('artifacts')) get('artifacts', 'artifacts.list', { includeTrashed: true })
    if (any('channels', 'channel_chats', 'sessions')) get('saved', 'channels.saved')
    await Promise.all(requests)
    if (changes.sessions && subset) {
      changes.sessions = changes.sessions.concat(ctx.sessions.filter(s => !sessions.has(s.id)))
        .sort((a, b) => b.lastActivityAt - a.lastActivityAt)
    }
    Object.assign(ctx, changes)
    rails.draw()
    view?.update?.(read)
    if (changes.sessions) markVisibleRead()
  }
}

const watchers = new Map()
function watchRuns(machines) {
  const online = new Set(machines.filter(m => m.online || m.isThisMachine).map(m => m.machine.id))
  for (const [id, stop] of watchers) {
    if (!online.has(id)) { stop(); watchers.delete(id) }
  }
  for (const id of online) {
    if (watchers.has(id)) continue
    let closed = false, subscription, retry
    const active = new Set()
    function apply(state) {
      if (state.run === 'running') {
        active.add(state.sessionID)
        ctx.running.set(state.sessionID, state)
      } else {
        active.delete(state.sessionID)
        ctx.running.delete(state.sessionID)
      }
    }
    function ended() {
      for (const key of active) ctx.running.delete(key)
      active.clear()
      if (!closed) {
        rails.draw()
        retry = setTimeout(watch, 4000)
      }
    }
    async function watch() {
      try {
        subscription = await subscribe('sessions.runStates', {}, state => { apply(state); rails.draw() }, id, ended)
        if (closed) return subscription.close()
        subscription.result.forEach(apply)
        rails.draw()
      } catch { ended() }
    }
    watchers.set(id, () => {
      closed = true
      clearTimeout(retry)
      subscription?.close()
      ended()
    })
    watch()
  }
}

let retry, delay = 500, generation = 0
function offline() {
  generation++
  ctx.connected = false
  watchRuns([])
  clearTimeout(timer)
  timer = null
  status.textContent = 'Reconnecting to Woven Matter…'
  status.hidden = false
  view?.update?.()
  clearTimeout(retry)
  retry = setTimeout(online, delay)
  delay = Math.min(delay * 2, 8000)
}

async function online() {
  const epoch = ++generation
  let connection
  try {
    connection = await connect()
    ctx.machineID = connection.hello.machine.id
    const restart = () => connection.close()
    const machines = await subscribe('machines.subscribe', {}, data => {
      ctx.machines = data
      watchRuns(data)
      changed({ tables: ['machines'] })
    }, undefined, restart)
    ctx.machines = machines.result
    await subscribe('library.subscribe', {}, changed, undefined, restart)
    await refresh()
    if (epoch !== generation) return
    delay = 500
    ctx.connected = true
    status.hidden = true
    watchRuns(ctx.machines)
    if (!view) await ctx.openChat(null)
    else { view.update?.(); markVisibleRead() }
  } catch (error) {
    if (error.code === 'refused' && !connection) {
      status.textContent = error.message
      status.hidden = false
      return
    }
    if (connection) connection.close()
    else if (epoch === generation) offline()
    if (!view) status.textContent = error.message + ' Check the server and open the current launch link.'
  }
}

document.addEventListener('keydown', event => {
  if (event.defaultPrevented || !(event.metaKey || event.ctrlKey) || document.querySelector('dialog[open]')) return
  if (event.key.toLowerCase() === 'b' && event.shiftKey) rails.toggle()
  else if (event.key.toLowerCase() === 'o' && event.shiftKey) ctx.openChat(null)
  else if (event.key === ',') navigate('settings')
  else return
  event.preventDefault()
})

try {
  start(offline)
  online()
} catch (error) {
  status.textContent = error.message
  status.hidden = false
}
