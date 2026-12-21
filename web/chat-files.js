import { call } from './client.js'
import { noteText } from './library-note.js'
import { button, dialog, el } from './ui.js'

export async function upload(file, machineID) {
  // PutContent is a single base64 JSON message. Leave room in the 64 MiB
  // protocol limit for the envelope and request id.
  if (file.size > (48 << 20) - 1024) throw new Error(file.name + ' must be smaller than 48 MiB.')
  const data = await new Promise((resolve, reject) => {
    const reader = new FileReader()
    reader.onerror = () => reject(reader.error)
    reader.onload = () => resolve(reader.result.split(',')[1])
    reader.readAsDataURL(file)
  })
  const ref = await call('content.put', { data }, machineID)
  return { ...ref, name: file.name, mimeType: file.type || 'application/octet-stream' }
}

// Match the native attachment export. References become snapshots when sent.
async function exportReference({ note, item }) {
  const basename = item.title.replace(/[/\\]/g, '-')
  if (note) {
    const { body } = await call('artifacts.read', { artifactID: item.id })
    return new File([noteText(JSON.parse(body))], basename + '.txt', { type: 'text/plain' })
  }
  const sections = ['Woven session ' + item.id, '# ' + item.title]
  let afterSequence = 0
  for (;;) {
    const page = await call('sessions.items', { sessionID: item.id, afterSequence, limit: 200 })
    if (!page.length) break
    afterSequence = page.at(-1).sequence
    for (const { createdAt, content } of page) {
      if (!['userMessage', 'assistantMessage'].includes(content.type)) continue
      const role = content.type === 'userMessage' ? 'User' : 'Assistant'
      sections.push('## ' + role + ' · ' + new Date(createdAt).toISOString(), content.text)
      for (const file of content.attachments ?? []) {
        sections.push('Attachment: ' + file.name + ' (' + file.mimeType + ', ' + file.size + ' bytes)')
      }
    }
  }
  return new File([sections.join('\n\n')], basename + '.md', { type: 'text/markdown' })
}

export async function uploadAll(files, machineID) {
  const attachments = []
  for (const source of files) {
    const file = source instanceof File ? source : await exportReference(source)
    attachments.push(await upload(file, machineID))
  }
  return attachments
}

export function chooseReference(ctx, note, add) {
  const items = note ? ctx.artifacts.filter(a => a.kind === 'note' && !a.trashed)
    : ctx.sessions.filter(s => !s.archived && s.runtime !== 'channels')
  const input = el('input', { type: 'search', placeholder: note ? 'Search notes' : 'Search conversations' })
  const rows = el('div', { className: 'chat-reference-list' })
  const picker = dialog(note ? 'Attach note' : 'Attach conversation', el('div', {}, input, rows))
  function search() {
    const query = input.value.toLowerCase()
    rows.replaceChildren(...items.filter(item => item.title.toLowerCase().includes(query)).map(item =>
      button(item.title || 'Untitled', () => {
        picker.close()
        add([{ name: item.title || 'Untitled', note, item }])
      }, note ? 'file-text' : 'message-square')))
    if (!rows.childElementCount) rows.append(el('p', { className: 'muted' }, note ? 'No notes found' : 'No conversations found'))
  }
  input.oninput = search
  search()
  input.focus()
}
