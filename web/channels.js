import { el, icon, button, iconButton, toast, menu, dialog, shortDate } from './ui.js'
import { call, subscribe } from './client.js'
import { messageRow } from './messages.js'
import { follow } from './chat-state.js'
import { upload } from './chat-files.js'

// The channels on every machine, as the Mac's ChannelsStore follows them: each
// machine's server runs its own channels, and a channel whose machine is away
// shows what the library holds (`channels.saved`, `sessions.items`).

const LAYOUT = 'channels.layout'
const EXPANDED = 'wovenmatter.web.expanded-channel-threads'
const COLLAPSED = 'wovenmatter.web.collapsed-channel-groups'
const IMAGE_TYPES = ['image/png', 'image/jpeg', 'image/gif', 'image/webp']
const MAX_IMAGE_BYTES = 3 << 20
const MAX_IMAGES = 8
const MAX_TEXT_FILE = 80000
const MAX_MESSAGE = 100000
const TEXT_FILE = /\.(txt|md|csv|json|log|xml|ya?ml|tsx?|jsx?|py|html|css|sh)$/i
const SAVED_PAGE = 200

// MARK: Store

const store = {
  ctx: null,
  users: 0,
  follows: new Map(),
  failed: new Set(),
  statuses: new Map(),
  live: new Map(),
  saved: { channels: [], chats: [] },
  savedLoaded: false,
  threads: new Map(),
  loadedThreads: new Set(),
  runs: new Map(),
  runPushes: new Map(),
  pendingLayout: null,
  current: null,
  reading: new Set(),
  marked: new Map(),
  listeners: new Set(),
  retry: null,
}
let emitQueued = false
let savedTimer = null

function emit() {
  if (emitQueued) return
  emitQueued = true
  queueMicrotask(() => {
    emitQueued = false
    for (const listener of store.listeners) listener()
  })
}

function listen(listener) {
  store.listeners.add(listener)
  return () => store.listeners.delete(listener)
}

function attach(ctx) {
  store.ctx = ctx
  if (store.users++ === 0) {
    syncFollows()
    loadSaved()
  }
  return () => {
    if (--store.users > 0) return
    clearTimeout(store.retry)
    for (const entry of store.follows.values()) entry.close()
    store.follows.clear()
    store.statuses.clear()
    store.live.clear()
    store.runs.clear()
  }
}

/** The ctx changed: machines came or went, the library moved on. */
function ctxChanged(ctx) {
  store.ctx = ctx
  syncFollows()
  loadSaved(250)
  emit()
}

const here = () => store.ctx?.machineID

function machineList() {
  return [...new Set([here(), ...(store.ctx?.machines ?? []).map(m => m.machine.id)].filter(Boolean))]
}

function machineOnline(id) {
  const ctx = store.ctx
  if (!ctx?.connected) return false
  return id === here() || Boolean(ctx.machines.find(m => m.machine.id === id)?.online)
}

function machineName(id) {
  return store.ctx?.machines.find(m => m.machine.id === id)?.machine.name ?? 'Channels'
}

function syncFollows() {
  if (!store.ctx || !store.users) return
  const wanted = new Set(machineList().filter(machineOnline))
  for (const [id, entry] of store.follows) {
    if (wanted.has(id)) continue
    entry.close()
    store.follows.delete(id)
    forget(id)
  }
  for (const id of wanted) if (!store.follows.has(id)) followMachine(id)
}

function followMachine(id) {
  const entry = {}
  store.follows.set(id, entry)
  entry.close = follow(subscribe, 'channels.subscribe', {}, id, reply => {
    store.failed.delete(id)
    applyStatus(reply.status, true)
  }, event => receive(id, event), () => {
    if (store.follows.get(id) !== entry) return
    store.follows.delete(id)
    store.failed.add(id)
    forget(id)
    clearTimeout(store.retry)
    store.retry = setTimeout(syncFollows, 5000)
  })
}

function forget(id) {
  store.statuses.delete(id)
  dropLive(id)
}

/** A runtime that is not live lists nothing and runs nothing that shows. */
function dropLive(id) {
  store.live.delete(id)
  for (const channelID of [...store.runs.keys()]) if (machineOf(channelID) === id) store.runs.delete(channelID)
  emit()
}

function applyStatus(status, reload = false) {
  if (!status?.machineID) return
  const machine = status.machineID
  const was = isReady(machine)
  store.statuses.set(machine, status)
  const now = isReady(machine)
  if (reload || was !== now) {
    if (now) loadLive(machine).catch(() => {})
    else dropLive(machine)
    loadSaved()
  }
  emit()
}

function receive(machine, event) {
  if (event?.type === 'status') return applyStatus(event.status)
  const message = event?.type === 'message' ? event.message : null
  switch (message?.type) {
    case 'channels.changed': loadChannels(machine); break
    case 'threads.changed': if (store.loadedThreads.has(message.channelId)) loadThreads(message.channelId); break
    case 'runs.changed': setRun(message); emit(); break
  }
}

function setRun({ channelId, main, threads }, pushed = true) {
  if (pushed) store.runPushes.set(channelId, (store.runPushes.get(channelId) ?? 0) + 1)
  if (main || threads.length) store.runs.set(channelId, { main, threads: new Set(threads) })
  else store.runs.delete(channelId)
}

function machineState(machine) {
  if (!machineOnline(machine) || (store.failed.has(machine) && !store.statuses.has(machine))) {
    return hostsChannels(machine) ? 'unreachable' : 'off'
  }
  const state = store.statuses.get(machine)?.state
  if (['ready', 'failed', 'unreachable', 'starting'].includes(state)) return state
  return hostsChannels(machine) ? 'starting' : 'off'
}

const isReady = machine => machineState(machine) === 'ready'

function hostsChannels(machine) {
  return store.saved.channels.some(c => c.hostMachineID === machine && !c.trashed) || store.live.get(machine)?.length > 0
}

/** The machines that run channels or have them saved: this one first. */
function channelMachines() {
  const ids = new Set([...store.statuses].filter(([, s]) => s.state !== 'off').map(([id]) => id))
  for (const c of store.saved.channels) if (!c.trashed) ids.add(c.hostMachineID)
  const order = machineList()
  const rank = id => (order.includes(id) ? order.indexOf(id) : order.length)
  return [...ids].sort((a, b) => rank(a) - rank(b) || a.localeCompare(b))
}

/** While a channel moves, both machines list it until the old one lets it go. */
function machineOf(channelID) {
  const live = [...store.live].filter(([, list]) => list.some(c => c.id === channelID)).map(([id]) => id).sort()
  const saved = store.saved.channels.find(c => c.id === channelID)?.hostMachineID
  if (live.length === 1) return live[0]
  if (saved && (!live.length || live.includes(saved))) return saved
  return live[0]
}

const isLive = channelID => {
  const machine = machineOf(channelID)
  return Boolean(machine) && isReady(machine)
}
const isReadingSaved = channelID => {
  const machine = machineOf(channelID)
  return Boolean(machine) && machineState(machine) === 'unreachable'
}
const movingOf = channelID => [...store.statuses.values()].map(s => s.moving).find(m => m?.channelID === channelID)

function settingsMachine() {
  if (isReady(here())) return here()
  return [...store.statuses.keys()].sort().find(isReady)
}

function hasLoadedChannels() {
  return store.savedLoaded && channelMachines().every(m => !isReady(m) || store.live.has(m))
}

// MARK: Requests

function callOn(machine, type, fields = {}) {
  return call('channels.call', { request: { ...fields, type } }, machine)
}

/** One naming a channel goes to its machine (any server passes it on); others to a ready runtime. */
function channelCall(type, fields = {}) {
  if (fields.channelId) {
    const machine = machineOf(fields.channelId)
    return callOn(machine && store.follows.has(machine) ? machine : undefined, type, fields)
  }
  const machine = settingsMachine()
  if (!machine) return Promise.reject(Error('Channels are not connected.'))
  return callOn(machine, type, fields)
}

async function loadLive(machine) {
  await loadChannels(machine)
  await loadRuns(machine)
  for (const channelID of store.loadedThreads) if (machineOf(channelID) === machine) loadThreads(channelID)
}

async function loadChannels(machine) {
  try {
    const { channels } = await callOn(machine, 'channels.list')
    if (!isReady(machine)) return
    store.live.set(machine, channels)
    store.loadError = null
  } catch (error) {
    store.loadError = error.message
  }
  emit()
}

/** A push that arrives while the list is read is newer than it, and stays. */
async function loadRuns(machine) {
  const seen = new Map(store.runPushes)
  try {
    const { runs } = await callOn(machine, 'runs.list')
    if (!isReady(machine)) return
    const fresh = id => store.runPushes.get(id) === seen.get(id)
    for (const id of [...store.runs.keys()]) if (machineOf(id) === machine && fresh(id)) store.runs.delete(id)
    for (const run of runs) if (fresh(run.channelId)) setRun(run, false)
    emit()
  } catch {}
}

