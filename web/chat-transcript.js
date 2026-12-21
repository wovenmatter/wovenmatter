import { el, icon, iconButton, button, toast } from './ui.js'
import { call } from './client.js'
import { duration, harnessLabel, messageRow, runtimeMark } from './messages.js'
import { Transcript } from './chat-state.js'

// Which turns the reader opened, by session and turn: they stay open while
// the chat draws again, pages back, reconnects or is opened later in this tab.
const openTurns = new Set()

let previews = 0

// The transcript as the Mac draws it: each of the person's messages, then the
// agent's turn under the harness and model it ran with, its work folded under
// "Working for 12s" or "Done after 12s" (its thoughts, tool calls and the
// notes it wrote on the way), and its reply, the turn's last words, below.
// Rows that did not change keep their nodes, so selected text, open details
// and visual reply frames survive the tokens that stream in.
export function chatTranscript(ctx, sessionID, overlay, reuse) {
  const earlier = button('Load earlier messages', loadEarlier)
  earlier.hidden = true
  const empty = el('div', { className: 'chat-empty' })
  const messages = el('div', { className: 'chat-rows' })
  const activity = el('div', { className: 'chat-activity', role: 'status' })
  const column = el('div', { className: 'chat-column' }, earlier, empty, messages, activity)
  const scroll = el('div', { className: 'chat-scroll', tabIndex: 0, 'aria-label': 'Conversation' }, column)
  const jump = iconButton('Latest reply', 'arrow-down', latest)
  jump.classList.add('chat-jump')
  jump.hidden = true
  overlay.prepend(jump)
  let rows = new Transcript(), machineID, frame, pending, ready = false
  let follows = true, cache = new Map(), turns = new Map(), running = false, runtime
  const clock = setInterval(tick, 1000)

  function latest() {
    scroll.scrollTop = scroll.scrollHeight
    follows = true
    jump.hidden = true
  }
  scroll.onscroll = () => {
    const distance = scroll.scrollHeight - scroll.scrollTop - scroll.clientHeight
    follows = distance < 3
    jump.hidden = distance <= 20
  }
  const resize = new ResizeObserver(() => {
    scroll.style.paddingBottom = (overlay.offsetHeight + 44) + 'px'
    if (follows) latest()
  })
  for (const target of [overlay, scroll, column]) resize.observe(target)

  async function loadEarlier() {
    const previous = rows
    earlier.disabled = true
    try {
      const page = await call('sessions.transcript', {
        sessionID, beforeSequence: rows.start, messages: 40
      }, machineID)
      if (rows !== previous || !scroll.isConnected) return
      const offset = scroll.scrollHeight - scroll.scrollTop
      rows.prepend(page)
      draw()
      scroll.scrollTop = scroll.scrollHeight - offset
    } catch (error) {
      toast(error)
    } finally {
      earlier.disabled = false
    }
  }

  // What the chat runs with now, for a turn that has not saved its own.
  function currentStamp(stamps) {
    const session = ctx.sessions.find(s => s.id === sessionID)
    const kind = session?.runtime ?? runtime
    if (!kind) return null
    const options = ctx.settings.find(s => s.key === 'runtimeOptions.' + kind)?.value
    const model = session?.runtime === kind ? session.model : undefined
    const thinking = session?.runtime === kind ? session.thinking : undefined
    const known = stamps.findLast(s => s.runtime === kind && s.model === model)
    const levels = options?.modelThinkingLevels?.[model] ?? options?.thinkingLevels
    return {
      runtime: kind, model,
      modelName: options?.models?.find(m => m.id === model)?.name ?? known?.modelName,
      thinking,
      thinkingName: levels?.find(l => l.id === thinking)?.name ?? (known?.thinking === thinking ? known?.thinkingName : undefined),
    }
  }

  function node(item, options) {
    const prior = cache.get(item.id)
    const made = prior?.item === item ? prior.node : messageRow({ ...item, sessionID }, ctx, machineID, reuse, options)
    return { item, node: made }
  }

  function draw() {
    cancelAnimationFrame(frame)
    frame = null
    earlier.hidden = rows.start <= 1
    empty.hidden = !ready || rows.rows.size > 0 || !!pending
    const items = rows.ordered()
    if (pending) items.push(pending)
    const units = group(items, running)
    const stamps = units.flatMap(u => u.turn ? [u.turn.ran].filter(Boolean) : [])
    const now = currentStamp(stamps)
    const next = new Map(), nextTurns = new Map(), top = []
    const keep = (item, options) => {
      const entry = node(item, options)
      next.set(item.id, entry)
      return entry.node
    }
    for (const unit of units) {
      if (!unit.turn) { top.push(keep(unit.item)); continue }
      const turn = unit.turn
      const view = turns.get(turn.key) ?? turnView(turn.key)
      nextTurns.set(turn.key, view)
      top.push(view.root)
      const open = openTurns.has(sessionID + ':' + turn.key)
      updateTurn(view, turn, open, turn.ran ?? now)
      if (open) place(view.work, turn.work.map(item => keep(item, { inline: true })))
      else {
        // Folded work keeps what it drew; it is drawn again when opened.
        for (const item of turn.work) { const prior = cache.get(item.id); if (prior) next.set(item.id, prior) }
      }
      place(view.body, turn.body.map(item => {
        const shown = keep(item)
        shown.classList.toggle('msg-reply', item === turn.reply)
        return shown
      }))
      place(view.failure, turn.failed ? [failureNode(view, turn.failed)] : [])
    }
    for (const [id, { node: shown }] of cache) if (next.get(id)?.node !== shown) shown.remove()
    for (const [key, view] of turns) if (nextTurns.get(key) !== view) view.root.remove()
    place(messages, top)
    cache = next
    turns = nextTurns
    if (follows) latest()
  }

  function turnView(key) {
    const label = el('div', { className: 'msg-turn-label' })
    const text = el('span', { className: 'msg-turn-text' })
    const head = el('button', { className: 'msg-turn-head', type: 'button' })
    const failure = el('div', { className: 'msg-turn-failure' })
    const work = el('div', { className: 'msg-turn-work' })
    const body = el('div', { className: 'msg-turn-body' })
    const view = { key, label, text, head, failure, work, body, root: el('div', { className: 'msg-turn' }, label, head, failure, work, body) }
    head.onclick = () => {
      if (!view.foldable) return
      const id = sessionID + ':' + key
      if (openTurns.has(id)) openTurns.delete(id)
      else openTurns.add(id)
      follows = false
      draw()
    }
    return view
  }

  function updateTurn(view, turn, open, stamp) {
    const labelKey = stamp ? JSON.stringify([stamp.runtime, stamp.model, stamp.modelName, stamp.thinking, stamp.thinkingName]) : ''
    if (view.labelKey !== labelKey) {
      view.labelKey = labelKey
      view.label.replaceChildren(...stamp ? [harnessLabel(stamp)] : [])
      view.label.hidden = !stamp
    }
    view.turn = turn
    view.foldable = turn.work.length > 0
    const headKey = JSON.stringify([turn.status, view.foldable, open])
    if (view.headKey !== headKey) {
      view.headKey = headKey
      view.head.disabled = !view.foldable
      view.head.classList.toggle('msg-open', open)
      view.head.classList.toggle('msg-danger', turn.status === 'failed')
      view.head.setAttribute('aria-expanded', String(open))
      if (view.foldable) view.head.title = open ? 'Hides this turn’s work' : 'Shows this turn’s thinking and tool calls'
      else view.head.removeAttribute('title')
      // Native replaceChildren writes null as text, unlike el().
      view.head.replaceChildren(...[
        turn.status === 'failed' && icon('circle-alert', 13),
        view.text,
        view.foldable && el('span', { className: 'msg-chevron' }, icon('chevron-down', 11))
      ].filter(Boolean))
      if (!view.foldable) view.head.removeAttribute('aria-expanded')
    }
    view.text.textContent = headline(turn)
    view.work.hidden = !open || !view.foldable
  }

  function failureNode(view, item) {
    if (view.failureItem !== item) {
      view.failureItem = item
      view.failureNode = el('div', { className: 'msg-failure-text' }, item.content.notice.text || 'The turn failed.')
    }
    return view.failureNode
  }

  function tick() {
    for (const view of turns.values()) {
      if (view.turn?.status === 'running') view.text.textContent = headline(view.turn)
    }
  }

  return {
    scroll,
    snapshot(page, inProgress, owner) {
      machineID = owner
      ready = true
      rows = new Transcript(page, inProgress)
      draw()
    },
    event(event) {
      rows.apply(event)
      if (event.type === 'itemFinished' && event.item.content.type === 'userMessage' &&
          event.item.content.text === pending?.content.text) pending = null
      frame ??= requestAnimationFrame(draw)
    },
    preview(text) {
      pending = text == null ? null
        : { id: 'preview:' + ++previews, createdAt: Date.now(), content: { type: 'userMessage', text } }
      if (pending) follows = true
      draw()
    },
    status(kind, name, title, message, isRunning) {
      if (!sessionID) ready = true
      runtime = kind
      if (running !== isRunning) {
        running = isRunning
        frame ??= requestAnimationFrame(draw)
      }
      empty.hidden = !ready || rows.rows.size > 0 || !!pending
      if (!empty.hidden) empty.replaceChildren(runtimeMark(kind, 48), el('strong', {}, title || 'New Chat'),
        el('span', {}, 'Send a message to ' + name + ' to start this chat.'))
      activity.textContent = message
      activity.classList.toggle('running', isRunning && !message)
    },
    destroy() {
      resize.disconnect()
      cancelAnimationFrame(frame)
      clearInterval(clock)
    }
  }
}

