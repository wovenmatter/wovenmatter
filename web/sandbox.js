import {call} from './client.js'

function frame(payload, port) {
  const view = document.createElement('iframe')
  view.title = port ? 'App' : 'Visual reply'
  view.setAttribute('sandbox', 'allow-scripts')
  view.referrerPolicy = 'no-referrer'
  // Transfer one private port only to the initial, bundled sandbox document.
  // A navigation inside the frame must never receive a second copy.
  view.addEventListener('load', () => {
    view.contentWindow.postMessage(payload, '*', port ? [port] : [])
  }, {once: true})
  view.src = '/sandbox.html'
  return view
}

export function sandbox(html) {
  return frame({html})
}

function snapshot(entries) {
  const values = Object.create(null), versions = Object.create(null)
  for (const [key, entry] of Object.entries(entries ?? {})) {
    versions[key] = entry.version
    if (Object.hasOwn(entry, 'value')) values[key] = entry.value
  }
  return {values, versions}
}

// Use the same form keys, tombstones, retries and subscriptions as the Mac.
// The only action available through the port is editing this document's state.
export async function appSandbox(artifactID, doc, data, onFailure) {
  const script = await fetch('/artifact-state.js')
  if (!script.ok) throw Error('Unable to load App input support.')
  const bootstrap = await script.text()
  const config = {token: crypto.randomUUID(), editable: true, state: snapshot(doc.artifactState)}
  const {port1, port2} = new MessageChannel()
  const element = frame({html: doc.html, config, data, bootstrap}, port2)
  const latest = new Map(), failed = new Set()
  let pending = 0, tail = Promise.resolve()

  async function save({requestID, previousRequestID, edit}) {
    const prior = latest.get(edit.key)
    try {
      // Fast typing posts several changes before the first reply. Only chain
      // versions when this write is based on the one immediately before it.
      if (previousRequestID) {
        if (!prior || prior.id !== previousRequestID) throw Error('Retry saving this input.')
        edit.expectedVersion = prior.version || null
      }
      const result = await call('artifacts.appState', {artifactID, edits: [edit]})
      latest.set(edit.key, {id: requestID, version: result.version})
      port1.postMessage({requestID, state: result.snapshot})
      failed.delete(edit.key)
      if (!failed.size) onFailure(null)
    } catch (error) {
      let state
      latest.delete(edit.key)
      if (error.code === 'conflict') {
        const current = await call('artifacts.read', {artifactID}).catch(() => null)
        if (current) state = snapshot(JSON.parse(current.body).artifactState)
      }
      port1.postMessage({requestID, error: error.message, state})
      failed.add(edit.key)
      onFailure(error)
    } finally {
      pending--
    }
  }

  port1.onmessage = ({data}) => {
    if (!element.isConnected || typeof data !== 'string' || data.length > 80 * 1024) return
    let request
    try { request = JSON.parse(data) } catch { return }
    if (request?.token !== config.token || typeof request.requestID !== 'string' || request.requestID.length > 64) return
    const key = request.edit?.key
    if (request.tooLarge || typeof key !== 'string' || !/^(app|form):./.test(key) || key.length > 1024 || pending >= 512) {
      const error = Error(request.tooLarge ? 'This input is too large to save.' : 'Unable to save this input. Retry the change.')
      port1.postMessage({requestID: request.requestID, error: error.message})
      if (typeof key === 'string' && key.length <= 1024 && failed.size < 512) failed.add(key)
      onFailure(error)
      return
    }
    pending++
    tail = tail.then(() => save(request))
  }
  return {
    element,
    update(entries, data, dataChanged = false) {
      port1.postMessage({state: snapshot(entries), data, dataChanged})
    },
    retry() { port1.postMessage({retry: true}) },
    get unsaved() { return pending > 0 || failed.size > 0 },
    async flush() {
      while (pending) await tail
      if (failed.size) throw Error('Retry saving this App’s inputs before leaving.')
    },
    close() { port1.close() }
  }
}
