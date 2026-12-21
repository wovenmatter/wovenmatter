import {call} from './client.js'

// Keep arbitrary files download-only. In particular, never create an HTML or SVG
// blob URL on the workspace origin, even for an attachment labelled as an image.
const images = /^image\/(png|jpeg|gif|avif|webp|bmp)$/i

export async function attachmentBlob({digest, mimeType, size}, machineID) {
  if (!Number.isSafeInteger(size) || size < 0) throw Error('Invalid attachment size.')
  const parts = []
  let offset = 0
  do {
    const chunk = await call('content.fetch', {digest, offset, length: 4 << 20}, machineID)
    const bytes = Uint8Array.fromBase64 ? Uint8Array.fromBase64(chunk.data)
      : Uint8Array.from(atob(chunk.data), c => c.charCodeAt(0))
    if (chunk.size !== size || offset + bytes.length > size || (!bytes.length && offset < size)) {
      throw Error('The file is incomplete.')
    }
    parts.push(bytes)
    offset += bytes.length
  } while (offset < size)
  return new Blob(parts, {type: images.test(mimeType) ? mimeType : 'application/octet-stream'})
}

export function saveFile(name, blob) {
  const a = document.createElement('a')
  a.href = URL.createObjectURL(blob)
  a.download = name || 'Download'
  a.click()
  setTimeout(() => URL.revokeObjectURL(a.href), 30000)
}

export async function download(attachment, machineID) {
  saveFile(attachment.name, await attachmentBlob(attachment, machineID))
}
