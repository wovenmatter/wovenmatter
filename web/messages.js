// One transcript row per item, drawn as the Mac app draws it: the person's
// messages in a bubble, replies as Markdown, tool calls and thoughts as work
// rows that open to their details, a finished turn's folded work as one row
// that fetches its calls when opened, notices as quiet lines or dividers,
// and visual replies in a sandboxed frame. Never innerHTML: every value is
// text or a DOM property.
import { el, icon, toast, dialog, runtimeIcon } from './ui.js'
import { runtimes, runtimeNames } from './runtimes.js'
import { call } from './client.js'
import { sandbox } from './sandbox.js'
import { attachmentBlob, download } from './files.js'

// What a row opened, and what it fetched whole, outlive the row: the chat
// draws a row again as its item changes.
const opened = new Set()
const fetched = new Map()
const pictures = new Map()
const pages = new Map()

function remember(map, key, value, evicted) {
  map.delete(key)
  map.set(key, value)
  if (map.size > 300) {
    const oldest = map.keys().next().value
    evicted?.(map.get(oldest))
    map.delete(oldest)
  }
  return value
}

// `options.inline`: a finished turn's folded work, drawn inside its open
// turn, fetches and shows its calls without a header of its own.
export function messageRow(item, ctx, machineID, onReuse, options = {}) {
  const sessionID = item.sessionID ?? ctx?.sessionID ?? ctx?.session?.id
  const live = item.sequence === undefined && !item.sequences
  const content = item.content
  if (!content) return item.sequences ? workBlockRow(item, sessionID, machineID, options.inline) : nothing()
  switch (content.type) {
    case 'userMessage': return userRow(item, machineID, onReuse)
    case 'assistantMessage': return assistantRow(item, machineID, live)
    case 'toolCall': return toolRow(item, sessionID, machineID, live)
    case 'notice': return noticeRow(content.notice, sessionID, machineID)
    case 'visualReply': return visualRow(content.visualReply, machineID)
    default: return nothing()
  }
}

function nothing() {
  return el('div', { className: 'msg-row msg-none', hidden: true })
}

// MARK: Messages

function userRow(item, machineID, onReuse) {
  const { text = '', attachments = [] } = item.content
  const shown = item.author?.source === 'goal' ? 'Continuing toward the goal.' : text
  const body = shown ? el('div', { className: 'msg-user-text' }, shown) : null
  const bubble = el('div', { className: 'msg-bubble' }, body, attachmentsNode(attachments, machineID))
  if (body) collapseLong(body, bubble)
  return el('div', { className: 'msg-row msg-user' },
    authorHeader(item.author),
    bubble,
    item.createdAt === undefined ? null : actions(shown, item.createdAt,
      onReuse && shown ? smallButton('Reuse message', 'rotate-ccw', () => onReuse(text)) : null))
}

// A long message shows six lines until opened, when that hides three more.
function collapseLong(body, bubble) {
  body.classList.add('msg-clamped')
  const observer = new ResizeObserver(() => {
    if (!body.clientWidth) return
    observer.disconnect()
    const line = parseFloat(getComputedStyle(body).lineHeight) || 23
    if (body.scrollHeight - body.clientHeight < 3 * line - 1) {
      body.classList.remove('msg-clamped')
      return
    }
    const toggle = el('button', {
      className: 'msg-show-more', type: 'button',
      onclick: () => {
        const clamped = body.classList.toggle('msg-clamped')
        toggle.textContent = clamped ? 'Show full message' : 'Show less'
      },
    }, 'Show full message')
    bubble.append(toggle)
  })
  observer.observe(body)
}

function assistantRow(item, machineID, live) {
  const { text = '', attachments = [] } = item.content
  return el('div', { className: 'msg-row msg-assistant' + (live ? ' msg-live' : '') },
    authorHeader(item.author),
    text.trim() ? markdown(text) : null,
    attachments.length ? el('div', { className: 'msg-handed' }, attachmentsNode(attachments, machineID)) : null,
    live || item.createdAt === undefined ? null : actions(text, item.createdAt))
}

function authorHeader(author) {
  if (!author?.name) return null
  return el('div', { className: 'msg-author' },
    author.sessionID ? icon('bot', 12) : null, el('span', {}, author.name))
}

// Copy and the time, shown while the row is hovered or focused.
function actions(text, createdAt, ...extra) {
  const date = new Date(createdAt)
  return el('div', { className: 'msg-actions' },
    ...extra,
    text ? copyButton(() => text, 'Copy message') : null,
    el('span', { className: 'msg-time', title: date.toLocaleString(undefined, { dateStyle: 'full', timeStyle: 'medium' }) },
      eventTime(date)))
}

