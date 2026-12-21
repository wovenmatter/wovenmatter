import {call} from './client.js'
import {button, dialog, el, iconButton, menu, toast} from './ui.js'
import {saveFile} from './files.js'
import {noteEditor, noteText} from './library-note.js'
import {appSandbox} from './sandbox.js'
import {editLink, hasLinks, linkedData, refreshNote} from './library-data.js'

async function history(artifactID, restore) {
  const versions = await call('artifacts.versions', {artifactID})
  const preview = el('div', {className: 'note-version-preview'})
  let selected
  const apply = button('Restore version', async () => {
    if (!confirm('Restore this version? The current title and content will be saved in version history.')) return
    apply.disabled = true
    try {
      await restore(selected.id)
      modal.close()
    } finally { apply.disabled = false }
  }, null, 'primary')
  apply.disabled = true
  const options = versions.map(version => {
    const option = button(el('span', {}, version.title || 'Untitled',
      el('small', {}, new Date(version.savedAt).toLocaleString()), el('small', {}, version.reason)), async () => {
      selected = version
      for (const row of options) row.classList.toggle('selected', row === option)
      apply.disabled = true
      preview.replaceChildren()
      const {body} = await call('artifacts.version', {versionID: version.id})
      if (selected !== version) return
      const text = noteText(JSON.parse(body))
      preview.replaceChildren(el('strong', {}, version.title), el('pre', {}, text.slice(0, 65536)),
        text.length > 65536 ? 'Preview shortened. Restoring includes the complete retained document.' : '')
      apply.disabled = false
    })
    return option
  })
  const modal = dialog('Version history', el('div', {className: 'note-history'},
    el('div', {className: 'note-versions'}, options.length ? options : 'No retained versions.'), preview,
    el('div', {className: 'row'}, el('span', {className: 'spacer'}), apply)))
  options[0]?.click()
}