// Put `nodes` in `parent` in order, moving only what is out of place (a moved
// frame reloads), and take out what no longer belongs there.
function place(parent, nodes) {
  let cursor = parent.firstChild
  for (const shown of nodes) {
    if (shown === cursor) cursor = cursor.nextSibling
    else parent.insertBefore(shown, cursor)
  }
  while (cursor) {
    const after = cursor.nextSibling
    cursor.remove()
    cursor = after
  }
}

function headline(turn) {
  if (turn.status === 'running') return 'Working for ' + duration(Math.max(0, (Date.now() - turn.startedAt) / 1000))
  const seconds = turn.endedAt != null && turn.startedAt != null ? (turn.endedAt - turn.startedAt) / 1000 : null
  const took = seconds == null || seconds < 1 ? null : duration(seconds)
  if (turn.status === 'failed') return took ? 'Error after ' + took : 'Error'
  if (turn.status === 'stopped') return took ? 'Stopped after ' + took : 'Stopped'
  return 'Done after ' + (took ?? 'a moment')
}

const dividers = new Set(['harnessSwitched', 'modelChanged'])

// The person's messages and the dividers stand alone; everything between a
// message and the end of its turn is that turn's. The turn's last words are its
// reply; earlier words are notes kept with its work. A visual reply, the
// latest plan and notices show outside the fold.
export function group(items, running) {
  const units = []
  let turn = null, asked = null
  const begin = item => {
    turn = {
      key: 'turn:' + (asked ?? item).id, startedAt: (asked ?? item).createdAt ?? item.firstAt,
      flow: [], ended: null, failed: null, interrupted: false, lastAt: null,
    }
    asked = null
    units.push({ turn })
    return turn
  }
  const seen = (t, item) => {
    const at = item.lastAt ?? item.createdAt
    if (at != null && (t.lastAt == null || at > t.lastAt)) t.lastAt = at
  }
  for (const item of items) {
    const content = item.content
    if (content?.type === 'userMessage') {
      units.push({ item })
      turn = null
      asked = item
      continue
    }
    const notice = content?.type === 'notice' ? content.notice : null
    if (notice && dividers.has(notice.kind)) { units.push({ item }); continue }
    if (notice?.kind === 'turnEnded') {
      const ended = turn ?? (asked ? begin(item) : null)
      if (ended) ended.ended = item
      turn = null
      continue
    }
    const current = turn ?? begin(item)
    seen(current, item)
    if (notice?.kind === 'failure') { current.failed = item; continue }
    if (notice?.kind === 'interrupted') current.interrupted = true
    current.flow.push(item)
  }
  if (running && asked) begin(asked)
  const last = units.findLast(u => u.turn)?.turn
  for (const unit of units) {
    const t = unit.turn
    if (!t) continue
    const words = t.flow.filter(i => i.content?.type === 'assistantMessage')
    const plans = t.flow.filter(i => i.content?.type === 'toolCall' && i.content.call.kind === 'plan' && i.content.call.plan?.length)
    t.reply = words.at(-1) ?? null
    const plan = plans.at(-1)
    const outside = item => item === t.reply || item === plan || ['visualReply', 'notice'].includes(item.content?.type)
    t.work = t.flow.filter(item => !outside(item) && drawsWork(item))
    t.body = t.flow.filter(item => outside(item) && item !== t.reply)
    if (t.reply) t.body.push(t.reply)
    const stopped = t.ended?.content.notice.text === 'stopped' || t.interrupted
    t.status = running && t === last && !t.ended ? 'running' : t.failed ? 'failed' : stopped ? 'stopped' : 'done'
    t.endedAt = t.ended?.createdAt ?? t.lastAt
    t.ran = t.ended?.content.notice.ran ?? null
    if (t.startedAt == null) t.startedAt = t.lastAt ?? Date.now()
  }
  return units
}

// A row the open work draws: not an empty thought, nor a visual reply's call
// that worked, whose page shows as its own item.
function drawsWork(item) {
  if (!item.content) return item.steps > 0
  if (item.content.type !== 'toolCall') return true
  const call = item.content.call
  if (call.kind === 'visualReply' && !call.failed) return false
  if (call.kind === 'thinking' && !call.output?.trim() && !call.title && item.sequence !== undefined) return false
  return true
}