function eventTime(date) {
  const now = new Date()
  const time = date.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })
  if (date.toDateString() === now.toDateString()) return time
  const days = (now - date) / 86400000
  if (days < 6 && days > 0) return date.toLocaleDateString(undefined, { weekday: 'short' }) + ' ' + time
  const sameYear = date.getFullYear() === now.getFullYear()
  return date.toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: sameYear ? undefined : 'numeric' })
}

function smallButton(label, iconName, onclick, className = '') {
  return el('button', {
    className: 'msg-icon-button ' + className, type: 'button', title: label, 'aria-label': label,
    onclick: event => {
      event.stopPropagation()
      Promise.resolve().then(onclick).catch(toast)
    },
  }, icon(iconName, 13))
}

function copyButton(text, label) {
  const button = smallButton(label, 'copy', async () => {
    await copyText(text())
    button.replaceChildren(icon('check', 13))
    button.setAttribute('aria-label', 'Copied')
    setTimeout(() => {
      button.replaceChildren(icon('copy', 13))
      button.setAttribute('aria-label', label)
    }, 1500)
  })
  return button
}

async function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text)
  // A tailnet address over plain HTTP has no clipboard API.
  const area = el('textarea', { value: text, readOnly: true, style: { position: 'fixed', opacity: '0' } })
  document.body.append(area)
  area.select()
  const copied = document.execCommand('copy')
  area.remove()
  if (!copied) throw new Error('Could not copy.')
}

// MARK: Attachments

function attachmentsNode(attachments, machineID) {
  if (!attachments?.length) return null
  const images = attachments.filter(a => pictureTypes.test(a.mimeType ?? '') && a.size <= 32 << 20)
  const files = attachments.filter(a => !images.includes(a))
  return el('div', { className: 'msg-attachments' },
    images.length ? el('div', { className: 'msg-images' }, images.map(a => imageThumb(a, images.length, machineID))) : null,
    files.length ? el('div', { className: 'msg-files' }, files.map(a => fileChip(a, machineID))) : null)
}

// The picture types files.js gives a typed blob; any other file only downloads.
const pictureTypes = /^image\/(png|jpeg|gif|avif|webp|bmp)$/i

function fileChip(attachment, machineID) {
  return el('button', {
    className: 'msg-file', type: 'button', title: 'Download ' + attachment.name,
    'aria-label': 'Download ' + attachment.name,
    onclick: () => Promise.resolve(download(attachment, machineID)).catch(toast),
  },
  icon('file-text', 12),
  el('span', { className: 'msg-file-text' },
    el('span', { className: 'msg-file-name' }, attachment.name),
    el('span', { className: 'msg-file-size' }, byteCount(attachment.size))))
}

function imageThumb(attachment, count, machineID) {
  const image = el('img', { alt: attachment.name, draggable: false })
  const frame = el('button', {
    className: 'msg-image' + (count === 1 ? ' msg-image-single' : ''), type: 'button',
    title: attachment.name, 'aria-label': 'Open ' + attachment.name,
    onclick: () => openImage(attachment, image.src, machineID),
  }, image)
  pictureURL(attachment, machineID).then(url => { image.src = url }, () => {
    frame.replaceWith(fileChip(attachment, machineID))
  })
  return frame
}

function openImage(attachment, src, machineID) {
  if (!src) return
  dialog(attachment.name, el('div', { className: 'msg-image-viewer' },
    el('img', { src, alt: attachment.name }),
    el('div', { className: 'row' }, el('span', { className: 'muted' }, byteCount(attachment.size)), el('span', { className: 'spacer' }),
      el('button', { type: 'button', onclick: () => Promise.resolve(download(attachment, machineID)).catch(toast) },
        icon('arrow-down', 14), 'Download'))))
}

function byteCount(bytes = 0) {
  if (bytes < 1000) return bytes + ' bytes'
  const units = ['KB', 'MB', 'GB', 'TB']
  let value = bytes, unit = -1
  while (value >= 1000 && unit < units.length - 1) { value /= 1000; unit++ }
  return (value < 10 ? value.toFixed(1) : Math.round(value)) + ' ' + units[unit]
}

function pictureURL(attachment, machineID) {
  const key = attachment.digest + '@' + (machineID ?? '')
  let made = pictures.get(key)
  if (!made) {
    made = attachmentBlob(attachment, machineID).then(blob => {
      if (!pictureTypes.test(blob.type)) throw new Error('Not a picture.')
      return URL.createObjectURL(blob)
    })
    made.catch(() => pictures.delete(key))
    remember(pictures, key, made, old => old.then(URL.revokeObjectURL, () => {}))
  }
  return made
}

