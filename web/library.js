import {call} from './client.js'
import {el, button, icon, iconButton, dialog, menu, toast} from './ui.js'
import {attachmentBlob, download, saveFile} from './files.js'
import {runtimeNames} from './runtimes.js'
import {webURL} from './library-note.js'

export {mountArtifact} from './library-editor.js'

const agentName = runtime => runtime === 'channels' ? 'Channels' : runtimeNames[runtime] || runtime
const pageSize = 25

function sizeLabel(bytes) {
  const index = Math.min(3, Math.floor(Math.log10(Math.max(1, bytes)) / 3))
  return (bytes / 1000 ** index).toLocaleString(undefined, {maximumFractionDigits: 1}) +
    ' ' + ['bytes', 'KB', 'MB', 'GB'][index]
}

async function preview(file) {
  const blob = await attachmentBlob(file)
  let content, src
  if (blob.type.startsWith('image/')) {
    src = URL.createObjectURL(blob)
    content = el('img', {src, alt: file.name})
  } else if (/^(text\/|application\/(json|xml|javascript))/.test(file.mimeType)) {
    content = el('pre', {}, await blob.slice(0, 1 << 20).text(), blob.size > 1 << 20 ? '\n…' : '')
  } else {
    content = el('p', {className: 'muted'}, file.mimeType, ' · ', sizeLabel(blob.size))
  }
  const modal = dialog(file.name, el('div', {className: 'library-preview'}, content,
    button('Download', () => saveFile(file.name, blob))))
  if (src) modal.addEventListener('close', () => URL.revokeObjectURL(src))
}

function itemRow(item, places, ctx) {
  const url = webURL(item.url), file = item.attachment
  const session = ctx.sessions.find(s => s.id === item.sessionID)
    || ctx.saved?.chats.find(c => c.session.id === item.sessionID)?.session
  const where = item.channel ? 'Channels' : places.get(item.projectID || '') || 'No project'
  const open = async () => {
    if (file) await preview(file)
    else if (url) window.open(url.href, '_blank', 'noopener,noreferrer')
  }
  const heading = button(item.title || url?.hostname || file?.name, open)
  heading.disabled = !url && !file
  if (url) heading.classList.add('library-link')
  const description = el('div', {className: 'library-description'}, heading,
    el('div', {}, file ? sizeLabel(file.size) : url?.hostname.replace(/^www\./, '')),
    el('div', {}, [item.fromPerson ? 'Sent by me' : 'Sent to me', agentName(item.runtime), where].join(' · ')),
    el('div', {}, item.sessionTitle, ' · ', new Date(item.sentAt).toLocaleString()))
  const actions = el('div', {className: 'row library-actions'},
    url && button('Open', open),
    file && button('Preview', open),
    file && button('Download', () => download(file)),
    session && button('Show in conversation', () => ctx.openChat(session)))
  return el('article', {className: 'library-row row'},
    icon(url ? 'external-link' : 'file-text', 20), description, actions)
}

function filter(label, options) {
  return el('select', {'aria-label': label}, options.map(([value, title]) => new Option(title, value)))
}

