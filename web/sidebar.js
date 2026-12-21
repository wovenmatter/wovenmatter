import { el, button, icon, iconButton, menu, runtimeIcon, shortDate, toast } from './ui.js'
import { call } from './client.js'
import { devices, newProject, projectMenu } from './projects.js'
import { channelsMenuItems, mountChannels } from './channels.js'

const utilities = [
  ['settings', 'Settings', 'settings'], ['library', 'Library', 'library-big'],
  ['schedules', 'Scheduled tasks', 'calendar-clock'], ['databases', 'Databases', 'database'],
  ['usage', 'Usage', 'bar-chart-3']
]
const modes = { Chats: 'square-pen', Notes: 'file-pen-line', Apps: 'text-pen' }
const text = value => el('span', { className: 'truncate' }, value)
const blank = value => el('div', { className: 'rail-empty' }, value)
const mark = () => el('span', { className: 'unread-dot', title: 'Unread' })
const small = matchMedia('(max-width: 640px)')
const compact = matchMedia('(max-width: 903px)')

export function sidebar(ctx) {
  const nav = document.querySelector('#navigation'), contents = document.querySelector('#contents')
  const workspace = document.querySelector('#workspace')
  let hidden = compact.matches, page = 'project', showing = false, mode = 'Chats'
  let query = '', filter = 'All', channelList, drag
  const closed = new Set(['Settled'])
  const reopen = iconButton('Show sidebar', 'panel-left-open', () => { hidden = false; draw() })
  reopen.classList.add('reopen')
  document.querySelector('main').prepend(reopen)
  const collapse = () => iconButton('Hide sidebar', 'sidebar-left-collapse', () => { hidden = true; draw() })
  compact.addEventListener('change', () => { hidden = compact.matches; draw() })
  const device = id => ctx.machines.find(m => m.machine.id === id)?.machine.name
  const folders = new Map()
  const projectOf = item => item.kind ? item.projectID : folders.get(item.folderID)?.id
  const name = item => item.title || (item.kind === 'html' ? 'Untitled app' : item.kind ? 'Untitled note' : 'New Chat')
  const selected = id => ctx.selected === id ? ' selected' : ''
  const chatRows = () => ctx.sessions.filter(s => !s.archived && s.runtime !== 'channels')
  const mainChat = s => !s.parentID || s.independent || ctx.running.get(s.id)?.awaiting
  const inboxRows = () => [...chatRows().filter(mainChat), ...ctx.saved.chats.map(c => c.session).filter(s => !s.archived)]
    .sort((a, b) => b.lastActivityAt - a.lastActivityAt)
  const pickProject = (anchor, action) => menu(anchor, [
    { label: 'No project', action: () => action(null) },
    ...ctx.projects.length ? [null, ...ctx.projects.map(p => ({ label: p.name, action: () => action(p.id) }))] : []
  ])
  const newChat = e => pickProject(e.currentTarget, id => ctx.openChat(null, id))
  function show(next, projectID = ctx.projectID) {
    ctx.projectID = projectID
    page = next
    hidden = false
    showing = true
    query = ''
    filter = 'All'
    draw()
  }
  ctx.showProject = id => show('project', id)

  function section(parent, label, build) {
    const open = !closed.has(label)
    parent.append(el('button', { className: 'rail-heading', 'aria-expanded': open, onclick: () => {
      if (open) closed.add(label)
      else closed.delete(label)
      draw()
    } }, label, el('span', { className: 'spacer' }), icon('chevron-down', 12)))
    if (open) build()
  }

  function navigation() {
    const header = el('div', { className: 'rail-top' },
      el('div', { className: 'row brand' }, el('img', { src: '/mark.svg', width: 14, height: 18, alt: '' }), 'Woven Matter'),
      iconButton('New chat', 'square-pen', newChat),
      iconButton('New note', 'file-pen-line', e => pickProject(e.currentTarget, id => ctx.create('note', id))), collapse())
    const list = el('div', { className: 'rail-body' })
    function row(label, glyph, action, active, count) {
      const node = el('button', { className: 'rail-row' + (active ? ' selected' : ''), onclick: action },
        icon(glyph), text(label), count > 0 && el('small', {}, count))
      list.append(node)
      return node
    }
    const visible = showing || ctx.layout === 'split' && !compact.matches
    row('Inbox', 'inbox', () => show('inbox'), visible && page === 'inbox', inboxRows().filter(s => s.unread).length)
    row('Channels', 'bot', () => show('channels'), visible && page === 'channels')
    section(list, 'Projects', () => {
      const counts = new Map()
      for (const item of [...chatRows(), ...ctx.artifacts.filter(a => !a.trashed)]) {
        const id = projectOf(item)
        counts.set(id, (counts.get(id) ?? 0) + 1)
      }
      const all = row('All projects', 'folder-open', () => ctx.showProject(null), page === 'project' && !ctx.projectID)
      dropTarget(all, null)
      row('New project', 'plus', () => newProject(ctx))
      for (const project of ctx.projects) {
        const entry = row(project.name, project.pinned ? 'pin' : 'folder', () => ctx.showProject(project.id),
          page === 'project' && ctx.projectID === project.id, counts.get(project.id))
        entry.title = project.folders.filter(f => f.current).map(f => [device(f.machineID), f.path].join(' · ')).join('\n')
        entry.oncontextmenu = e => { e.preventDefault(); projectMenu(ctx, entry, project) }
        dropTarget(entry, project.id)
      }
      row('Trash', 'trash-2', () => show('trash'), visible && page === 'trash')
    })
    section(list, 'Recents', () => {
      const recent = chatRows().filter(mainChat).slice(0, 20)
      if (!recent.length) list.append(blank('No recent items'))
      for (const item of recent) {
        const entry = el('button', { className: 'rail-row' + selected(item.id), onclick: () => ctx.openChat(item) },
          runtimeIcon(item.runtime, 15), text(name(item)), item.unread && mark())
        bind(entry, item, false)
        list.append(entry)
      }
    })
    const bar = el('div', { className: 'row utilities' }, utilities.map(([key, title, glyph]) => {
      const action = iconButton(title, glyph, () => ctx.navigate(key))
      action.classList.toggle('selected', ctx.page === key)
      return action
    }), iconButton('New browser tab', 'globe', () => window.open('about:blank', '_blank', 'noopener,noreferrer')))
    const top = nav.querySelector('.rail-body')?.scrollTop || 0
    nav.replaceChildren(header, list, bar)
    list.scrollTop = top
  }

  async function change(item, params) {
    if (item.kind) await call('artifacts.update', { artifactID: item.id, ...params })
    else await call('sessions.update', { sessionID: item.id, ...params })
    if (ctx.selected === item.id && (params.trashed || params.archived)) await ctx.openChat(null)
    await ctx.refresh()
  }

  async function move(item, projectID) {
    if (item.kind) return change(item, { projectID, removeFromProject: !projectID })
    const folder = ctx.projects.find(p => p.id === projectID)?.folders.find(f => f.current && f.machineID === item.machineID)
    if (projectID && !folder) throw Error('Link this chat’s device to the project first.')
    if (folder?.id === item.folderID) return
    const params = { sessionID: item.id, machineID: item.machineID, folderID: folder?.id, clone: false }
    try { await call('session.move', params, item.machineID) }
    catch (error) {
      if (error.code !== 'keepGoingNeeded') throw error
      if (!confirm('Move this running chat and continue in the new project?')) return
      await call('session.move', { ...params, keepGoing: true }, item.machineID)
    }
    await ctx.refresh()
  }
  function dropTarget(row, projectID) {
    row.ondragover = event => { if (drag) event.preventDefault() }
    row.ondrop = event => {
      if (!drag) return
      event.preventDefault()
      move(drag, projectID).catch(toast)
    }
  }
  function bind(row, item, inbox) {
    const session = !item.kind, removed = item.trashed || item.archived
    const pinned = inbox ? item.inboxPinOrder : item.pinOrder
    const trash = value => change(item, session ? { archived: value } : { trashed: value })
    row.title = item.preview || name(item)
    row.classList.toggle('running', ctx.running.has(item.id))
    if (!removed && item.runtime !== 'channels') {
      row.draggable = true
      row.ondragstart = () => { drag = item }
      row.ondragend = () => { drag = null }
    }
    row.oncontextmenu = event => {
      event.preventDefault()
      menu(row, removed ? [
        { label: 'Restore', action: () => trash(false) },
        { label: 'Delete permanently…', danger: true, action: async () => {
          if (!confirm('Permanently delete “' + name(item) + '” from every device?')) return
          if (session) await call('sessions.delete', { sessionID: item.id })
          else await call('artifacts.delete', { artifactID: item.id })
          if (ctx.selected === item.id) await ctx.openChat(null)
          await ctx.refresh()
        } }
      ] : [
        { label: pinned ? 'Unpin' : 'Pin', icon: 'pin', action: () => change(item, { [inbox ? 'inboxPinned' : 'pinned']: !pinned }) },
        { label: 'Rename', action: () => {
          const title = prompt('Rename', name(item))?.trim()
          if (title) return change(item, { title })
        } },
        ...(session ? [{ label: item.unread ? 'Mark as read' : 'Mark as unread', action: () => change(item, { read: item.unread }) }] : []),
        ...(inbox ? [{ label: item.settledOrder ? 'Un-settle' : 'Settle', action: () => settle(item) }] : []),
        ...(item.runtime === 'channels' ? [] : [
          { label: 'Move to…', action: () => pickProject(row, id => move(item, id)) },
          { label: 'Move to Trash', icon: 'trash-2', action: () => trash(true) }
        ])
      ])
    }
  }

  async function settle(item) {
    const next = inboxRows().find(s => s.id !== item.id && !s.settledOrder && !ctx.running.has(s.id))
    await change(item, { settled: !item.settledOrder, read: true })
    if (item.id === ctx.selected && !item.settledOrder) ctx.openChat(next ?? null)
  }
  function entry(item) {
    const inbox = page === 'inbox'
    const isNote = Boolean(item.kind)
    const open = () => isNote ? ctx.openArtifact(item) : ctx.openChat(item)
    const time = el('time', {}, shortDate(item.updatedAt ?? item.lastActivityAt))
    const wait = ctx.running.get(item.id)?.awaiting
    const channel = ctx.saved.chats.find(c => c.session.id === item.id)
    const title = channel ? ctx.saved.channels.find(c => c.id === channel.channelID)?.name : folders.get(item.folderID)?.name
    const pr = item.pullRequests?.at(-1)
    const row = el('button', { className: 'content-row' + selected(item.id), onclick: open },
      isNote ? el('div', { className: 'row' }, el('b', { className: 'truncate' }, name(item)), time)
        : el('small', { className: 'row' }, text((title || 'No project') + (pr ? '  #' + pr.number : '')),
          inbox && el('span', { className: 'settle', onclick: e => { e.stopPropagation(); return settle(item) } },
            icon('check', 12), item.settledOrder ? 'Un-settle' : 'Settle'), time),
      isNote ? el('small', { className: 'truncate' }, item.preview || (item.kind === 'html' ? 'App' : 'Note'))
        : [el('b', { className: 'row' }, text(name(item)), item.unread && mark()),
          el('small', { className: 'row' }, text(device(item.machineID) || 'Offline'),
            wait && el('span', { className: 'working' }, wait === 'approval' ? 'Needs approval' : 'Needs input'),
            runtimeIcon(item.runtime, 13))])
    bind(row, item, inbox)
    return row
  }

  function content() {
    const inbox = page === 'inbox', trash = page === 'trash', channels = page === 'channels'
    const project = ctx.projects.find(p => p.id === ctx.projectID)
    const title = inbox ? 'Inbox' : channels ? 'Channels' : trash ? 'Trash' : project?.name ?? 'All projects'
    const group = inbox ? 'Chats' : mode
    const noun = group.toLowerCase().slice(0, -1)
    const source = inbox ? inboxRows() : group === 'Chats' ? ctx.sessions.filter(s => s.runtime !== 'channels' && s.archived === trash)
      : ctx.artifacts.filter(a => a.kind === (group === 'Notes' ? 'note' : 'html') && a.trashed === trash)
    const rows = source.filter(item => inbox || trash || !project || projectOf(item) === project.id)
    const header = el('div', { className: 'rail-top' })
    const single = compact.matches || ctx.layout !== 'split'
    if (single) header.append(iconButton('Back', 'arrow-left', () => { showing = false; draw() }))
    const heading = el(project && page === 'project' ? 'button' : 'div', { className: 'rail-title' }, text(title),
      !channels && el('small', {}, rows.length + ' ' + noun + (rows.length === 1 ? '' : 's')))
    if (project && page === 'project') {
      heading.onclick = () => devices(ctx, project)
      heading.title = 'Devices'
      heading.append(el('small', { className: 'truncate' }, project.folders.filter(f => f.current).map(f => device(f.machineID)).join(', ')))
    }
    header.append(heading)
    if (!trash && !channels) header.append(iconButton('New ' + noun, modes[group], inbox ? newChat : () =>
      group === 'Chats' ? ctx.openChat(null, ctx.projectID) : ctx.create(mode === 'Notes' ? 'note' : 'html', ctx.projectID)))
    if (!channels && group === 'Chats') header.append(iconButton('Filter', 'list-filter', e => menu(e.currentTarget,
      ['All', 'Unread', 'Read'].map(label => ({ label, checked: filter === label, action: () => { filter = label; draw() } })))))
    if (single) header.append(collapse())
    if (channels) {
      heading.oncontextmenu = event => { event.preventDefault(); menu(heading, channelsMenuItems(ctx)) }
      if (channelList) {
        contents.firstElementChild.replaceWith(header)
        channelList.update?.()
        return
      }
      const panel = el('div', { className: 'page' })
      contents.replaceChildren(header, panel)
      channelList = mountChannels(panel, ctx) ?? {}
      return
    }
    const controls = el('div', { className: 'rail-controls' })
    if (!inbox) controls.append(el('div', { className: 'rail-switch' }, Object.keys(modes).map(label =>
      el('button', { 'aria-pressed': mode === label, onclick: () => { mode = label; query = ''; draw() } }, label))))
    const search = el('input', { type: 'search', placeholder: 'Search ' + noun + 's', value: query,
      oninput: () => { query = search.value; renderRows() } })
    controls.append(el('label', { className: 'rail-search' }, icon('search', 14), search))
    const list = el('div', { className: 'rail-body' })
    function renderRows() {
      list.replaceChildren()
      const filtered = rows.filter(item => (group !== 'Chats' || filter === 'All' || item.unread === (filter === 'Unread')) &&
        [name(item), item.preview, device(item.machineID)].join(' ').toLowerCase().includes(query.toLowerCase()))
      const pin = s => inbox ? s.inboxPinOrder : s.pinOrder
      const pinned = filtered.filter(pin).sort((a, b) => pin(a) - pin(b))
      const rest = filtered.filter(item => !pin(item))
      if (!filtered.length) list.append(blank(query ? 'No results' : 'No ' + noun + 's'))
      if (pinned.length) {
        section(list, 'Pinned', () => list.append(...pinned.map(entry)))
        list.append(el('hr'))
      }
      if (!inbox) list.append(...rest.map(entry))
      else {
        list.append(...rest.filter(s => !s.settledOrder && !ctx.running.has(s.id)).map(entry))
        const working = rest.filter(s => ctx.running.has(s.id))
        const settled = rest.filter(s => s.settledOrder && !ctx.running.has(s.id)).sort((a, b) => b.settledOrder.localeCompare(a.settledOrder))
        if (working.length) section(list, 'Working', () => list.append(...working.map(entry)))
        if (settled.length) section(list, 'Settled', () => list.append(...settled.map(entry)))
      }
    }
    renderRows()
    const old = contents.querySelector('input')
    const focus = old && document.activeElement === old
    const top = contents.querySelector('.rail-body')?.scrollTop || 0
    contents.replaceChildren(header, controls, list)
    if (focus) { search.focus(); search.setSelectionRange(old.selectionStart, old.selectionEnd) }
    list.scrollTop = top
  }

  function draw() {
    folders.clear()
    for (const p of ctx.projects) for (const f of p.folders) folders.set(f.id, p)
    const layout = compact.matches ? 'single' : ctx.layout
    workspace.dataset.layout = layout
    nav.hidden = hidden || (layout === 'single' && showing)
    contents.hidden = hidden || (layout !== 'split' && !showing)
    reopen.hidden = !hidden
    if (page !== 'channels' || contents.hidden) {
      channelList?.destroy?.()
      channelList = null
    }
    if (!nav.hidden) navigation()
    if (!contents.hidden) content()
  }
  return {
    draw,
    opened() { if (small.matches) hidden = true; draw() },
    toggle() { hidden = !hidden; draw() }
  }
}
