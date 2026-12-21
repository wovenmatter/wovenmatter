// Keep completed rows stable while a reply streams. A page carries work blocks
// in place of older calls. Their ranges are hydrated only when opened.
export class Transcript {
  constructor(page = { start: 1, items: [], work: [] }, inProgress = []) {
    this.start = page.start
    this.rows = new Map([...page.work, ...page.items, ...inProgress].map(item => [item.id, item]))
  }

  prepend(page) {
    for (const item of [...page.work, ...page.items]) {
      if (!this.rows.has(item.id)) this.rows.set(item.id, item)
    }
    this.start = page.start
  }

  apply(event) {
    const { itemID, item, delta, call } = event
    const live = this.rows.get(itemID)
    switch (event.type) {
      case 'itemStarted':
      case 'itemFinished':
        this.rows.set(item.id, item)
        break
      case 'itemDropped':
        this.rows.delete(itemID)
        break
      case 'text':
        if (live) this.rows.set(itemID, { ...live, content: { ...live.content, text: live.content.text + delta } })
        break
      case 'toolActivity':
      case 'toolOutput':
        if (live) {
          const previous = live.content.call
          const update = call ? { ...call, output: call.output ?? previous.output }
            : { ...previous, output: (previous.output ?? '') + delta }
          this.rows.set(itemID, { ...live, content: { type: 'toolCall', call: update } })
        }
        break
    }
  }

  ordered() {
    // Match sessionItemOrder in WovenProtocol. A tool may have finished
    // after the reply it ran beside, or may still be in progress.
    const start = row => row.start ?? row.content?.call?.start
    const position = row => start(row)?.after ?? row.sequence ?? Infinity
    const order = row => start(row)?.order ?? -1
    return Array.from(this.rows.values()).sort((a, b) => position(a) - position(b) || order(a) - order(b))
  }
}

export function draftChoices(runtime, machineID, settings, options, picked) {
  const global = settings['agentDefaults.' + runtime]
  const local = settings['agentDefaults.' + runtime + '.' + machineID]
  const last = settings['lastChoices.' + runtime] ?? {}
  const models = options?.models
  const machineSpecific = ['piDurable', 'openCode'].includes(runtime)
  const available = !models || (!machineSpecific && !models.length) || models.some(m => m.id === last.model)
  const model = picked.model ?? local?.model ?? global?.model ?? (available ? last.model : undefined)
  const permissions = options?.permissionModes
  const permission = !permissions?.length || permissions.some(p => p.id === last.permission) ? last.permission : undefined
  const levels = options?.modelThinkingLevels?.[model]
  let thinking = picked.thinking ?? local?.thinking ?? global?.thinking
  if (!thinking && available && model === last.model && (!levels || levels.some(t => t.id === last.thinking))) {
    thinking = last.thinking
  }
  if (runtime === 'openCode' && !model) thinking = undefined
  return {
    model: model ?? options?.model, thinking: thinking ?? (!model || model === options?.model ? options?.thinking : undefined),
    speed: picked.speed,
    permission: picked.permission ?? local?.permission ?? global?.permission ?? permission ?? options?.permission,
    tools: picked.tools ?? local?.tools ?? global?.tools ?? settings['tools.defaults'],
  }
}

// A subscription's first events can arrive before its reply is consumed.
// Always apply them to the matching snapshot, never to a previous chat.
export function follow(subscribe, method, params, machineID, snapshot, event, ended) {
  let closed = false, pending = [], subscription
  function end(error) {
    if (!closed) {
      closed = true
      ended(error)
    }
  }
  subscribe(method, params, data => {
    if (closed) return
    if (pending) pending.push(data)
    else event(data)
  }, machineID, end).then(stream => {
    subscription = stream
    if (closed) return stream.close()
    snapshot(stream.result)
    for (const data of pending) event(data)
    pending = null
  }).catch(end)
  return () => {
    closed = true
    subscription?.close()
  }
}