// A visual reply's HTML, read as text: it is parsed only inside the sandbox.
function pageHTML(reply, machineID) {
  const key = reply.digest + '@' + (machineID ?? '')
  let loading = pages.get(key)
  if (!loading) {
    loading = attachmentBlob({ digest: reply.digest, mimeType: 'text/html', size: reply.size }, machineID).then(blob => blob.text())
    loading.catch(() => pages.delete(key))
    remember(pages, key, loading)
  }
  return loading
}

// MARK: Notices

function noticeRow(notice, sessionID, machineID) {
  switch (notice.kind) {
    case 'turnEnded': return nothing()
    case 'harnessSwitched':
      return divider('Context handoff', notice.handoff?.failed ? 'danger' : '', notice.text,
        el('span', { className: 'msg-change' }, stamp(notice.from), notice.from ? '→' : null, stamp(notice.to)))
    case 'modelChanged':
      return divider(notice.from && notice.to ? describe(notice.from) + ' → ' + describe(notice.to) : notice.text, '', notice.text)
    case 'failure':
      return el('div', { className: 'msg-row msg-failure' },
        el('div', { className: 'msg-failure-head' }, icon('circle-alert', 13), 'Error'),
        notice.text ? el('div', { className: 'msg-failure-text' }, notice.text) : null)
  }
  const prs = notice.pullRequests ?? []
  return el('div', { className: 'msg-row msg-notice' },
    icon(prs.length ? 'git-pull-request' : 'circle-alert', 12),
    el('span', { className: 'msg-notice-text' }, notice.text),
    prs.map(pr => link(pr.url, '#' + (pr.url.split('/').pop() || pr.id))),
    notice.kind === 'nativeSessionGone' && sessionID
      ? el('button', {
        className: 'msg-text-button', type: 'button',
        onclick: event => {
          const button = event.currentTarget
          button.disabled = true
          call('session.continue', { sessionID }, machineID).catch(error => {
            button.disabled = false
            toast(error)
          })
        },
      }, 'Continue')
      : null)
}

function divider(label, tone, title, detail) {
  return el('div', { className: 'msg-row msg-divider' + (tone ? ' msg-' + tone : ''), title: title ?? '' },
    el('span', { className: 'msg-rule' }),
    el('span', { className: 'msg-divider-label' }, el('span', { className: 'msg-divider-name' }, label), detail),
    el('span', { className: 'msg-rule' }))
}

function stamp(runtime) {
  if (!runtime) return null
  return el('span', { className: 'msg-stamp' }, knownRuntime(runtime.runtime) ? runtimeIcon(runtime.runtime, 11) : null,
    modelName(runtime) ?? runtimeName(runtime.runtime))
}

function describe(stamp) {
  const parts = [modelName(stamp), stamp.thinkingName || stamp.thinking].filter(Boolean)
  return parts.length ? parts.join(' ') : 'Default'
}

function modelName(stamp) {
  return stamp.modelName || stamp.model || null
}

export function runtimeName(kind) {
  return runtimeNames[kind] ?? { channels: 'Channels', piCLI: 'Pi' }[kind] ?? kind
}

const knownRuntime = kind => kind === 'channels' || runtimes.some(([key]) => key === kind)

export function runtimeMark(kind, size = 48) {
  return knownRuntime(kind) ? runtimeIcon(kind, size)
    : el('span', { className: 'msg-runtime-circle', 'aria-hidden': 'true' }, icon('terminal', 22))
}

// "[logo] Model thinking", titled "Harness · Model", as each turn starts.
export function harnessLabel(stamp) {
  const model = modelName(stamp) || runtimeName(stamp.runtime)
  const thinking = stamp.thinkingName || stamp.thinking
  const text = thinking ? model + ' ' + thinking : model
  return el('span', { className: 'msg-harness', title: runtimeName(stamp.runtime) + ' · ' + model },
    knownRuntime(stamp.runtime) ? runtimeIcon(stamp.runtime, 11) : null, el('span', {}, text))
}

// MARK: Visual replies

const frames = new Set()
addEventListener('message', event => {
  for (const frame of frames) {
    if (!frame.isConnected && frame.dataset.shown) { frames.delete(frame); continue }
    if (event.source !== frame.contentWindow) continue
    const height = typeof event.data === 'object' && event.data ? Number(event.data.height) : NaN
    if (height > 0) frame.style.height = Math.min(20000, Math.max(80, Math.ceil(height))) + 'px'
  }
})