export function mountArtifact(root, ctx, artifact) {
  const artifactID = artifact.id, isApp = artifact.kind === 'html'
  const label = isApp ? 'App' : 'Note'
  const title = el('input', {className: 'note-title', 'aria-label': label + ' title',
    placeholder: 'Untitled ' + label, value: artifact.title, disabled: true,
    oninput: () => edit('title'),
    onkeydown(event) {
      if (event.key === 'Enter' && !event.isComposing) {
        event.preventDefault()
        title.blur()
        note?.editor.focus()
      }
    }})
  const panel = el('div', {className: 'note-panel'})
  const status = el('div', {className: 'note-status muted', role: 'status'})
  const count = button('', () => { characters = !characters; countText() })
  const format = button('Aa', () => { note.toolbar.hidden = !note.toolbar.hidden })
  format.title = 'Format note'
  format.setAttribute('aria-label', format.title)
  const undo = iconButton('Undo', 'arrow-left', () => note.command('undo'))
  const redo = iconButton('Redo', 'arrow-right', () => note.command('redo'))
  for (const action of [undo, redo]) action.onmousedown = event => event.preventDefault()
  const historyButton = iconButton('Version history', 'rotate-ccw', async () => {
    await flush()
    await history(artifactID, async versionID => {
      await flush()
      adopt(await call('artifacts.restore', {artifactID, versionID}))
      await ctx.refresh()
    })
  })
  const source = button('Code', async () => {
    await flush()
    // Pick up every acknowledged input before exposing the code for editing.
    const fresh = await call('artifacts.read', {artifactID})
    if (pending || saving || closed) return
    showCode = !showCode
    adopt(fresh, true)
  })
  const link = iconButton('Database Link', 'database', async () => {
    await flush()
    const token = revision
    await editLink(ctx, structuredClone(doc), updated => applyData(updated, token))
  })
  const refresh = iconButton('Refresh linked data', 'rotate-ccw', refreshData)
  refresh.hidden = true
  const more = button('•••', actions)
  more.title = label + ' actions'
  more.setAttribute('aria-label', more.title)
  const header = el('div', {className: 'row note-header'}, title,
    isApp ? source : [undo, redo], historyButton, link, refresh, !isApp && format, more)
  header.inert = true
  root.classList.add('note-page')
  root.append(header, panel, el('div', {className: 'row note-footer'}, status, !isApp && count))

  let current, doc, note, app, pending, saving, timer, closed = false
  let showCode = false, characters = false, generation = 0, revision = 0

  function countText() {
    if (isApp || !doc) return
    const text = noteText(doc)
    const amount = characters ? Array.from(text).length : (text.match(/\S+/g) || []).length
    const unit = characters ? 'character' : 'word'
    count.textContent = amount.toLocaleString() + ' ' + unit + (amount === 1 ? '' : 's')
    count.title = characters ? 'Click to show words' : 'Click to show characters'
  }

  function failure(error, retry) {
    status.replaceChildren(el('span', {className: 'danger'}, error.message), button('Retry', retry))
  }

  async function applyData(updated, token) {
    if (closed || revision !== token || app?.unsaved || saving || pending) {
      throw Error('The document changed. Refresh again to keep your edits.')
    }
    if (JSON.stringify(doc) === JSON.stringify(updated)) return
    // Keep the visible editor and the pending document together even if the
    // write fails, so subsequent edits and Retry operate on the same copy.
    adopt({artifact: current.artifact, body: JSON.stringify(updated)}, true)
    edit('body')
    await flush()
  }

  async function refreshData() {
    if (!doc || !hasLinks(doc) || pending || saving || closed) return
    const token = revision
    if (isApp) {
      const frame = app
      const result = await linkedData(doc.databaseLink)
      if (frame === app && !closed) app?.update(doc.artifactState, JSON.parse(result.json), true)
    } else {
      const copy = structuredClone(doc)
      await refreshNote(copy)
      await applyData(copy, token)
    }
  }

  async function openChat() {
    await flush()
    ctx.chatArtifact = current.artifact
    try { await ctx.openChat(null, current.artifact.projectID ?? null) }
    finally { delete ctx.chatArtifact }
  }

  async function renderApp(token) {
    source.textContent = showCode ? 'Preview' : 'Code'
    refresh.hidden = showCode || !doc.databaseLink
    panel.classList.add('app-panel')
    if (showCode) {
      const code = el('textarea', {className: 'note-source', value: doc.html, spellcheck: false,
        'aria-label': 'App HTML', oninput() { doc.html = code.value; edit('body') }})
      panel.replaceChildren(code)
      code.focus()
      return
    }
    if (!doc.html?.trim()) {
      panel.replaceChildren(el('div', {className: 'library-empty'},
        el('strong', {}, 'Ask an agent to build this'),
        el('span', {}, 'Describe the app in the chat. The agent you have open builds it here and can connect it to live data.'),
        button('Open chat', openChat)))
      return
    }
    panel.replaceChildren()
    const data = doc.databaseLink ? await linkedData(doc.databaseLink)
      .then(result => JSON.parse(result.json)).catch(error => { toast(error); return null }) : null
    if (closed || token !== generation) return
    const frame = await appSandbox(artifactID, doc, data, error => {
      if (closed || app !== frame) return
      if (error) failure(error, () => frame.retry())
      else if (!pending && !saving) status.replaceChildren()
    })
    if (closed || token !== generation) { frame.close(); return }
    app = frame
    panel.replaceChildren(frame.element)
  }

  function adopt(next, force = false) {
    if (closed) return
    const first = !current
    const unchanged = next.body === current?.body
    current = next
    revision++
    if (next.artifact.title !== title.value) title.value = next.artifact.title
    header.inert = false
    title.disabled = false
    if (unchanged && !force) return
    try {
      const previous = doc
      doc = JSON.parse(next.body)
      if (app && !force && doc.html === previous.html &&
          JSON.stringify(doc.databaseLink) === JSON.stringify(previous.databaseLink)) {
        app.update(doc.artifactState)
        return
      }
      app?.close()
      app = null
      const token = ++generation
      if (isApp) renderApp(token).catch(error => {
        if (!closed && generation === token) failure(error, () => adopt(current, true))
      })
      else {
        note = noteEditor(doc, () => edit('body'))
        panel.replaceChildren(note.toolbar, note.editor)
        refresh.hidden = !hasLinks(doc)
        countText()
        if (first && !refresh.hidden) refreshData().catch(toast)
      }
      if (first && !next.artifact.title) title.focus()
    } catch {
      title.disabled = true
      panel.replaceChildren(el('p', {className: 'muted'}, 'This document uses a format this browser cannot edit.'),
        el('pre', {}, next.body))
    }
  }

  function edit(field) {
    pending ||= {}
    pending[field] = true
    revision++
    if (field === 'body') countText()
    clearTimeout(timer)
    timer = setTimeout(() => flush().catch(() => {}), 400)
  }

  async function write() {
    while (pending) {
      const fields = pending
      const request = {artifactID, basedOn: current.artifact.stamp}
      if (fields.title) request.title = title.value
      if (fields.body) request.body = JSON.stringify(doc)
      pending = null
      status.textContent = 'Saving…'
      try {
        if (isApp && request.body) {
          // App inputs can also change on another device during a code edit.
          const fresh = await call('artifacts.read', {artifactID})
          const state = JSON.parse(fresh.body).artifactState
          request.body = JSON.stringify({...JSON.parse(request.body), artifactState: state})
        }
        const result = await call('artifacts.write', request)
        // The editor already holds the user's exact edits. Avoid resetting
        // selection or undo history in response to our own acknowledgements.
        if (request.body != null) current.body = request.body
        if (pending) current = result.document
        else adopt(result.document)
        status.replaceChildren()
        if (result.replacedUnseen) toast('Another edit was saved in Version history.')
      } catch (error) {
        pending = {...fields, ...pending}
        failure(error, flush)
        throw error
      }
    }
    ctx.refresh().catch(toast)
  }

  async function flush() {
    clearTimeout(timer)
    while (pending || saving) {
      if (!saving) saving = write().finally(() => { saving = null })
      await saving
    }
    await app?.flush()
  }

  async function update() {
    if (closed || !ctx.connected || pending || saving) return
    const latest = ctx.artifacts.find(a => a.id === artifactID)
    if (latest?.stamp && latest.stamp === current?.artifact.stamp) return
    const token = ++revision
    const next = await call('artifacts.read', {artifactID})
    if (!closed && token === revision && !pending && !saving) adopt(next)
  }

  async function modify(changes) {
    await flush()
    await call('artifacts.update', {artifactID, ...changes})
    await ctx.refresh()
    if (changes.trashed) ctx.openChat(null)
    else if (!pending && !saving) await update()
  }

  function actions() {
    const {pinOrder, trashed, projectID} = current.artifact
    function exportFile(document) {
      const extension = document ? 'json' : isApp ? 'html' : 'txt'
      const data = document ? JSON.stringify(doc) : noteText(doc)
      saveFile((title.value || 'Untitled ' + label) + '.' + extension, new Blob([data]))
    }
    menu(more, [
      {label: pinOrder ? 'Unpin' : 'Pin', icon: 'pin', action: () => modify({pinned: !pinOrder})},
      {label: 'Rename', action: () => title.select()},
      {label: 'Open chat', icon: 'message-square', action: openChat},
      {label: 'Move to project', action: () => menu(more, [{name: 'No project'}, ...ctx.projects].map(p => ({
        label: p.name, checked: p.id === projectID,
        action: () => modify(p.id ? {projectID: p.id} : {removeFromProject: true})
      })))},
      null,
      {label: 'Export ' + label.toLowerCase(), action: () => exportFile(false)},
      {label: 'Export document', action: () => exportFile(true)},
      null,
      {label: trashed ? 'Restore' : 'Move to Trash', danger: !trashed, icon: 'trash-2',
        action: () => modify({trashed: !trashed})}
    ])
  }

  function beforeUnload(event) {
    if (pending || saving || app?.unsaved) { event.preventDefault(); event.returnValue = true }
  }
  window.addEventListener('beforeunload', beforeUnload)
  root.addEventListener('keydown', event => {
    if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 's') {
      event.preventDefault()
      flush().catch(toast)
    }
  })
  function sync(read) {
    update().then(() => {
      if (read?.has?.('databases')) refreshData().catch(toast)
    }).catch(error => { if (!closed) failure(error, sync) })
  }
  sync()
  return {
    update: sync,
    async destroy() {
      try { await flush() }
      catch (error) {
        if (pending || !app?.unsaved || !confirm('Discard unsaved App inputs and leave?')) throw error
      }
      closed = true
      app?.close()
      window.removeEventListener('beforeunload', beforeUnload)
    }
  }
}