async function loadThreads(channelID) {
  if (!isLive(channelID)) return
  store.loadedThreads.add(channelID)
  try {
    const { threads } = await channelCall('threads.list', { channelId: channelID })
    if (isLive(channelID)) {
      store.threads.set(channelID, threads)
      emit()
    }
  } catch (error) {
    store.loadError = error.message
    emit()
  }
}

function loadSaved(delay = 0) {
  clearTimeout(savedTimer)
  savedTimer = setTimeout(async () => {
    try {
      const saved = await call('channels.saved')
      const hosts = new Map(saved.channels.map(c => [c.id, c.hostMachineID]))
      store.saved = { channels: saved.channels, chats: saved.chats.filter(c => hosts.get(c.channelID) === c.session.machineID) }
      store.savedLoaded = true
      emit()
    } catch {}
  }, delay)
}

// MARK: Channels and layout

function summary(c, machineID) {
  return {
    id: c.id, name: c.name, machineID,
    createdAt: typeof c.createdAt === 'string' ? Date.parse(c.createdAt) : c.createdAt,
    profileId: c.profileId ?? null, profileName: c.profileName ?? null, defaultProfile: Boolean(c.defaultProfile),
    modelStatus: c.modelStatus ?? null, moving: Boolean(c.moving), groupId: null,
  }
}

function layoutSetting() {
  if (store.pendingLayout) return store.pendingLayout
  const value = store.ctx?.settings.find(s => s.key === LAYOUT)?.value
  const object = value && typeof value === 'object' && !Array.isArray(value) ? value : {}
  const list = (v, test) => (Array.isArray(v) ? v.filter(test) : [])
  return {
    groups: list(object.groups, g => g && typeof g.id === 'string' && typeof g.name === 'string').map(g => ({ id: g.id, name: g.name })),
    order: list(object.order, id => typeof id === 'string'),
    groupOf: object.groupOf && typeof object.groupOf === 'object' && !Array.isArray(object.groupOf)
      ? Object.fromEntries(Object.entries(object.groupOf).filter(([, g]) => typeof g === 'string')) : {},
  }
}