function visualRow(reply, machineID) {
  const title = reply.title?.trim() || 'Visual reply'
  const box = el('div', { className: 'msg-visual-frame', style: { height: Math.max(80, reply.height || 200) + 'px' } })
  const row = el('div', { className: 'msg-row msg-visual', style: reply.width ? { maxWidth: reply.width + 'px' } : {} },
    reply.opensWithTitle || !reply.title?.trim() ? null : el('div', { className: 'msg-visual-title' }, title),
    box)
  let html = null
  const load = () => {
    box.replaceChildren(el('div', { className: 'msg-visual-status' }, 'Loading visual reply…'))
    pageHTML(reply, machineID).then(text => {
      html = text
      const frame = show(html, reply.height)
      box.style.height = ''
      box.replaceChildren(frame, el('div', { className: 'msg-visual-controls' },
        smallButton('Expand visual reply', 'maximize-2', () => {
          const big = show(html)
          big.classList.add('msg-visual-expanded')
          dialog(title, big).classList.add('msg-visual-dialog')
        })))
    }, error => {
      box.replaceChildren(el('div', { className: 'msg-visual-status' },
        el('span', {}, error?.message || 'The visual reply could not load.'),
        el('button', { className: 'msg-text-button', type: 'button', onclick: load }, 'Retry')))
    })
  }
  load()
  return row
}

function show(html, height) {
  const frame = sandbox(html)
  frame.classList.add('msg-visual-page')
  if (height) frame.style.height = Math.max(80, height) + 'px'
  frame.dataset.shown = '1'
  frames.add(frame)
  return frame
}

// MARK: Work

// A finished turn's work, folded: it fetches its range whole when opened.
function workBlockRow(block, sessionID, machineID, inline = false) {
  if (!block.steps) return nothing()
  const key = 'block:' + block.id
  const seconds = Math.max(0, (block.lastAt - block.firstAt) / 1000)
  const label = 'Worked for ' + (seconds < 1 ? 'a moment' : duration(seconds))
  const details = el('div', { className: inline ? 'msg-work msg-work-inline' : 'msg-work' })
  const row = el('div', { className: 'msg-row msg-block' + (inline ? ' msg-block-inline' : '') })
  const [first, last] = block.sequences
  const fill = () => {
    const known = fetched.get(key)
    if (known) return details.replaceChildren(...known.map(item => toolRow(item, sessionID, machineID, false)))
    details.replaceChildren(el('div', { className: 'msg-work-status' }, 'Loading…'))
    itemsBetween(sessionID, first, last, machineID).then(items => {
      const calls = ordered(items.filter(item => item.content?.type === 'toolCall'))
      remember(fetched, key, calls)
      for (const item of calls) remember(fetched, 'item:' + item.id, item)
      fill()
    }, error => {
      details.replaceChildren(el('div', { className: 'msg-work-status msg-danger' },
        el('span', {}, error?.message || 'Could not load this work.'),
        el('button', { className: 'msg-text-button', type: 'button', onclick: fill }, 'Retry')))
    })
  }
  if (inline) {
    fill()
    row.append(details)
    return row
  }
  row.append(disclosure(key, el('span', { className: 'msg-block-label', title: block.steps + (block.steps === 1 ? ' step' : ' steps') }, label),
    details, fill, 'msg-block-head'))
  row.append(details)
  return row
}

async function itemsBetween(sessionID, first, last, machineID) {
  if (!sessionID) throw new Error('This chat is not known.')
  const items = []
  let after = first - 1
  while (after < last) {
    const page = await call('sessions.items', { sessionID, afterSequence: after, limit: last - after }, machineID)
    if (!page?.length) break
    items.push(...page.filter(item => item.sequence <= last))
    const next = page[page.length - 1].sequence
    if (next <= after) break
    after = next
  }
  return items
}

// The order calls started in (sessionItemOrder in WovenProtocol).
function ordered(items) {
  const placed = items.filter(i => i.content.call.start)
    .sort((a, b) => a.content.call.start.after - b.content.call.start.after || a.content.call.start.order - b.content.call.start.order)
  const out = []
  let next = 0
  for (const item of items) {
    if (item.content.call.start) continue
    while (next < placed.length && placed[next].content.call.start.after < item.sequence) out.push(placed[next++])
    out.push(item)
  }
  return out.concat(placed.slice(next))
}

export function duration(seconds) {
  if (seconds < 60) return Math.floor(seconds) + 's'
  const h = Math.floor(seconds / 3600), m = Math.floor(seconds % 3600 / 60), s = Math.floor(seconds % 60)
  return h ? h + 'h ' + m + 'm' : m + 'm' + (s ? ' ' + s + 's' : '')
}