export function mountLibrary(root, ctx) {
  let page = 0, generation = 0, timer, closed = false
  function multiple(label, plural, choices = []) {
    const selected = new Set()
    const names = new Map(choices)
    const control = button(label, () => menu(control, [
      {label, checked: !selected.size, action: () => { clear(); reset() }},
      null,
      ...Array.from(names, ([value, name]) => ({
        label: name, checked: selected.has(value), action() {
          if (selected.has(value)) selected.delete(value)
          else selected.add(value)
          draw()
          reset()
        }
      }))
    ]))
    function draw() {
      const title = selected.size > 1 ? selected.size + ' ' + plural
        : names.get(selected.values().next().value) || label
      control.replaceChildren(el('span', {className: 'truncate'}, title), icon('chevron-down', 12))
      control.value = selected.size ? title : ''
    }
    function clear() { selected.clear(); draw() }
    draw()
    return {
      control, clear,
      values: () => Array.from(selected),
      options(choices) {
        // A choice is still removable when the last item in it disappears.
        for (const value of names.keys()) if (!selected.has(value)) names.delete(value)
        for (const [value, title] of choices) names.set(value, title)
        draw()
      }
    }
  }
  const sort = filter('Order', [['new', 'Newest first'], ['old', 'Oldest first']])
  const sender = filter('Sender', [['', 'All senders'], ['me', 'Sent by me'], ['agents', 'Sent to me']])
  const project = multiple('All projects', 'places')
  const agent = multiple('All agents', 'agent types')
  const type = multiple('All types', 'types', [['link', 'Links'], ['image', 'Images'], ['file', 'Files']])
  const time = filter('Time span', [['', 'All time'], ['1', 'Today'], ['7', 'Last 7 days'],
    ['30', 'Last 30 days'], ['90', 'Last 90 days']])
  const search = el('input', {type: 'search', placeholder: 'Search Library', 'aria-label': 'Search Library'})
  const filters = [sender, project.control, agent.control, type.control, time]
  const clear = button('Clear filters', () => {
    for (const control of [sender, time, search]) control.value = ''
    for (const filter of [project, agent, type]) filter.clear()
    reset()
  })
  clear.hidden = true
  const count = el('span', {className: 'muted'})
  const results = el('div', {className: 'library-results scroll'})
  root.classList.add('library-page')
  root.append(el('header', {},
    el('div', {className: 'row'}, icon('library-big', 18), el('h1', {}, 'Library'),
      el('span', {className: 'spacer'}), sort),
    el('label', {className: 'row library-search'}, icon('search'), search),
    el('div', {className: 'row library-filters'}, filters),
    el('div', {className: 'row library-count'}, count, el('span', {className: 'spacer'}), clear)),
    results)

  function request() {
    const query = {offset: page * pageSize, limit: pageSize, oldestFirst: sort.value === 'old', search: search.value}
    if (sender.value) query.fromPerson = sender.value === 'me'
    if (project.control.value) query.places = project.values().map(value => JSON.parse(value))
    if (agent.control.value) query.runtimes = agent.values()
    if (type.control.value) query.kinds = type.values()
    if (time.value) {
      const start = new Date()
      start.setDate(start.getDate() + 1 - Number(time.value))
      query.since = start.setHours(0, 0, 0, 0)
    }
    return query
  }

  function pager(more) {
    const back = iconButton('Previous page', 'arrow-left', () => changePage(page - 1))
    back.disabled = !page
    const next = iconButton('Next page', 'arrow-right', () => changePage(page + 1))
    next.disabled = !more
    return el('div', {className: 'row library-pager'},
      page > 0 && iconButton('First page', 'chevrons-left', () => changePage(0)),
      back, 'Page ' + (page + 1), next)
  }

  async function load(token) {
    const params = request()
    const {items, more, projects, places, runtimes} = await call('library.items', params)
    if (closed || token !== generation) return
    const names = new Map(projects.map(p => [p.id, p.name]))
    names.set('', 'No project')
    agent.options(runtimes.map(id => [id, agentName(id)]))
    project.options(places.map(p => [JSON.stringify(p), names.get(p.projectID) || 'Channels']))
    count.textContent = (page || more) && items.length
      ? 'Items ' + (params.offset + 1) + '–' + (params.offset + items.length)
      : items.length + (items.length === 1 ? ' item' : ' items')
    results.replaceChildren(...items.map(item => itemRow(item, names, ctx)))
    if (!items.length) {
      results.append(el('div', {className: 'library-empty'}, icon('library-big', 32),
        el('strong', {}, places.length ? 'No matching items' : 'Nothing in your Library yet'),
        el('span', {}, places.length ? 'Change the filters or search to find an item.'
          : 'Links, images and files you and your agents send each other will appear here.')))
    }
    if (page || more) results.append(pager(more))
  }

  function refresh(delay = 150) {
    const token = ++generation
    clearTimeout(timer)
    timer = setTimeout(() => load(token).catch(error => {
      if (!closed && token === generation) toast(error)
    }), delay)
  }
  function changePage(next) {
    page = next
    results.scrollTop = 0
    refresh(0)
  }
  function reset() {
    clear.hidden = ![...filters, search].some(control => control.value)
    page = results.scrollTop = 0
    refresh()
  }
  for (const control of [sort, ...filters, search]) control.oninput = reset
  refresh(0)
  return {
    update(read) {
      if (!read || ['*', 'session_items', 'sessions', 'projects', 'folders', 'channel_chats'].some(t => read.has(t))) refresh()
    },
    destroy() { closed = true; clearTimeout(timer) }
  }
}