/** Every channel, in the sidebar's order, with its group. */
function channels() {
  let all = []
  for (const machine of channelMachines()) {
    const live = isReady(machine) && store.live.get(machine)
    if (live) all.push(...live.map(c => summary(c, machine)))
    else all.push(...store.saved.channels.filter(c => c.hostMachineID === machine && !c.trashed).map(c => summary(c, machine)))
  }
  all = all.filter(c => all.filter(o => o.id === c.id).length === 1 || c.machineID === machineOf(c.id))
  const layout = layoutSetting()
  const place = new Map()
  layout.order.forEach((id, index) => { if (!place.has(id)) place.set(id, index) })
  const groups = new Set(layout.groups.map(g => g.id))
  const at = c => place.get(c.id) ?? Infinity
  return all
    .sort((a, b) => at(a) - at(b) || a.createdAt - b.createdAt || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
    .map(c => ({ ...c, groupId: groups.has(layout.groupOf[c.id]) ? layout.groupOf[c.id] : null }))
}

function sidebarLayout(list = channels()) {
  const layout = layoutSetting()
  const groups = layout.groups.map(group => ({ group, rows: list.filter(c => c.groupId === group.id) }))
  return { groups, ungrouped: list.filter(c => !c.groupId) }
}

function idLists(layout) {
  return [layout.ungrouped, ...layout.groups.map(g => g.rows)].map(rows => rows.map(c => c.id))
}

function orderMoving(layout, channelID, offset) {
  const lists = idLists(layout)
  const l = lists.findIndex(ids => ids.includes(channelID))
  if (l < 0) return null
  const i = lists[l].indexOf(channelID)
  if (i + offset < 0 || i + offset >= lists[l].length) return null
  ;[lists[l][i], lists[l][i + offset]] = [lists[l][i + offset], lists[l][i]]
  return lists.flat()
}

/** Shows the change at once, then saves it; a failed save shows the stored one again. */
async function changeLayout(change) {
  const layout = structuredClone(layoutSetting())
  layout.order = channels().map(c => c.id)
  change(layout)
  store.pendingLayout = layout
  emit()
  try {
    await call('settings.set', { key: LAYOUT, value: layout })
    await store.ctx?.refresh()
  } catch (error) {
    toast(error)
  } finally {
    if (store.pendingLayout === layout) store.pendingLayout = null
    emit()
  }
}

function moveGroup(id, offset) {
  return changeLayout(layout => {
    const i = layout.groups.findIndex(g => g.id === id)
    const j = i + offset
    if (i < 0 || j < 0 || j >= layout.groups.length) return
    ;[layout.groups[i], layout.groups[j]] = [layout.groups[j], layout.groups[i]]
  })
}

function newGroup(name, channelID) {
  return changeLayout(layout => {
    const id = crypto.randomUUID().toLowerCase()
    layout.groups.push({ id, name })
    if (channelID) layout.groupOf[channelID] = id
  })
}

function setGroup(channelID, groupID) {
  return changeLayout(layout => {
    if (groupID) layout.groupOf[channelID] = groupID
    else delete layout.groupOf[channelID]
  })
}

// MARK: Threads, activity and reading

function threadLabel(thread) {
  return thread?.title?.trim() ? thread.title : 'Untitled thread'
}

function sessionOf(chat) {
  return store.ctx?.sessions.find(s => s.id === chat.session.id) ?? chat.session
}

/** Pins first, then newest created. Replies never reorder. */
function threads(channelID) {
  let list
  if (isLive(channelID)) list = store.threads.get(channelID) ?? []
  else {
    list = store.saved.chats.filter(c => c.kind === 'thread' && c.channelID === channelID).map(chat => {
      const session = sessionOf(chat)
      return {
        conversationId: chat.conversationID, parentConversationId: chat.parentConversationID ?? null,
        forkedAt: null, title: session.title, createdAt: session.createdAt, pinned: session.pinOrder > 0,
      }
    })
  }
  const time = t => (typeof t.createdAt === 'string' ? Date.parse(t.createdAt) : t.createdAt)
  return [...list].sort((a, b) => Number(Boolean(b.pinned)) - Number(Boolean(a.pinned)) || time(b) - time(a) || b.conversationId - a.conversationId)
}

function savedChat(channelID, conversationID) {
  return store.saved.chats.find(c => c.channelID === channelID && (conversationID == null ? c.kind === 'main' : c.conversationID === conversationID))
}

function chatIndex() {
  const index = { main: new Set(), threads: new Map(), last: new Map(), lastThread: new Map() }
  const sessions = new Map((store.ctx?.sessions ?? []).map(s => [s.id, s]))
  for (const chat of store.saved.chats) {
    const session = sessions.get(chat.session.id) ?? chat.session
    if (session.unread) {
      if (chat.kind === 'main') index.main.add(chat.channelID)
      else {
        if (!index.threads.has(chat.channelID)) index.threads.set(chat.channelID, new Set())
        index.threads.get(chat.channelID).add(chat.conversationID)
      }
    }
    const text = (session.preview ?? '').replace(/\s+/g, ' ').trim().slice(0, 160)
    if (!text) continue
    const message = { text, at: session.lastActivityAt }
    if (chat.kind === 'main') index.last.set(chat.channelID, message)
    else if (message.at >= (index.lastThread.get(chat.channelID)?.at ?? -Infinity)) index.lastThread.set(chat.channelID, message)
  }
  return index
}

function isRunning(channelID, conversationID) {
  const run = isLive(channelID) && store.runs.get(channelID)
  if (!run) return false
  return conversationID == null ? run.main : run.threads.has(conversationID)
}

/** Each reply is marked read once; one that stays unread is not asked again until a newer one comes. */
function markRead(channelID, conversationID) {
  const chat = savedChat(channelID, conversationID)
  const session = chat && sessionOf(chat)
  if (!session?.unread || store.reading.has(session.id) || store.marked.get(session.id) >= session.lastActivityAt) return
  const id = session.id
  store.reading.add(id)
  store.marked.set(id, session.lastActivityAt)
  call('sessions.update', { sessionID: id, read: true })
    .catch(() => {})
    .finally(() => {
      store.reading.delete(id)
      loadSaved()
    })
}

function statusLabel(channel) {
  const move = movingOf(channel.id)
  if (move) {
    return move.bytesTotal > 0 && move.bytesSent != null ? `Moving ${Math.floor((move.bytesSent / move.bytesTotal) * 100)}%` : 'Moving…'
  }
  if (channel.moving) return 'Moving…'
  if (channel.modelStatus?.kind === 'paused') return 'Out of usage'
  if (channel.modelStatus?.kind === 'fallback') return 'Fallback'
  return null
}

function stateTitle(machine) {
  switch (machineState(machine)) {
    case 'off': return 'Channels are off'
    case 'starting': return 'Starting channels…'
    case 'ready': return 'Connecting…'
    case 'unreachable': return `${machineName(machine)} is unavailable`
    case 'failed': return 'Channels could not start'
  }
}

function storedSet(key) {
  try {
    const value = JSON.parse(localStorage.getItem(key) ?? '[]')
    return new Set(Array.isArray(value) ? value.filter(v => typeof v === 'string') : [])
  } catch {
    return new Set()
  }
}

function toggleStored(key, value, on) {
  const set = storedSet(key)
  if (on ?? !set.has(value)) set.add(value)
  else set.delete(value)
  localStorage.setItem(key, JSON.stringify([...set].sort()))
  emit()
  return set.has(value)
}

// MARK: Commands

function promptName({ title, placeholder, action, value = '', max = 80, extra = null }) {
  return new Promise(resolve => {
    let result = null
    const input = el('input', { type: 'text', className: 'ch-field', placeholder, value, maxLength: max, 'aria-label': placeholder })
    const submit = el('button', { type: 'submit', className: 'primary', disabled: !value.trim() }, action)
    input.addEventListener('input', () => { submit.disabled = !input.value.trim() })
    const form = el('form', { className: 'ch-form', onsubmit: event => {
      event.preventDefault()
      if (!input.value.trim()) return
      result = { name: input.value.trim(), form }
      modal.close()
    } }, input, extra, el('div', { className: 'row ch-form-actions' }, el('span', { className: 'spacer' }),
      button('Cancel', () => modal.close()), submit))
    const modal = dialog(title, form)
    modal.addEventListener('close', () => resolve(result), { once: true })
    input.focus()
    input.select()
  })
}

function confirmAction(title, message, action) {
  return new Promise(resolve => {
    let confirmed = false
    const modal = dialog(title, el('div', { className: 'ch-form' }, el('p', { className: 'muted' }, message),
      el('div', { className: 'row ch-form-actions' }, el('span', { className: 'spacer' }),
        button('Cancel', () => modal.close()),
        button(action, () => { confirmed = true; modal.close() }, null, 'danger'))))
    modal.addEventListener('close', () => resolve(confirmed), { once: true })
  })
}

async function newChannel(ctx) {
  const machines = machineList().filter(machineOnline)
  if (!machines.length) throw Error('No machine is online to run a channel.')
  const picker = el('select', { className: 'ch-field', 'aria-label': 'Runs on' },
    machines.map(id => el('option', { value: id }, machineName(id))))
  const extra = machines.length > 1 ? el('label', { className: 'row ch-runs-on' }, 'Runs on', el('span', { className: 'spacer' }), picker) : null
  const first = store.savedLoaded && hasLoadedChannels() && !channels().length
  const answer = await promptName({ title: 'New channel', placeholder: 'Channel name', action: 'Create', extra })
  if (!answer) return
  const machine = picker.value || machines[0]
  const { channel } = await callOn(machine, 'channels.create', { name: answer.name, ...(first ? { first: true } : {}) })
  await loadChannels(machine)
  ctx.openChannel({ machineID: machine, channelID: channel.id })
}

async function renameChannel(channel) {
  const answer = await promptName({ title: 'Rename channel', placeholder: 'Channel name', action: 'Rename', value: channel.name })
  if (!answer || answer.name === channel.name) return
  await channelCall('channels.rename', { channelId: channel.id, name: answer.name })
  await loadChannels(channel.machineID)
}

async function deleteChannel(channel) {
  if (!await confirmAction(`Delete ${channel.name}?`, 'You can restore it from Settings → Channels.', 'Delete channel')) return
  await channelCall('channels.delete', { channelId: channel.id })
  await loadChannels(channel.machineID)
}

async function moveChannel(channel, machine) {
  toast(`Moving ${channel.name} to ${machineName(machine)}…`)
  try {
    await call('channels.move', { channelID: channel.id, targetMachineID: machine }, channel.machineID)
  } finally {
    loadSaved()
    for (const id of store.statuses.keys()) if (isReady(id)) loadChannels(id)
  }
}

async function renameThread(channelID, thread) {
  const answer = await promptName({ title: 'Rename thread', placeholder: 'Thread name', action: 'Rename', value: thread.title ?? '', max: 200 })
  if (!answer) return
  await channelCall('thread.setTitle', { channelId: channelID, conversationId: thread.conversationId, title: answer.name })
  await loadThreads(channelID)
}

async function deleteThread(ctx, channel, thread) {
  if (!await confirmAction(`Delete ${threadLabel(thread)}?`, 'The thread and its messages are deleted.', 'Delete thread')) return
  await channelCall('thread.delete', { channelId: channel.id, conversationId: thread.conversationId })
  await loadThreads(channel.id)
  if (store.current?.channelID === channel.id && store.current.conversationID === thread.conversationId) {
    ctx.openChannel({ machineID: channel.machineID, channelID: channel.id })
  }
}

async function setPinned(channelID, thread) {
  await channelCall('thread.setPinned', { channelId: channelID, conversationId: thread.conversationId, pinned: !thread.pinned })
  await loadThreads(channelID)
}

function channelMenu(ctx, channel, anchor) {
  const layout = sidebarLayout()
  const live = isLive(channel.id)
  const others = machineList().filter(id => id !== channel.machineID)
  menu(anchor, [
    { label: 'Rename…', icon: 'square-pen', disabled: !live, action: () => renameChannel(channel) },
    { label: 'Move up', disabled: !orderMoving(layout, channel.id, -1), action: () => changeLayout(l => { l.order = orderMoving(layout, channel.id, -1) }) },
    { label: 'Move down', disabled: !orderMoving(layout, channel.id, 1), action: () => changeLayout(l => { l.order = orderMoving(layout, channel.id, 1) }) },
    null,
    { label: 'Move to group…', action: () => groupMenu(channel, anchor) },
    ...(others.length ? [{
      label: 'Move to machine…', disabled: !live || channel.moving || Boolean(movingOf(channel.id)),
      action: () => menu(anchor, others.map(id => ({ label: machineName(id), disabled: !machineOnline(id), action: () => moveChannel(channel, id) }))),
    }] : []),
    null,
    { label: 'Delete…', icon: 'trash-2', danger: true, disabled: !live, action: () => deleteChannel(channel) },
  ])
}

function groupMenu(channel, anchor) {
  const groups = layoutSetting().groups
  menu(anchor, [
    ...groups.map(g => ({ label: g.name, checked: channel.groupId === g.id, disabled: channel.groupId === g.id, action: () => setGroup(channel.id, g.id) })),
    ...(groups.length ? [null] : []),
    { label: 'New group…', icon: 'plus', action: async () => {
      const answer = await promptName({ title: 'New group', placeholder: 'Group name', action: 'Create' })
      if (answer) await newGroup(answer.name, channel.id)
    } },
    ...(channel.groupId ? [null, { label: 'Remove from group', action: () => setGroup(channel.id, null) }] : []),
  ])
}

function threadMenu(ctx, channel, thread, anchor) {
  const live = isLive(channel.id)
  menu(anchor, [
    { label: thread.pinned ? 'Unpin thread' : 'Pin thread', icon: 'pin', disabled: !live, action: () => setPinned(channel.id, thread) },
    { label: 'Rename…', icon: 'square-pen', disabled: !live, action: () => renameThread(channel.id, thread) },
    null,
    { label: 'Delete…', icon: 'trash-2', danger: true, disabled: !live, action: () => deleteThread(ctx, channel, thread) },
  ])
}

function groupHeadingMenu(group, anchor) {
  const groups = layoutSetting().groups
  const index = groups.findIndex(g => g.id === group.id)
  menu(anchor, [
    { label: 'Rename group…', icon: 'square-pen', action: async () => {
      const answer = await promptName({ title: 'Rename group', placeholder: 'Group name', action: 'Rename', value: group.name })
      if (answer) await changeLayout(l => { const g = l.groups.find(g => g.id === group.id); if (g) g.name = answer.name })
    } },
    { label: 'Move up', disabled: index <= 0, action: () => moveGroup(group.id, -1) },
    { label: 'Move down', disabled: index >= groups.length - 1, action: () => moveGroup(group.id, 1) },
    null,
    { label: 'Remove group…', danger: true, action: async () => {
      if (!await confirmAction(`Remove the ${group.name} group?`, 'Its channels stay and move back to the main list.', 'Remove group')) return
      await changeLayout(l => {
        l.groups = l.groups.filter(g => g.id !== group.id)
        for (const [id, g] of Object.entries(l.groupOf)) if (g === group.id) delete l.groupOf[id]
      })
    } },
  ])
}

/** Items for the Channels header's menu. */
export function channelsMenuItems(ctx) {
  return [
    { label: 'New channel…', icon: 'plus', action: () => newChannel(ctx) },
    { label: 'New group…', action: async () => {
      const answer = await promptName({ title: 'New group', placeholder: 'Group name', action: 'Create' })
      if (answer) await newGroup(answer.name)
    } },
  ]
}

// MARK: Sidebar

function moreButton(label, onclick) {
  return el('button', { type: 'button', className: 'ch-more', title: label, 'aria-label': label, onclick }, '⋯')
}

function contextMenu(open) {
  return event => {
    event.preventDefault()
    open(event.currentTarget)
  }
}

export function mountChannels(root, ctx) {
  const detach = attach(ctx)
  const list = el('div', { className: 'scroll ch-list' })
  root.classList.add('ch-sidebar')
  root.append(list)
  let signature = ''

  function render() {
    store.ctx = ctx
    const all = channels()
    const layout = sidebarLayout(all)
    const index = chatIndex()
    const expanded = storedSet(EXPANDED)
    const collapsed = storedSet(COLLAPSED)
    const current = store.current
    const texts = []
    for (const machine of channelMachines()) {
      const state = machineState(machine)
      if (state !== 'ready') {
        const text = stateTitle(machine)
        if (!texts.includes(text)) texts.push(text)
      }
    }
    if (!ctx.connected) texts.splice(0, texts.length, 'Connecting…')
    const row = channel => {
      const open = expanded.has(channel.id)
      const threadUnread = index.threads.get(channel.id)
      let last = index.last.get(channel.id)
      const lastThread = !open && index.lastThread.get(channel.id)
      if (lastThread && (!last || lastThread.at > last.at)) last = lastThread
      const live = isLive(channel.id)
      if (open && live && !store.loadedThreads.has(channel.id)) loadThreads(channel.id)
      return {
        channel, open,
        selected: current?.channelID === channel.id && current.conversationID == null,
        running: isRunning(channel.id, null) || (!open && live && store.runs.get(channel.id)?.threads.size > 0),
        unread: index.main.has(channel.id) || (!open && threadUnread?.size > 0),
        status: statusLabel(channel),
        last: last?.text ?? null,
        at: last?.at ? shortDate(last.at) : null,
        loading: open && live && !store.threads.has(channel.id),
        threads: open ? threads(channel.id).map(thread => ({
          thread,
          selected: current?.channelID === channel.id && current.conversationID === thread.conversationId,
          running: isRunning(channel.id, thread.conversationId),
          unread: Boolean(threadUnread?.has(thread.conversationId)),
        })) : [],
      }
    }
    const model = {
      canCreate: machineList().some(machineOnline),
      texts,
      ungrouped: layout.ungrouped.map(row),
      groups: layout.groups.map(({ group, rows }) => ({ group, open: !collapsed.has(group.id), rows: rows.map(row) })),
    }
    const next = JSON.stringify(model)
    if (next === signature) return
    signature = next
    list.replaceChildren(...build(model))
  }

  function build(model) {
    const nodes = [
      el('button', { type: 'button', className: 'ch-new', disabled: !model.canCreate, onclick: () => newChannel(ctx) },
        icon('plus', 14), el('span', {}, 'New channel')),
      ...model.texts.map(text => el('div', { className: 'ch-state muted' }, text)),
      ...model.ungrouped.map(channelItem),
    ]
    if (model.groups.length) {
      nodes.push(el('div', { className: 'ch-groups' }, model.groups.map(({ group, open, rows }) => {
        const heading = el('button', {
          type: 'button', className: 'ch-group-head' + (open ? ' open' : ''), 'aria-expanded': String(open),
          onclick: () => toggleStored(COLLAPSED, group.id),
          oncontextmenu: contextMenu(anchor => groupHeadingMenu(group, anchor)),
        }, icon('chevron-down', 11), el('span', { className: 'ch-group-name' }, group.name))
        const more = moreButton(`${group.name} group options`, () => groupHeadingMenu(group, more))
        return el('div', { className: 'ch-group' }, el('div', { className: 'ch-group-row' }, heading, more),
          open && (rows.length ? rows.map(channelItem) : el('div', { className: 'ch-state muted' }, 'No channels in this group')))
      })))
    }
    if (!model.ungrouped.length && !model.groups.length && hasLoadedChannels() && !model.texts.length) {
      nodes.push(el('div', { className: 'ch-state muted' }, 'No channels yet'))
    }
    return nodes
  }

  function channelItem(r) {
    const { channel } = r
    const open = () => ctx.openChannel({ machineID: channel.machineID, channelID: channel.id })
    const item = el('button', {
      type: 'button', className: 'ch-item', onclick: open, title: channel.name,
      'aria-current': r.selected ? 'page' : null,
      oncontextmenu: contextMenu(anchor => channelMenu(ctx, channel, anchor)),
    },
    el('span', { className: 'ch-line' },
      el('span', { className: 'ch-icon' }, icon('bot', 13)),
      el('span', { className: 'ch-name' }, channel.name),
      r.unread && el('span', { className: 'ch-unread', role: 'img', title: 'Unread', 'aria-label': 'Unread' }),
      r.status && el('span', { className: 'ch-status' }, r.status),
      r.at && el('span', { className: 'ch-time' }, r.at)),
    r.last && el('span', { className: 'ch-last' }, r.last))
    const more = moreButton(`${channel.name} options`, () => channelMenu(ctx, channel, more))
    const chevron = el('button', {
      type: 'button', className: 'ch-chevron' + (r.open ? ' open' : ''), 'aria-expanded': String(r.open),
      title: r.open ? 'Hide threads' : 'Show threads', 'aria-label': `${r.open ? 'Hide' : 'Show'} ${channel.name} threads`,
      onclick: () => { if (toggleStored(EXPANDED, channel.id)) loadThreads(channel.id) },
    }, icon('chevron-down', 12))
    return el('div', { className: 'ch-channel' },
      el('div', { className: 'ch-row' + (r.selected ? ' selected' : '') + (r.running ? ' running' : '') }, item, more, chevron),
      r.open && el('div', { className: 'ch-threads' },
        !r.threads.length && el('div', { className: 'ch-state muted' }, r.loading ? 'Loading threads…' : 'No threads yet'),
        r.threads.map(t => {
          const target = { machineID: channel.machineID, channelID: channel.id, conversationID: t.thread.conversationId }
          const label = threadLabel(t.thread)
          const node = el('button', {
            type: 'button', className: 'ch-thread' + (t.selected ? ' selected' : '') + (t.running ? ' running' : ''),
            title: label, 'aria-current': t.selected ? 'page' : null, onclick: () => ctx.openChannel(target),
            oncontextmenu: contextMenu(anchor => threadMenu(ctx, channel, t.thread, anchor)),
          }, el('span', { className: 'ch-icon' }, icon('message-square', 13)),
          el('span', { className: 'ch-name' + (t.thread.title?.trim() ? '' : ' muted') }, label),
          t.unread && el('span', { className: 'ch-unread', role: 'img', title: 'Unread', 'aria-label': 'Unread' }),
          t.thread.pinned && el('span', { className: 'ch-pin', title: 'Pinned' }, icon('pin', 11)))
          return node
        })))
  }

  const off = listen(render)
  render()
  return {
    update() { ctxChanged(ctx) },
    destroy() {
      off()
      detach()
    },
  }
}

// MARK: Conversation

const drafts = new Map()
const dismissedStatus = new Set()
let pendingSequence = 0

function draftFor(key) {
  if (!drafts.has(key)) drafts.set(key, { text: '', files: [], images: [] })
  return drafts.get(key)
}

function composeText(draft) {
  return [draft.text.trim(), ...draft.files.map(f => `Attached text file: ${f.name}\n\n${f.text}`)].filter(Boolean).join('\n\n')
}

const isPublication = e => Boolean(e.attachments?.length || e.visualReplies?.length)

/** Group before paging so a page boundary never separates a note from the reply it belongs to. */
function turnRows(entries, running, streaming, startedAt) {
  const rows = []
  let input = null, notes = [], output = []
  const finish = () => {
    const last = output.at(-1) ?? notes.at(-1)
    if (last) rows.push({ id: 'reply:' + last.id, kind: 'reply', startedAt: input?.createdAt, commentary: notes, messages: output })
    input = null
    notes = []
    output = []
  }
  for (const entry of entries) {
    if (entry.role === 'user') {
      if (!entry.steering) finish()
      if (!input) input = entry
      rows.push({ id: 'user:' + entry.id, kind: 'user', messages: [entry] })
    } else if (entry.commentary) notes.push(entry)
    else {
      output.push(entry)
      if (isPublication(entry) && !entry.stopped && !entry.error) continue
      finish()
    }
  }
  const hasWork = input || notes.length || output.length || !entries.length
  if ((running && hasWork) || streaming != null) {
    rows.push({ id: 'working:' + (input?.id ?? 0), kind: 'working', startedAt: input?.createdAt ?? startedAt, commentary: notes, messages: output, streaming })
  } else finish()
  return rows
}

function merge(current, incoming) {
  const next = [...current]
  const at = new Map(next.map((e, i) => [e.id, i]))
  for (const entry of incoming) {
    if (at.has(entry.id)) next[at.get(entry.id)] = entry
    else {
      at.set(entry.id, next.length)
      next.push(entry)
    }
  }
  return next
}

function duration(ms) {
  const total = Math.max(0, Math.round(ms / 1000))
  const h = Math.floor(total / 3600), m = Math.floor((total % 3600) / 60), s = total % 60
  return h ? `${h}h ${m}m` : m ? `${m}m ${s}s` : `${s}s`
}

function localTime(ms) {
  return new Date(ms).toLocaleString('en-US', { weekday: 'short', hour: 'numeric', minute: '2-digit', timeZoneName: 'short' })
}

/** The banner's words for a channel's model status, as the Mac shows them. */
function modelStatusText(status, name) {
  const limitText = l => ({
    five_hour: `Your ${l.account} hit its 5-hour usage limit`,
    weekly: `Your ${l.account} hit its weekly usage limit`,
    credits: `Your ${l.account} ran out of credits`,
  })[l.kind] ?? `This ${l.account} ran out of usage`
  const resetText = l => (l.resetsAt != null ? `Resets ${localTime(l.resetsAt)}.`
    : `Reset time not reported; Woven Matter tries again around ${localTime(l.retryAt)}.`)
  if (status.kind === 'returned') {
    return { tone: 'success', title: `${name} is back on ${status.primary}.`, lines: ['Its usage limit reset, so it switched back from the fallback.'] }
  }
  const limits = status.limits ?? []
  const primary = limits.find(l => l.model === status.primary) ?? limits[0]
  const others = limits.filter(l => l !== primary)
  const lines = []
  if (primary) lines.push(resetText(primary))
  for (const l of others) {
    const text = limitText(l)
    lines.push(`Fallback ${l.model}: ${text[0].toLowerCase()}${text.slice(1)}. ${resetText(l)}`)
  }
  if (status.kind === 'paused') {
    lines.push(others.length ? `${name} is out of usage: every fallback is out too.`
      : `${name} is out of usage: this profile has no fallback. Add one under Settings → Channels → Profiles.`)
  } else lines.push(`${name} is now using ${status.active ?? status.primary} until then.`)
  return {
    tone: status.kind === 'paused' ? 'error' : 'warning',
    title: primary ? `${limitText(primary)} (${primary.model}).` : `${status.primary} is unavailable.`,
    lines,
  }
}

class ChannelView {
  constructor(root, ctx, target) {
    this.ctx = ctx
    this.channelID = target.channelID
    this.conversationID = target.conversationID ?? null
    this.key = `${this.channelID}:${this.conversationID ?? 'main'}`
    this.draft = draftFor(this.key)
    this.generation = 0
    this.blocks = new Map()
    this.expanded = new Set()
    this.mode = null
    this.error = null
    this.s = this.fresh([])
    this.build(root)
  }

  fresh(pending) {
    return {
      entries: [], streaming: null, running: false, startedAt: null, pending, origin: null,
      viewedID: null, mainID: null, before: null, loading: true, live: false, items: null, savedCursor: null, paging: false,
    }
  }

  get channel() { return channels().find(c => c.id === this.channelID) ?? null }
  get machine() { return machineOf(this.channelID) ?? store.current?.machineID }
  get isThread() { const s = this.s; return s.viewedID != null && s.mainID != null && s.viewedID !== s.mainID }
  get thread() { return threads(this.channelID).find(t => t.conversationId === this.s.viewedID) ?? null }
  get visible() { return this.isThread ? this.s.entries.filter(e => e.conversationId === this.s.viewedID) : this.s.entries }
  get hasEarlier() { return this.s.before != null || this.s.savedCursor != null }

  ready() {
    const s = this.s
    if (!s.live || !isLive(this.channelID) || s.loading || s.viewedID == null) return false
    return this.conversationID != null ? this.conversationID === s.viewedID : s.viewedID === s.mainID
  }

  build(root) {
    this.root = root
    root.classList.add('ch-view')
    // The title and controls sit in the margins beside the messages; where the
    // title would cover them, it scrolls away with the first message instead.
    this.floatTitle = el('div', { className: 'ch-title-bar ch-float-title' })
    this.scrollTitle = el('div', { className: 'ch-title-bar ch-scroll-title' })
    this.controls = el('div', { className: 'ch-controls' })
    this.banner = el('div', { className: 'ch-banner-slot' })
    this.column = el('div', { className: 'ch-column ch-transcript' })
    this.scroller = el('div', { className: 'ch-scroll', onscroll: () => {
      if (this.scroller.scrollTop < 160 && this.hasEarlier && !this.s.paging && !this.s.loading) this.loadEarlier()
      this.updateJump()
    } }, this.scrollTitle, this.column)
    this.jump = el('button', { type: 'button', className: 'ch-jump', hidden: true, title: 'Latest reply', 'aria-label': 'Latest reply',
      onclick: () => this.scroller.scrollTo({ top: this.scroller.scrollHeight, behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' }) },
    icon('arrow-down', 13))
    this.errorSlot = el('div', { className: 'ch-error-slot' })
    this.input = el('textarea', {
      className: 'ch-input', rows: 1, value: this.draft.text, 'aria-label': 'Message',
      oninput: () => { this.draft.text = this.input.value; this.autosize(); this.updateComposer() },
      onkeydown: event => this.keydown(event),
      onpaste: event => {
        const files = [...(event.clipboardData?.files ?? [])]
        if (files.length) {
          event.preventDefault()
          return this.attach(files)
        }
      },
    })
    this.chips = el('div', { className: 'ch-chips' })
    this.file = el('input', {
      type: 'file', multiple: true, hidden: true,
      accept: IMAGE_TYPES.join(',') + ',.txt,.md,.csv,.json,.log,.xml,.yaml,.yml,.ts,.tsx,.js,.jsx,.py,.html,.css,.sh,text/*',
      onchange: () => { const files = [...this.file.files]; this.file.value = ''; return this.attach(files) },
    })
    this.attachButton = iconButton('Attach images, text or code files', 'plus', () => this.file.click())
    this.stopButton = button('Stop', () => this.stop(), null, 'ch-stop')
    this.sendButton = el('button', { type: 'button', className: 'primary ch-send', title: 'Send', 'aria-label': 'Send', onclick: () => this.send() }, icon('arrow-up', 14))
    this.composer = el('div', {
      className: 'ch-composer',
      ondragover: event => { if (event.dataTransfer?.types.includes('Files')) event.preventDefault() },
      ondrop: event => {
        const files = [...(event.dataTransfer?.files ?? [])]
        if (!files.length) return
        event.preventDefault()
        return this.attach(files)
      },
    }, this.chips, this.input, el('div', { className: 'row ch-composer-row' }, this.attachButton, el('span', { className: 'spacer' }), this.stopButton, this.sendButton), this.file)
    // Model status, an error and the glass composer float over the transcript's end.
    this.stack = el('div', { className: 'ch-stack' }, this.jump, this.banner, this.errorSlot, this.composer)
    root.append(this.scroller, this.floatTitle, this.controls, this.stack)
    this.resize = new ResizeObserver(() => this.layout())
    this.resize.observe(root)
    this.resize.observe(this.stack)
    this.clock = setInterval(() => this.tick(), 1000)
    this.visibility = () => { if (document.visibilityState === 'visible') this.readIfShown() }
    document.addEventListener('visibilitychange', this.visibility)
    this.renderChips()
    this.updateComposer()
    this.storeChanged()
    requestAnimationFrame(() => { this.autosize(); this.input.focus({ preventScroll: true }) })
  }

  /** The runtime came or went, or what the sidebar knows changed. */
  storeChanged() {
    const mode = isLive(this.channelID) ? 'live' : isReadingSaved(this.channelID) ? 'saved' : 'none'
    if (mode !== this.mode) this.open(mode)
    this.renderHead()
    this.renderBanner()
    this.schedule()
    this.readIfShown()
  }

  open(mode) {
    this.closeStream()
    this.mode = mode
    const gen = ++this.generation
    this.s = this.fresh(this.s.pending)
    this.blocks.forEach(b => b.node.remove())
    this.blocks.clear()
    this.stick = true
    if (mode === 'live') {
      const request = { type: 'conversation.open', channelId: this.channelID }
      if (this.conversationID != null) request.conversationId = this.conversationID
      this.closeFollow = follow(subscribe, 'channels.subscribe', { open: request }, this.machine,
        reply => this.opened(reply, gen), event => this.event(event, gen), error => this.ended(error, gen))
    } else if (mode === 'saved') {
      this.loadSaved(gen).catch(error => { if (gen === this.generation) { this.s.loading = false; this.setError(error.message) } })
    }
    this.schedule()
  }

  closeStream() {
    clearTimeout(this.reopenTimer)
    this.closeFollow?.()
    this.closeFollow = null
  }

  opened(reply, gen) {
    if (gen !== this.generation) return
    applyStatus(reply.status)
    const snapshot = reply.opened
    if (!snapshot) return
    const s = this.s
    s.entries = merge([], snapshot.entries)
    s.running = snapshot.running
    s.startedAt = snapshot.running ? Date.now() : null
    s.streaming = snapshot.streaming ?? null
    s.origin = snapshot.threadOrigin ?? null
    s.viewedID = snapshot.conversationId
    s.mainID = snapshot.mainConversationId
    s.before = snapshot.beforeEntryId ?? null
    const recorded = new Set(s.entries.filter(e => e.role === 'user').map(e => e.text))
    s.pending = s.pending.filter(p => !recorded.has(p.text))
    s.loading = false
    s.live = true
    this.error = null
    this.stick = true
    loadThreads(this.channelID)
    this.renderHead()
    this.schedule()
    this.readIfShown()
  }

  event(event, gen) {
    if (gen !== this.generation) return
    if (event?.type === 'status') return applyStatus(event.status)
    const message = event?.type === 'message' ? event.message : null
    if (message?.type !== 'event' || message.channelId !== this.channelID || message.conversationId !== this.s.viewedID) return
    const s = this.s, update = message.event
    switch (update.kind) {
      case 'run': {
        const started = update.state === 'start'
        if (started !== s.running) s.startedAt = started ? Date.now() : null
        s.running = started
        if (!started) {
          s.streaming = null
          loadThreads(this.channelID)
        }
        break
      }
      case 'assistant_start': s.streaming = update.text; break
      case 'delta': s.streaming = (s.streaming ?? '') + update.text; break
      case 'entry': {
        const entry = update.entry
        if (entry.role === 'user') {
          const i = s.pending.findIndex(p => p.text === entry.text)
          if (i >= 0) s.pending.splice(i, 1)
        } else {
          s.streaming = null
          this.error = null
        }
        s.entries = merge(s.entries, [entry])
        break
      }
      case 'error': this.error = update.message; break
    }
    this.renderError()
    this.schedule()
  }

  ended(error, gen) {
    if (gen !== this.generation) return
    this.s.live = false
    this.s.loading = false
    this.setError(error?.message ?? 'The conversation closed.')
    this.reopenTimer = setTimeout(() => {
      if (gen === this.generation && isLive(this.channelID)) this.open('live')
    }, 3000)
  }

  /** The conversation as the library holds it; sending stays off. */
  async loadSaved(gen) {
    const s = this.s
    const main = savedChat(this.channelID, null)
    s.mainID = main?.conversationID ?? null
    const chat = savedChat(this.channelID, this.conversationID)
    if (!chat) {
      s.viewedID = this.conversationID ?? s.mainID
      s.items = []
      s.loading = false
      return this.schedule()
    }
    const items = await call('sessions.items', { sessionID: chat.session.id, afterSequence: 0, beforeSequence: Number.MAX_SAFE_INTEGER, limit: SAVED_PAGE })
    if (gen !== this.generation) return
    s.viewedID = chat.conversationID
    s.items = items
    s.savedCursor = items[0]?.sequence > 1 ? { sessionID: chat.session.id, before: items[0].sequence } : null
    s.loading = false
    this.stick = true
    this.schedule()
  }

  async loadEarlier() {
    const s = this.s, gen = this.generation
    if (s.paging || !this.hasEarlier) return
    s.paging = true
    this.schedule()
    try {
      while (gen === this.generation) {
        if (s.before != null) {
          const before = s.before
          const page = await channelCall('conversation.history', { channelId: this.channelID, conversationId: s.viewedID, beforeEntryId: before })
          if (gen !== this.generation) return
          s.before = page.beforeEntryId > 0 && page.beforeEntryId < before ? page.beforeEntryId : null
          if (page.entries.length) {
            this.keepPlace()
            s.entries = merge(page.entries, s.entries)
            break
          }
        } else if (s.savedCursor) {
          const { sessionID, before } = s.savedCursor
          const items = await call('sessions.items', { sessionID, afterSequence: 0, beforeSequence: before, limit: SAVED_PAGE })
          if (gen !== this.generation) return
          const oldest = items[0]?.sequence
          s.savedCursor = oldest > 1 && oldest < before ? { sessionID, before: oldest } : null
          if (items.length) {
            this.keepPlace()
            s.items = [...items, ...s.items]
            break
          }
        } else break
      }
    } catch (error) {
      if (gen === this.generation) this.setError(error.message)
    } finally {
      if (gen === this.generation) {
        s.paging = false
        this.schedule()
      }
    }
  }

  keepPlace() {
    this.fromBottom = this.scroller.scrollHeight - this.scroller.scrollTop
  }

  readIfShown() {
    if (document.visibilityState !== 'visible' || this.s.loading || this.mode === 'none') return
    markRead(this.channelID, this.conversationID)
  }

  // MARK: Header and banner

  renderHead() {
    const channel = this.channel
    const thread = this.thread
    const isThread = this.conversationID != null
    const name = channel?.name ?? store.saved.channels.find(c => c.id === this.channelID)?.name ?? 'Channel'
    const title = isThread ? threadLabel(thread) : name
    const fromThread = thread && thread.parentConversationId != null && this.s.mainID != null && thread.parentConversationId !== this.s.mainID
    const signature = JSON.stringify([title, isThread, fromThread, name, channel?.profileName, channel?.defaultProfile, Boolean(channel), isLive(this.channelID)])
    if (signature === this.headSignature) return
    this.headSignature = signature
    const titleNodes = () => [
      el('span', { className: 'ch-title' + (isThread && !thread?.title?.trim() ? ' muted' : '') }, title),
      isThread && el('span', { className: 'ch-subtitle muted' }, fromThread ? 'in a thread' : `in ${name}`),
    ]
    this.floatTitle.replaceChildren(...titleNodes().filter(Boolean))
    this.scrollTitle.replaceChildren(...titleNodes().filter(Boolean))
    const controls = []
    if (channel?.profileName) {
      const profile = el('button', {
        type: 'button', className: 'ch-control ch-profile', disabled: !isLive(channel.id),
        title: `Profile for ${channel.name} · ${channel.profileName}`, 'aria-label': `Profile for ${channel.name}`,
        onclick: () => this.profileMenu(profile),
      }, icon('brain', 14), el('span', { className: 'ch-profile-name' }, channel.profileName), icon('chevron-down', 11))
      controls.push(profile)
    }
    if (channel && isThread) {
      controls.push(el('button', {
        type: 'button', className: 'ch-control ch-control-icon', title: 'Back to Main', 'aria-label': 'Back to Main',
        onclick: () => this.ctx.openChannel({ machineID: channel.machineID, channelID: channel.id }),
      }, icon('x', 14)))
    }
    this.controls.replaceChildren(...controls)
    this.layout()
  }

  /** As the Mac lays out a channel pane: the margins beside the 720-point column hold the header. */
  layout() {
    const root = this.root
    const width = root.clientWidth
    if (!width) return
    const inset = parseFloat(getComputedStyle(root).getPropertyValue('--ch-inset')) || 32
    const margin = Math.max(inset, (width - 720) / 2)
    root.style.setProperty('--ch-margin', margin + 'px')
    root.dataset.title = margin >= 96 ? 'float' : 'scroll'
    // The buttons sit in a row while they fit the margin, else stack down it.
    root.dataset.controls = 'measure'
    root.dataset.controls = this.controls.offsetWidth > margin ? 'stack' : 'row'
    const stack = this.stack.offsetHeight
    if (stack !== this.stackHeight) {
      const atEnd = this.atEnd()
      this.stackHeight = stack
      root.style.setProperty('--ch-stack', stack + 'px')
      if (atEnd) this.scroller.scrollTop = this.scroller.scrollHeight
    }
    this.updateJump()
  }

  atEnd() {
    const scroller = this.scroller
    return scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 48
  }

  updateJump() {
    const hidden = this.atEnd() || this.mode === 'none' || this.s.loading
    if (this.jump.hidden !== hidden) this.jump.hidden = hidden
  }

  async profileMenu(anchor) {
    const channel = this.channel
    if (!channel) return
    const { profiles, defaultId } = await channelCall('profiles.list')
    const fallback = profiles.find(p => p.id === defaultId)
    const set = profileId => channelCall('channels.setProfile', { channelId: channel.id, profileId }).then(() => loadChannels(channel.machineID))
    menu(anchor, [
      { label: fallback ? `Default (${fallback.name})` : 'Default', checked: channel.defaultProfile, action: () => set(null) },
      null,
      ...profiles.map(p => ({ label: p.name, checked: !channel.defaultProfile && channel.profileId === p.id, action: () => set(p.id) })),
    ])
  }

  renderBanner() {
    const channel = this.channel
    const status = channel?.modelStatus
    const key = status && `${channel.id}:${status.kind}:${status.at ?? 0}`
    if (key === this.bannerKey) return
    this.bannerKey = key
    if (!status || dismissedStatus.has(key)) return this.banner.replaceChildren()
    const text = modelStatusText(status, channel.name)
    this.banner.replaceChildren(el('div', { className: `ch-banner ch-tone-${text.tone}`, role: 'status' },
      icon(text.tone === 'success' ? 'circle-check' : 'circle-alert', 15),
      el('div', { className: 'ch-banner-text' }, el('div', { className: 'ch-banner-title' }, text.title),
        text.lines.map(line => el('div', { className: 'muted' }, line))),
      button('Dismiss', () => { dismissedStatus.add(key); this.bannerKey = null; this.renderBanner() }, null, 'ch-quiet')))
  }

  setError(message) {
    this.error = message
    this.renderError()
  }

  renderError() {
    const lastError = this.visible.at(-1)?.error
    if (!this.error || this.error === lastError) {
      delete this.errorSlot.dataset.text
      return this.errorSlot.replaceChildren()
    }
    if (this.errorSlot.dataset.text === this.error) return
    this.errorSlot.dataset.text = this.error
    this.errorSlot.replaceChildren(el('div', { className: 'ch-error', role: 'alert' }, icon('circle-alert', 15),
      el('span', {}, this.error), el('span', { className: 'spacer' }),
      iconButton('Dismiss', 'x', () => { this.error = null; this.renderError() })))
  }

  // MARK: Transcript

  schedule() {
    if (this.frame) return
    this.frame = requestAnimationFrame(() => {
      this.frame = null
      this.render()
    })
  }

  render() {
    const scroller = this.scroller
    const atEnd = this.stick || this.atEnd()
    this.reconcile(this.blocksToShow())
    if (this.fromBottom != null) {
      scroller.scrollTop = scroller.scrollHeight - this.fromBottom
      this.fromBottom = null
    } else if (atEnd) scroller.scrollTop = scroller.scrollHeight
    if (!this.s.loading) this.stick = false
    this.renderError()
    this.updateComposer()
    this.updateJump()
  }

  /** Keep built nodes in place: moving a visual reply's frame would reload it. */
  reconcile(blocks) {
    const next = new Map()
    const nodes = blocks.map(block => {
      let entry = this.blocks.get(block.key)
      if (!entry || entry.sig !== block.sig) entry = { sig: block.sig, node: block.build() }
      next.set(block.key, entry)
      return entry.node
    })
    for (const [key, entry] of this.blocks) if (next.get(key) !== entry) entry.node.remove()
    let cursor = this.column.firstChild
    for (const node of nodes) {
      if (node === cursor) cursor = cursor.nextSibling
      else this.column.insertBefore(node, cursor)
    }
    this.blocks = next
    this.clockNode = this.column.querySelector('[data-clock]')
  }

  blocksToShow() {
    const s = this.s
    const channel = this.channel
    const block = (key, sig, build) => ({ key, sig: JSON.stringify(sig), build })
    const notice = (key, title, detail, spinning) => block(key, [title, detail, spinning], () =>
      el('div', { className: 'empty ch-empty' }, spinning ? el('span', { className: 'ch-spinner' }) : icon('bot', 20),
        el('div', { className: 'ch-empty-title' }, title), detail && el('div', { className: 'muted' }, detail)))
    if (!channel) {
      const known = hasLoadedChannels() && this.ctx.connected
      return [notice('gone', known ? 'This channel was deleted' : 'Loading…', null, !known)]
    }
    if (this.mode === 'none') {
      const machine = channel.machineID
      return [notice('off', this.ctx.connected ? stateTitle(machine) : 'Connecting…', store.statuses.get(machine)?.message ?? null,
        ['starting', 'ready'].includes(machineState(machine)))]
    }
    if (this.mode === 'saved') return this.savedBlocks(block, notice)
    const entries = this.visible
    const isEmpty = !this.hasEarlier && !entries.length && !s.pending.length && !s.running && s.streaming == null
    if (s.loading && !entries.length && !s.pending.length) return [notice('loading', 'Loading…', null, true)]
    const blocks = []
    const starting = this.isThread ? (s.origin ?? (this.thread && s.entries.find(e => e.id === this.thread.forkedAt))) : null
    if (starting) {
      blocks.push(block('origin', [starting.id, starting.text], () => el('div', { className: 'ch-origin' },
        el('div', { className: 'ch-origin-label muted' }, 'Started from'), this.entryBody(starting))))
    }
    if (isEmpty) {
      blocks.push(starting || this.conversationID != null
        ? notice('empty', 'New thread', 'It picks up from the message you chose.')
        : notice('empty', `Say hello to ${channel.name}`, 'This is its main conversation. Start a thread from any message.'))
      return blocks
    }
    if (this.hasEarlier) blocks.push(this.earlierBlock(block))
    const canThread = this.ready()
    const allThreads = threads(this.channelID)
    const replies = entry => allThreads.filter(t => (t.parentConversationId === s.viewedID || t.parentConversationId === entry.conversationId)
      && t.forkedAt === entry.id && t.conversationId !== s.viewedID)
    const message = (entry, first, note = false) => {
      const linked = replies(entry).map(t => [t.conversationId, threadLabel(t), Boolean(t.title?.trim())])
      const visualOnly = !entry.text && entry.visualReplies?.length && !entry.attachments?.length && !entry.error
      const thread = canThread && !visualOnly && !note
      return block('msg:' + entry.id, [entry, linked, thread, first, note], () => this.messageNode(entry, linked, thread, first, note))
    }
    for (const turn of turnRows(entries, s.running, s.streaming, s.startedAt)) {
      if (turn.kind === 'user') {
        blocks.push(message(turn.messages[0], true))
        continue
      }
      const open = this.expanded.has(turn.id)
      const last = turn.messages.at(-1)
      const status = turn.kind === 'working' ? 'running' : last?.error ? 'failed' : last?.stopped || !turn.messages.length ? 'stopped' : 'done'
      blocks.push(block('head:' + turn.id, [status, turn.startedAt, last?.createdAt, turn.commentary.length, open], () =>
        this.workHeader(turn, status, open)))
      if (open) for (const note of turn.commentary) blocks.push(message(note, false, true))
      for (const entry of turn.messages) {
        if (entry.text || isPublication(entry) || entry.error) blocks.push(message(entry, false))
      }
      if (turn.kind === 'working') {
        const live = turn.streaming?.trim() ? turn.streaming : open ? null : turn.commentary.at(-1)?.text ?? null
        blocks.push(block('live:' + turn.id, [live], () => el('div', { className: 'ch-live' },
          live && messageRow(this.item({ id: 'live' }, { type: 'assistantMessage', text: live, attachments: [] }), this.ctx, this.machine, null),
          el('span', { className: 'ch-dots', 'aria-label': 'Working' }, el('span'), el('span'), el('span')))))
      }
    }
    for (const pending of s.pending) {
      blocks.push(block('pending:' + pending.id, [pending.text], () => el('div', { className: 'ch-msg ch-user ch-pending ch-turn-start' },
        messageRow(this.item({ id: 'pending' + pending.id }, { type: 'userMessage', text: pending.text, attachments: [] }), this.ctx, this.machine, null))))
    }
    if (s.pending.length && !s.running && s.streaming == null) {
      blocks.push(block('pending-work', [], () => el('div', { className: 'ch-work ch-turn-start' }, el('span', { className: 'ch-spinner' }), el('span', { className: 'muted' }, 'Working…'))))
    }
    return blocks
  }

  savedBlocks(block, notice) {
    const s = this.s
    if (s.loading) return [notice('loading', 'Loading…', null, true)]
    const shown = (s.items ?? []).filter(item => {
      const type = item.content?.type
      if (type === 'notice') return !['subagentReport', 'turnEnded'].includes(item.content.notice?.kind)
      return ['userMessage', 'assistantMessage', 'visualReply'].includes(type)
    })
    const machine = this.channel?.machineID
    const blocks = [block('saved-note', [machine], () => el('div', { className: 'ch-saved-note muted' },
      `${machineName(machine)} is unavailable. Showing what this library holds.`))]
    if (s.savedCursor) blocks.push(this.earlierBlock(block))
    if (!shown.length && !s.savedCursor) blocks.push(notice('empty', 'No messages yet', null))
    for (const item of shown) {
      blocks.push(block('item:' + item.id, [item.sequence, item.content], () => el('div', {
        className: 'ch-msg ' + (item.content.type === 'userMessage' ? 'ch-user ch-turn-start' : 'ch-assistant'),
      }, messageRow(item, this.ctx, undefined, value => this.reuse(value)))))
    }
    return blocks
  }

  earlierBlock(block) {
    return block('earlier', [this.s.paging], () => el('div', { className: 'ch-earlier' },
      this.s.paging ? el('span', { className: 'ch-spinner' }) : button('Show earlier messages', () => this.loadEarlier(), null, 'ch-quiet')))
  }

  /** An entry as the session item `messageRow` draws; one without a sequence is still being written. */
  item(entry, content, suffix = '') {
    const item = { id: `channel:${this.channelID}:${entry.id}${suffix}`, sessionID: '', createdAt: entry.createdAt, content }
    if (typeof entry.id === 'number') item.sequence = entry.id
    return item
  }

  entryBody(entry) {
    const reuse = value => this.reuse(value)
    const nodes = []
    if (entry.role === 'user') {
      nodes.push(messageRow(this.item(entry, { type: 'userMessage', text: entry.text.trim(), attachments: entry.attachments ?? [], steering: Boolean(entry.steering) }), this.ctx, this.machine, reuse))
    } else {
      if (entry.text || entry.attachments?.length) {
        nodes.push(messageRow(this.item(entry, { type: 'assistantMessage', text: entry.text, attachments: entry.attachments ?? [] }), this.ctx, this.machine, reuse))
      }
      ;(entry.visualReplies ?? []).forEach((reply, index) => {
        nodes.push(messageRow(this.item(entry, { type: 'visualReply', visualReply: reply }, ':' + index), this.ctx, this.machine, reuse))
      })
    }
    return nodes
  }

  messageNode(entry, linked, canThread, first, note) {
    const user = entry.role === 'user'
    const issue = entry.issue === 'signIn' ? 'Its model is not signed in. Check Settings → Subscriptions & API Keys.'
      : entry.issue === 'limit' ? 'Its model hit a usage limit. Change its model under Settings → Channels.' : null
    const body = this.entryBody(entry)
    // Start thread joins the row's own copy and time, as on the Mac.
    const actions = canThread && body.at(-1)?.querySelector(':scope > .msg-actions')
    const start = canThread && button('Start thread', () => this.startThread(entry), 'git-branch', 'ch-action')
    if (actions) actions.prepend(start)
    return el('div', { className: 'ch-msg ' + (user ? 'ch-user' : note ? 'ch-assistant ch-note' : 'ch-assistant') + (first ? ' ch-turn-start' : '') },
      body,
      entry.error && el('div', { className: 'ch-inline-error' }, icon('circle-alert', 14), el('span', {}, entry.error)),
      entry.error && issue && el('div', { className: 'ch-issue muted' }, issue),
      linked.length > 0 && el('div', { className: 'ch-replies' }, linked.map(([conversationID, label, titled]) =>
        el('button', { type: 'button', className: 'ch-reply' + (titled ? '' : ' muted'), 'aria-label': `Open thread: ${label}`,
          onclick: () => this.ctx.openChannel({ machineID: this.channel?.machineID, channelID: this.channelID, conversationID }) },
        icon('message-square-reply', 12), el('span', {}, label)))),
      start && !actions && el('div', { className: 'ch-actions' }, start))
  }

  workHeader(turn, status, open) {
    const label = el('span', { className: 'ch-work-label' })
    if (status === 'running') {
      label.dataset.clock = String(turn.startedAt ?? '')
      label.textContent = turn.startedAt ? `Working… ${duration(Date.now() - turn.startedAt)}` : 'Working…'
    } else {
      const last = turn.messages.at(-1)
      const took = turn.startedAt && last ? ' ' + duration(last.createdAt - turn.startedAt) : ''
      label.textContent = status === 'failed' ? 'Failed' : status === 'stopped' ? 'Stopped' : took ? `Worked for${took}` : 'Done'
    }
    const glyph = status === 'running' ? el('span', { className: 'ch-spinner' })
      : icon(status === 'failed' ? 'circle-alert' : status === 'stopped' ? 'x' : 'circle-check', 14)
    const toggle = turn.commentary.length > 0 && el('button', {
      type: 'button', className: 'ch-work-toggle' + (open ? ' open' : ''), 'aria-expanded': String(open),
      title: "Shows this turn's progress messages",
      onclick: () => {
        if (open) this.expanded.delete(turn.id)
        else this.expanded.add(turn.id)
        this.schedule()
      },
    }, label, icon('chevron-down', 12))
    return el('div', { className: `ch-work ch-work-${status} ch-turn-start` }, glyph, toggle || label)
  }

  tick() {
    const node = this.clockNode
    if (!node?.isConnected) return
    const start = Number(node.dataset.clock)
    if (start) node.textContent = `Working… ${duration(Date.now() - start)}`
  }

  async startThread(entry) {
    const { thread } = await channelCall('thread.fork', { channelId: this.channelID, conversationId: this.s.viewedID, entryId: entry.id })
    await loadThreads(this.channelID)
    toggleStored(EXPANDED, this.channelID, true)
    this.ctx.openChannel({ machineID: this.channel?.machineID, channelID: this.channelID, conversationID: thread.conversationId })
  }

  // MARK: Composer

  reuse(value) {
    const text = typeof value === 'string' ? value : value?.content?.text ?? value?.text
    if (!text) return
    this.input.value = this.draft.text = text
    this.autosize()
    this.input.focus()
    this.updateComposer()
  }

  autosize() {
    this.input.style.height = 'auto'
    this.input.style.height = Math.min(this.input.scrollHeight, 240) + 'px'
  }

  keydown(event) {
    if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
      event.preventDefault()
      return this.send()
    }
    if (event.key === 'Escape' && this.s.running && this.ready()) {
      event.preventDefault()
      return this.stop()
    }
  }

  updateComposer() {
    const ready = this.ready()
    const channel = this.channel
    const placeholder = !ready
      ? this.mode === 'saved' ? `${machineName(channel?.machineID)} is unavailable` : 'Connecting…'
      : this.isThread ? 'Reply in thread…' : `Message ${channel?.name ?? 'the channel'}…`
    if (this.input.placeholder !== placeholder) this.input.placeholder = placeholder
    const hasContent = Boolean(composeText(this.draft) || this.draft.images.length)
    this.sendButton.disabled = !ready || this.sending || !hasContent || this.uploading > 0
    this.attachButton.disabled = !ready
    this.stopButton.hidden = !(this.s.running && ready)
    this.stopButton.disabled = Boolean(this.stopping)
  }

  renderChips() {
    const chip = (kind, item) => el('span', { className: 'ch-chip' }, icon('file-text', 12),
      el('span', { className: 'ch-chip-name' }, item.name),
      iconButton(`Remove ${item.name}`, 'x', () => {
        if (kind === 'image') this.draft.images = this.draft.images.filter(i => i !== item)
        else this.draft.files = this.draft.files.filter(f => f !== item)
        this.renderChips()
        this.updateComposer()
      }))
    this.chips.replaceChildren(...this.draft.images.map(i => chip('image', i)), ...this.draft.files.map(f => chip('file', f)))
    this.chips.hidden = !this.chips.childElementCount
  }

  async attach(files) {
    if (!this.ready()) return
    const machine = this.channel?.machineID
    this.uploading = (this.uploading ?? 0) + 1
    this.updateComposer()
    try {
      for (const file of files) {
        if (IMAGE_TYPES.includes(file.type)) {
          if (file.size > MAX_IMAGE_BYTES) throw Error(`${file.name}: attach images smaller than 3 MB.`)
          if (this.draft.images.length >= MAX_IMAGES) throw Error(`Attach at most ${MAX_IMAGES} images to one message.`)
          const ref = await upload(file, machine)
          this.draft.images.push({ name: file.name.slice(0, 255) || 'Image', attachment: { name: file.name.slice(0, 255) || 'Image', mimeType: file.type, digest: ref.digest, size: ref.size } })
        } else {
          if (!TEXT_FILE.test(file.name) && !file.type.startsWith('text/')) {
            throw Error(`${file.name}: attach images, or text, code and CSV files. Other documents are not supported yet.`)
          }
          if (file.size > MAX_TEXT_FILE) throw Error(`${file.name}: attach text files smaller than 80 KB.`)
          const text = await file.text()
          if (text.includes('\0') || text.includes('\uFFFD')) throw Error(`${file.name} contains binary data. Choose a text file.`)
          this.draft.files.push({ name: file.name, text })
        }
        this.renderChips()
      }
      this.setError(null)
    } catch (error) {
      this.setError(error.message)
    } finally {
      this.uploading--
      this.renderChips()
      this.updateComposer()
    }
  }

  async send() {
    const draft = this.draft
    const text = composeText(draft)
    if ((!text && !draft.images.length) || !this.ready() || this.sending || this.uploading > 0) return
    if (text.length > MAX_MESSAGE) return this.setError('Message and attachments must total fewer than 100,000 characters.')
    const s = this.s, gen = this.generation
    const sent = { text: draft.text, files: draft.files, images: draft.images }
    Object.assign(draft, { text: '', files: [], images: [] })
    this.input.value = ''
    this.autosize()
    this.renderChips()
    const pending = { id: ++pendingSequence, text }
    s.pending.push(pending)
    this.sending = true
    this.stick = true
    this.setError(null)
    this.schedule()
    const fields = { channelId: this.channelID, conversationId: s.viewedID, text }
    if (sent.images.length) fields.attachments = sent.images.map(i => i.attachment)
    try {
      await channelCall('message.send', fields)
    } catch (error) {
      s.pending = s.pending.filter(p => p !== pending)
      draft.text = draft.text ? sent.text + '\n' + draft.text : sent.text
      draft.files = [...sent.files, ...draft.files]
      draft.images = [...sent.images, ...draft.images]
      if (gen === this.generation) {
        this.input.value = draft.text
        this.autosize()
        this.renderChips()
      }
      this.setError(error.message)
    } finally {
      this.sending = false
      this.schedule()
    }
  }

  async stop() {
    if (this.stopping || this.s.viewedID == null) return
    this.stopping = true
    this.updateComposer()
    try {
      await channelCall('conversation.abort', { channelId: this.channelID, conversationId: this.s.viewedID })
      this.s.pending = []
      this.schedule()
    } catch (error) {
      this.setError(error.message)
    } finally {
      this.stopping = false
      this.updateComposer()
    }
  }

  close() {
    this.generation++
    this.closeStream()
    clearInterval(this.clock)
    this.resize.disconnect()
    if (this.frame) cancelAnimationFrame(this.frame)
    document.removeEventListener('visibilitychange', this.visibility)
  }
}

export function mountChannel(root, ctx, target) {
  const detach = attach(ctx)
  store.current = { machineID: target.machineID, channelID: target.channelID, conversationID: target.conversationID ?? null }
  if (target.conversationID != null) toggleStored(EXPANDED, target.channelID, true)
  emit()
  const view = new ChannelView(root, ctx, target)
  const off = listen(() => view.storeChanged())
  const current = store.current
  return {
    update() {
      ctxChanged(ctx)
    },
    destroy() {
      off()
      view.close()
      if (store.current === current) {
        store.current = null
        emit()
      }
      detach()
    },
  }
}