// A row that opens to details built when first opened, and stays open when
// the chat draws it again.
function disclosure(key, label, details, build, className = '') {
  const chevron = el('span', { className: 'msg-chevron' }, icon('chevron-down', 11))
  const head = el('button', { className: 'msg-disclose ' + className, type: 'button' }, label, chevron)
  let built = false
  const set = open => {
    head.setAttribute('aria-expanded', String(open))
    head.classList.toggle('msg-open', open)
    details.hidden = !open
    if (open && !built) { built = true; build() }
  }
  head.onclick = () => {
    const open = !opened.has(key)
    if (open) opened.add(key)
    else opened.delete(key)
    set(open)
  }
  set(opened.has(key))
  return head
}

const kindIcons = {
  read: 'file-text', edit: 'file-pen-line', delete: 'trash-2', move: 'arrow-left-right', search: 'search',
  execute: 'terminal', fetch: 'globe', thinking: 'brain', plan: 'list-filter', task: 'bot', compaction: 'sparkles',
  code: 'terminal', visualReply: 'panel-top', question: 'message-square',
}

function toolRow(item, sessionID, machineID, live) {
  const whole = fetched.get('item:' + item.id)
  const call = (whole ?? item).content.call
  const running = live && call.output == null && !call.failed
  if (call.kind === 'visualReply' && !call.failed) return nothing()
  if (call.kind === 'plan' && call.plan?.length) return planRow(call)
  if (call.kind === 'thinking') {
    const text = call.output?.trim() ?? ''
    if (!text && !call.title && !running) return nothing()
    if (running && text) {
      return el('div', { className: 'msg-row msg-tool msg-thinking msg-running' },
        el('div', { className: 'msg-tool-label' }, icon('brain', 12), el('span', {}, call.title || 'Thinking')),
        el('div', { className: 'msg-think-live' }, markdown(text, 'msg-reasoning')))
    }
  }
  const command = call.kind === 'execute' ? commandOf(call) : null
  const title = call.title || command || (call.kind === 'thinking' ? (running ? 'Thinking' : 'Thought') : humanize(call.name))
  const label = el('span', { className: 'msg-tool-label' },
    el('span', { className: 'msg-tool-icon' }, icon(call.failed ? 'triangle-alert' : kindIcons[call.kind] ?? 'plug', 12)),
    el('span', { className: 'msg-tool-title' + (command && !call.title ? ' msg-mono' : '') }, title))
  const className = 'msg-row msg-tool' + (call.failed ? ' msg-failed' : '') + (running ? ' msg-running' : '')
    + (call.kind === 'thinking' ? ' msg-thinking' : '')
  const hasDetails = call.abridged || call.input?.trim() || call.output?.trim() || call.calls?.length || call.questions?.length
  if (!hasDetails) return el('div', { className }, label)
  const details = el('div', { className: 'msg-tool-details' })
  const key = 'call:' + item.id
  const build = () => {
    const known = fetched.get('item:' + item.id)
    const current = (known ?? item).content.call
    if (!current.abridged) return details.replaceChildren(...callDetails(current, title))
    details.replaceChildren(el('div', { className: 'msg-work-status' }, 'Loading…'))
    wholeItem(item, sessionID, machineID).then(found => {
      remember(fetched, 'item:' + item.id, found)
      details.replaceChildren(...callDetails(found.content.call, title))
    }, error => {
      details.replaceChildren(el('div', { className: 'msg-work-status msg-danger' },
        el('span', {}, error?.message || 'Could not load this call.'),
        el('button', { className: 'msg-text-button', type: 'button', onclick: build }, 'Retry')))
    })
  }
  return el('div', { className }, disclosure(key, label, details, build), details)
}

async function wholeItem(item, sessionID, machineID) {
  if (!sessionID) throw new Error('This chat is not known.')
  const items = await call('sessions.items', { sessionID, afterSequence: 0, ids: [item.id] }, machineID)
  const found = items?.find(i => i.id === item.id)
  if (!found) throw new Error('This call is no longer saved.')
  return found
}

