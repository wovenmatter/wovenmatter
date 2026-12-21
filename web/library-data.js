import {call} from './client.js'
import {button, dialog, el} from './ui.js'

// Only the link in the stored document can trigger a read. App scripts never
// receive a database ID, a query interface or a connection to the server.
export async function linkedData({databaseID, relativePath, sqliteQuery}) {
  let sql = sqliteQuery?.trim()
  if (!sql) {
    const table = relativePath.trim()
    const {tables} = await call('databases.describe', {databaseID})
    if (!tables.some(t => t.name === table)) throw Error('This link has no query.')
    sql = 'SELECT * FROM "' + table.replaceAll('"', '""') + '"'
  }
  return call('databases.query', {databaseID, sql})
}

function targets(doc) {
  if (doc.kind === 'html') return [{parts: [doc]}]
  const result = [], scalars = new Map()
  let index = 0
  for (const {type, value} of doc.blocks) {
    if (type === 'table') result.push({label: 'Table ' + (++index), parts: [value]})
    else for (const run of value.runs) {
      if (!run.databaseLink || !run.databaseValueID) continue
      const group = scalars.get(run.databaseValueID) || []
      group.push(run)
      scalars.set(run.databaseValueID, group)
    }
  }
  for (const parts of scalars.values()) {
    result.push({label: 'Inline value · ' + parts.map(run => run.text).join('').slice(0, 24), parts, scalar: true})
  }
  if (doc.databaseLink) result.push({label: 'All unlinked tables', parts: [doc]})
  return result
}

export function hasLinks(doc) {
  return targets(doc).some(({parts}) => parts[0].databaseLink)
}

const id = () => crypto.randomUUID()

function populate(table, {columns, rows}) {
  if (!columns.length || rows.length >= 1000 || columns.length * (rows.length + 1) > 50000) {
    throw Error('Choose a smaller query result for this note.')
  }
  table.headerRowCount = 1
  table.columns = columns.map((_, i) => table.columns[i] ?? {id: id()})
  table.rows = [columns, ...rows].map((values, i) => {
    const row = table.rows[i] ?? {id: id(), cells: []}
    const cells = values.map((text, j) => {
      const cell = row.cells[j] ?? {id: id(), runs: []}
      if (cell.runs.map(run => run.text).join('') === text) return cell
      return {...cell, runs: text ? [{text, bold: false, italic: false, underline: false}] : []}
    })
    return {...row, cells}
  })
}

// Work on a detached copy. The caller checks the editor still shows the same
// revision before adopting any results or saving the new document.
export async function refreshNote(doc, queries = new Map()) {
  for (const {parts, scalar} of targets(doc)) {
    const first = parts[0]
    if (first === doc) continue
    const link = first.databaseLink ?? doc.databaseLink
    if (!link) continue
    const key = JSON.stringify(link)
    if (!queries.has(key)) queries.set(key, await linkedData(link))
    const result = queries.get(key)
    if (!scalar) {
      populate(first, result)
      continue
    }
    if (result.rows.length !== 1 || result.columns.length !== 1 || /[\r\n]/.test(result.rows[0][0])) {
      throw Error('An inline value needs one row and one column of single-line text.')
    }
    let value = result.rows[0][0]
    for (const run of parts) {
      run.text = run === parts.at(-1) ? value : value.slice(0, run.text.length)
      value = value.slice(run.text.length)
    }
  }
}

export async function editLink(ctx, doc, apply) {
  const databases = await call('databases.list')
  const isApp = doc.kind === 'html'
  const options = targets(doc)
  if (!isApp) options.unshift({label: 'New linked table', parts: []})
  const target = el('select', {'aria-label': 'Display in'},
    options.map(({label}, i) => new Option(label || 'App', i)))
  const database = el('select', {'aria-label': 'Database'}, databases.map(db => {
    const machine = ctx.machines.find(m => m.machine.id === db.machineID)
    return new Option(db.name + ' · ' + (machine?.machine.name || 'Offline'), db.id)
  }))
  const query = el('textarea', {placeholder: 'SQL query, for example SELECT * FROM sales',
    'aria-label': 'SQL query', rows: 4, spellcheck: false})
  const save = button('Save', () => submit(true), null, 'primary')
  const remove = button('Remove link', () => submit(false), null, 'danger')
  const error = el('span', {className: 'danger', role: 'alert'})
  const modal = dialog('Database Link', el('div', {className: 'note-data'},
    !isApp && target, databases.length ? [database, query] : 'Create a database in Databases, then link a query here.',
    el('small', {className: 'muted'}, isApp ? 'Results are available as window.wovenMatterData.'
      : 'Results stay linked to the database. Other tables and note text are preserved.'),
    error, el('div', {className: 'row'}, remove, el('span', {className: 'spacer'}),
      button('Cancel', () => modal.close()), save)))
  function validate() {
    save.disabled = !database.value || !query.value.trim()
  }
  function select() {
    const link = options[target.selectedIndex].parts[0]?.databaseLink
    if (link) database.value = link.databaseID
    query.value = link?.sqliteQuery ?? ''
    remove.disabled = !link
    validate()
  }
  async function submit(add) {
    const updated = structuredClone(doc)
    const parts = isApp ? [updated] : targets(updated)[target.selectedIndex - 1]?.parts || []
    const db = databases.find(d => d.id === database.value)
    const link = add ? {sourceID: db.machineID, databaseID: db.id,
      relativePath: 'data.sqlite', sqliteQuery: query.value.trim()} : undefined
    save.disabled = remove.disabled = target.disabled = database.disabled = query.disabled = true
    try {
      const data = link ? await linkedData(link) : null
      if (!parts.length) {
        const table = {id: id(), columns: [], rows: [], databaseLink: link}
        populate(table, data)
        updated.blocks.push({type: 'table', value: table})
      }
      for (const part of parts) {
        part.databaseLink = link
        if (!link) delete part.databaseValueID
      }
      if (!isApp && link) await refreshNote(updated, new Map([[JSON.stringify(link), data]]))
      if (!modal.open) return
      await apply(updated)
      modal.close()
    } catch (failure) {
      error.textContent = failure.message
      target.disabled = database.disabled = query.disabled = false
      remove.disabled = !options[target.selectedIndex].parts[0]?.databaseLink
      validate()
    }
  }
  target.selectedIndex = Math.max(0, options.findIndex(({parts}) => parts[0]?.databaseLink))
  target.onchange = select
  database.onchange = query.oninput = validate
  select()
}
