// Each connection belongs to one machine. A dropped request is never replayed,
// since its write may have succeeded before we lost the reply.
const connections = new Map()
let localID, launchKey
let disconnected

export function start(onDisconnect) {
  disconnected = onDisconnect
  const fragment = location.hash.slice(1)
  history.replaceState(null, '', '/')
  if (fragment) sessionStorage.setItem('launch', fragment)
  launchKey = sessionStorage.getItem('launch')
  if (!launchKey) throw Error('Open the link printed by the Woven Matter web command.')
}

export function connect(machineID) {
  const peer = machineID && machineID !== localID ? machineID : ''
  if (!connections.has(peer)) connections.set(peer, new Connection(peer))
  return connections.get(peer).ready
}

function failure(error) {
  return Object.assign(new Error(error.message), { code: error.code, machineID: error.machineID })
}

class Connection {
  requests = new Map()
  sequence = 0

  constructor(peer) {
    const path = '/socket' + (peer ? '/' + encodeURIComponent(peer) : '')
    const ws = this.ws = new WebSocket('ws://' + location.host + path)
    this.ready = new Promise((resolve, reject) => {
      const timer = setTimeout(() => ws.close(), 15000)
      ws.onopen = () => ws.send(launchKey)
      ws.onmessage = ({ data }) => {
        const message = JSON.parse(data)
        if (!this.hello) {
          if (message.reply?.id === 'hello' && message.reply.error) {
            this.refused = failure(message.reply.error)
          }
          if (message.hello?.role !== 'server' || peer && message.hello.machine.id !== peer) {
            ws.close()
            return
          }
          clearTimeout(timer)
          this.hello = message.hello
          if (!peer) localID = this.hello.machine.id
          resolve(this)
        } else this.receive(message)
      }
      ws.onclose = () => {
        clearTimeout(timer)
        connections.delete(peer)
        const error = this.refused || Error(peer && !this.hello
          ? 'Could not reach this device. Check that it is online and has the browser update.'
          : 'Lost connection to Woven Matter.')
        reject(error)
        if (this.hello && !peer) disconnected()
        for (const entry of this.requests.values()) {
          if (entry.active) entry.onEnd?.(error)
          else entry.reject(error)
        }
        this.requests.clear()
      }
    })
  }

  receive({ reply, event, end }) {
    if (!reply && !event && !end) return
    const id = reply?.id ?? (event ?? end).subscription
    const entry = this.requests.get(id)
    if (!entry) return
    if (event) return entry.onEvent?.(event.data)
    if (end || reply.error || !entry.onEvent) this.requests.delete(id)
    if (end) return entry.onEnd?.(end.error ? failure(end.error) : Error('Subscription ended.'))
    if (reply.error) return entry.reject(failure(reply.error))
    if (!entry.onEvent) return entry.resolve(reply.result)
    entry.active = true
    entry.resolve({
      result: reply.result,
      close: () => {
        if (this.requests.delete(id)) this.request('unsubscribe', { subscription: id }).catch(() => {})
      }
    })
  }

  request(method, params, onEvent, onEnd) {
    return new Promise((resolve, reject) => {
      if (this.ws.readyState !== WebSocket.OPEN) throw Error('Disconnected from Woven Matter.')
      const id = String(++this.sequence)
      const frame = JSON.stringify({ request: { id, method, params } })
      this.ws.send(frame)
      this.requests.set(id, { resolve, reject, onEvent, onEnd })
    })
  }

  close() { this.ws.close() }
}

export async function call(method, params = {}, machineID) {
  return (await connect(machineID)).request(method, params)
}

export async function subscribe(method, params, onEvent, machineID, onEnd) {
  return (await connect(machineID)).request(method, params, onEvent, onEnd)
}