function callDetails(call, title) {
  const parts = []
  const output = call.output?.trim()
  if (title.length > 80) parts.push(el('div', { className: 'msg-detail-title' }, title))
  switch (call.kind) {
    case 'thinking':
    case 'task':
    case 'compaction':
      if (call.kind === 'task') pushInput(parts, call)
      if (output) parts.push(markdown(call.output, call.kind === 'thinking' ? 'msg-reasoning' : 'msg-lane'))
      return parts
    case 'question':
      parts.push(el('div', { className: 'msg-questions' }, (call.questions ?? []).map(q => el('div', { className: 'msg-question' },
        el('div', { className: 'msg-question-title' }, q.title || q.text),
        q.title ? el('div', { className: 'msg-question-text' }, q.text) : null,
        q.answer?.length ? el('div', { className: 'msg-question-answer' }, q.answer.join(', '))
          : el('div', { className: 'msg-question-text' }, q.answer ? 'Not answered' : 'Waiting for an answer')))))
      if (call.failed && output) parts.push(pre(call.output, 'msg-danger'))
      return parts
    case 'code':
      if (call.input?.trim()) parts.push(section('Script', pre(call.input)))
      if (call.calls?.length) {
        parts.push(section('Tool calls', el('div', { className: 'msg-code-calls' }, call.calls.map(c => el('div', {
          className: 'msg-code-call' + (c.failed ? ' msg-danger' : ''),
        }, c.name ? el('span', { className: 'msg-mono' }, c.name) : null,
        el('span', { className: 'msg-code-input' }, c.name ? c.input : c.title ?? ''),
        c.failed && c.output ? el('div', { className: 'msg-code-error' }, c.output) : null)))))
      }
      if (output) parts.push(section(call.failed ? 'Error' : 'Output', pre(call.output, call.failed ? 'msg-danger' : '')))
      return parts
  }
  pushInput(parts, call)
  if (output) parts.push(section(call.failed ? 'Error' : 'Output', pre(call.output, call.failed ? 'msg-danger' : '')))
  return parts
}

function pushInput(parts, call) {
  const input = call.input?.trim()
  if (!input) return
  const command = call.kind === 'execute' ? commandOf(call) : null
  if (command) return parts.push(pre('$ ' + command))
  let text = input
  try { text = JSON.stringify(JSON.parse(input), null, 2) } catch { /* plain text */ }
  parts.push(section('Input', pre(text)))
}

function section(name, body) {
  return el('div', { className: 'msg-section' }, el('div', { className: 'msg-section-name' }, name), body)
}

function pre(text, className = '') {
  const limit = 20000
  const shown = text.length > limit ? text.slice(0, limit) + '\n…' : text
  return el('pre', { className: 'msg-pre ' + className }, shown)
}

function commandOf(call) {
  try {
    const value = JSON.parse(call.input)
    const command = value.command ?? value.cmd
    return Array.isArray(command) ? command.join(' ') : typeof command === 'string' ? command : null
  } catch {
    return null
  }
}

function humanize(name = '') {
  const plain = name.replace(/^mcp__[^_]+__/, '').replace(/[_-]+/g, ' ').replace(/([a-z])([A-Z])/g, '$1 $2').trim()
  return plain ? plain[0].toUpperCase() + plain.slice(1) : 'Tool call'
}

function planRow(call) {
  return el('div', { className: 'msg-row msg-plan' },
    el('div', { className: 'msg-tool-label' }, el('span', { className: 'msg-tool-icon' }, icon('list-filter', 12)),
      el('span', { className: 'msg-tool-title' }, call.title || 'Plan')),
    el('ul', { className: 'msg-plan-list' }, call.plan.map(entry => el('li', { className: 'msg-plan-' + entry.status },
      entry.status === 'completed' ? icon('check', 12) : el('span', { className: 'msg-plan-dot' }),
      el('span', {}, entry.text)))))
}

// MARK: Markdown

export function markdown(text, className = '') {
  return el('div', { className: 'msg-md ' + className }, blocks(text.replace(/\r\n?/g, '\n').split('\n')))
}

const fenceRe = /^ {0,3}(`{3,}|~{3,})\s*([^\s`]*)/
const headingRe = /^ {0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$/
const ruleRe = /^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$/
const quoteRe = /^ {0,3}> ?/
const listRe = /^( {0,3})([-*+]|\d{1,9}[.)])([ \t]+|$)(.*)$/
const tableRuleRe = /^ {0,3}\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$/

function startsBlock(line, next) {
  return fenceRe.test(line) || headingRe.test(line) || ruleRe.test(line) || quoteRe.test(line)
    || (listRe.test(line) && listRe.exec(line)[4].trim() !== '')
    || (line.includes('|') && next !== undefined && tableRuleRe.test(next) && next.includes('-'))
}

function blocks(lines) {
  const out = []
  let i = 0
  while (i < lines.length) {
    const line = lines[i]
    let m
    if (!line.trim()) { i++; continue }
    if ((m = fenceRe.exec(line))) {
      const close = new RegExp('^ {0,3}' + (m[1][0] === '`' ? '`' : '~') + '{' + m[1].length + ',}\\s*$')
      const indent = line.match(/^ */)[0].length
      const body = []
      i++
      while (i < lines.length && !close.test(lines[i])) body.push(lines[i++].replace(new RegExp('^ {0,' + indent + '}'), ''))
      i++
      out.push(codeBlock(body.join('\n'), m[2]))
      continue
    }
    if (ruleRe.test(line)) { out.push(el('hr')); i++; continue }
    if ((m = headingRe.exec(line))) {
      out.push(el('h' + m[1].length, {}, inline(m[2] ?? '')))
      i++
      continue
    }
    if (quoteRe.test(line)) {
      const quoted = []
      while (i < lines.length && (quoteRe.test(lines[i]) || (lines[i].trim() && quoted.length && !startsBlock(lines[i], lines[i + 1])))) {
        quoted.push(lines[i++].replace(quoteRe, ''))
      }
      out.push(el('blockquote', {}, blocks(quoted)))
      continue
    }
    if ((m = listRe.exec(line))) {
      const [node, next] = list(lines, i)
      out.push(node)
      i = next
      continue
    }
    if (line.includes('|') && i + 1 < lines.length && tableRuleRe.test(lines[i + 1]) && lines[i + 1].includes('-')) {
      const [node, next] = table(lines, i)
      out.push(node)
      i = next
      continue
    }
    const para = [line]
    i++
    while (i < lines.length && lines[i].trim() && !startsBlock(lines[i], lines[i + 1])) para.push(lines[i++])
    out.push(el('p', {}, inline(para.map(l => l.replace(/^\s+/, '')).join('\n'))))
  }
  return out
}

function list(lines, i) {
  const first = listRe.exec(lines[i])
  const ordered = /\d/.test(first[2])
  const items = []
  let loose = false
  while (i < lines.length) {
    const m = listRe.exec(lines[i])
    if (!m || /\d/.test(m[2]) !== ordered) break
    const indent = m[1].length + m[2].length + Math.min(Math.max(m[3].length, 1), 4)
    const body = [m[4]]
    i++
    while (i < lines.length) {
      const line = lines[i]
      if (!line.trim()) { body.push(''); i++; continue }
      const lead = line.match(/^ */)[0].length
      if (lead >= indent || (lead >= 2 && lead > m[1].length)) {
        body.push(line.slice(Math.min(lead, indent)))
        i++
        continue
      }
      if (body[body.length - 1] !== '' && !listRe.test(line) && !startsBlock(line, lines[i + 1])) {
        body.push(line.trim())
        i++
        continue
      }
      break
    }
    let blanks = 0
    while (body.length > 1 && body[body.length - 1] === '') { body.pop(); blanks++ }
    if (blanks && i < lines.length && listRe.test(lines[i])) loose = true
    if (body.some((l, n) => l === '' && body[n + 1] && !listRe.test(body[n + 1]))) loose = true
    items.push({ body, number: parseInt(m[2], 10) })
  }
  const node = el(ordered ? 'ol' : 'ul', { className: loose ? 'msg-loose' : '' }, items.map(({ body }) => {
    const task = /^\[([ xX])\]\s+/.exec(body[0])
    if (task) body[0] = body[0].slice(task[0].length)
    return el('li', { className: task ? 'msg-task' : '' },
      task ? el('input', { type: 'checkbox', checked: task[1] !== ' ', disabled: true, 'aria-label': task[1] !== ' ' ? 'Done' : 'Not done' }) : null,
      blocks(body))
  }))
  if (ordered && items[0].number !== 1) node.start = items[0].number
  return [node, i]
}

function cells(line) {
  const out = []
  let cell = '', code = false
  const text = line.trim().replace(/^\|/, '')
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (c === '\\' && text[i + 1] === '|') { cell += '|'; i++; continue }
    if (c === '`') code = !code
    if (c === '|' && !code) { out.push(cell.trim()); cell = ''; continue }
    cell += c
  }
  if (cell.trim() || !text.endsWith('|')) out.push(cell.trim())
  return out
}

function table(lines, i) {
  const head = cells(lines[i])
  const aligns = cells(lines[i + 1]).map(c => c.startsWith(':') && c.endsWith(':') ? 'center' : c.endsWith(':') ? 'right' : '')
  i += 2
  const rows = []
  while (i < lines.length && lines[i].trim() && lines[i].includes('|')) rows.push(cells(lines[i++]))
  const cell = (tag, text, n) => el(tag, { style: aligns[n] ? { textAlign: aligns[n] } : {} }, inline(text ?? ''))
  return [el('div', { className: 'msg-table' }, el('table', {},
    el('thead', {}, el('tr', {}, head.map((text, n) => cell('th', text, n)))),
    el('tbody', {}, rows.map(row => el('tr', {}, head.map((_, n) => cell('td', row[n], n))))))), i]
}

function codeBlock(code, language) {
  return el('div', { className: 'msg-codeblock' },
    el('div', { className: 'msg-code-head' },
      el('span', { className: 'msg-code-lang' }, language || ''),
      copyButton(() => code, 'Copy code')),
    el('pre', {}, el('code', {}, code)))
}

const safeURL = /^(https?:|mailto:)/i

function link(href, children) {
  if (!safeURL.test(href)) return el('span', { className: 'msg-local-link', title: href }, children)
  return el('a', { href, target: '_blank', rel: 'noopener noreferrer', title: href }, children)
}

function inline(text) {
  const out = []
  let buffer = ''
  const flush = () => { if (buffer) { out.push(buffer); buffer = '' } }
  let i = 0
  while (i < text.length) {
    const c = text[i]
    const rest = text.slice(i)
    let m
    if (c === '\\' && /[!-/:-@[-`{-~]/.test(text[i + 1] ?? '')) { buffer += text[i + 1]; i += 2; continue }
    if (c === '\n') {
      const hard = /( {2,}|\\)$/.test(buffer)
      buffer = buffer.replace(/[ \\]+$/, '')
      if (hard) { flush(); out.push(el('br')) } else buffer += ' '
      i++
      continue
    }
    if (c === '`' && (m = /^(`+)(?!`)([\s\S]*?[^`])\1(?!`)/.exec(rest))) {
      flush()
      const code = m[2].replace(/\n/g, ' ')
      out.push(el('code', {}, /^ .* $/.test(code) && code.trim() ? code.slice(1, -1) : code))
      i += m[0].length
      continue
    }
    if ((c === '[' || (c === '!' && text[i + 1] === '['))
      && (m = /^!?\[((?:\\.|`[^`]*`|[^\]\\])*)\]\(\s*<?([^\s<>()]*(?:\([^\s()]*\)[^\s<>()]*)*)>?(?:\s+["'(]([^"')]*)["')])?\s*\)/.exec(rest))) {
      flush()
      const label = c === '!' ? (m[1] || m[2]) : m[1]
      out.push(link(m[2], c === '!' ? label : inline(label)))
      i += m[0].length
      continue
    }
    if (c === '<' && (m = /^<((?:https?:\/\/|mailto:)[^\s<>]+)>/i.exec(rest))) {
      flush()
      out.push(link(m[1], m[1].replace(/^mailto:/i, '')))
      i += m[0].length
      continue
    }
    if ((c === 'h' || c === 'H') && !/[\w/]$/.test(buffer) && (m = /^https?:\/\/[^\s<>]*[^\s<>.,:;"'!?*_~)\]]/i.exec(rest))) {
      let url = m[0]
      while (url.endsWith(')') && (url.match(/\(/g) ?? []).length < (url.match(/\)/g) ?? []).length) url = url.slice(0, -1)
      flush()
      out.push(link(url, url))
      i += url.length
      continue
    }
    if (c === '~' && (m = /^~~(?=\S)([\s\S]*?\S)~~/.exec(rest))) {
      flush()
      out.push(el('del', {}, inline(m[1])))
      i += m[0].length
      continue
    }
    if (c === '*' || c === '_') {
      const before = text[i - 1] ?? ' '
      const word = c === '_' && /[\p{L}\p{N}]/u.test(before)
      const q = c === '*' ? '\\*' : '_'
      const strong = new RegExp('^' + q + q + '(?=\\S)([\\s\\S]*?\\S)' + q + q + '(?!' + q + ')' + (c === '_' ? '(?![\\p{L}\\p{N}])' : ''), 'u')
      const em = new RegExp('^' + q + '(?=[^\\s' + q + '])([\\s\\S]*?[^\\s' + q + '])' + q + '(?!' + q + ')' + (c === '_' ? '(?![\\p{L}\\p{N}])' : ''), 'u')
      if (!word && (m = strong.exec(rest))) {
        flush()
        out.push(el('strong', {}, inline(m[1])))
        i += m[0].length
        continue
      }
      if (!word && (m = em.exec(rest))) {
        flush()
        out.push(el('em', {}, inline(m[1])))
        i += m[0].length
        continue
      }
    }
    buffer += c
    i++
  }
  flush()
  return out
}
