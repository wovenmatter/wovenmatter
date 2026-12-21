import {button, el, menu} from './ui.js'

const uuid = () => crypto.randomUUID()
const runText = part => part.runs.map(run => run.text).join('')

export function noteText(doc) {
  if (doc.kind === 'html') return doc.html
  return doc.blocks.map(({type, value}) => type === 'richText' ? runText(value)
    : value.rows.map(row => row.cells.map(runText).join('\t')).join('\n')).join('\n')
}

export function webURL(value) {
  try {
    const url = new URL(value)
    if (['https:', 'http:'].includes(url.protocol)) return url
  } catch {}
}

function color(value) {
  return /^#?[\da-f]{6}$/i.test(value) ? '#' + value.replace('#', '') : ''
}

function paragraph() {
  return {type: 'richText', value: {id: uuid(), style: 'paragraph', runs: []}}
}

const styles = {
  paragraph: 'Body', heading1: 'Heading 1', heading2: 'Heading 2', heading3: 'Heading 3',
  heading4: 'Heading 4', heading5: 'Heading 5', heading6: 'Heading 6',
  bulletedList: 'Bulleted list', numberedList: 'Numbered list', checklist: 'Checklist'
}

// Keep the native model behind each block and styled fragment. Unknown
// attributes, list indentation, linked scalar identities and table geometry
// survive a text edit. No HTML from the clipboard or document is interpreted.
export function noteEditor(doc, changed) {
  const fragments = []
  const originals = new Map()
  const linkedText = new Map()
  const editor = el('div', {
    className: 'note-editor', contentEditable: 'true', role: 'textbox',
    'aria-multiline': 'true', 'aria-label': 'Note body',
    onpaste(event) {
      event.preventDefault()
      document.execCommand('insertText', false, event.clipboardData.getData('text/plain'))
    },
    ondrop: event => event.preventDefault(),
    oninput: publish,
    onclick(event) {
      const a = event.target.closest('a')
      if (a && (event.ctrlKey || event.metaKey)) {
        event.preventDefault()
        window.open(a.href, '_blank', 'noopener,noreferrer')
      }
    }
  })

  function renderRun(run) {
    if (run.databaseValueID) {
      const id = run.databaseValueID
      linkedText.set(id, (linkedText.get(id) || '') + run.text)
    }
    const span = el('span', {dataset: {run: String(fragments.push(run) - 1)}}, run.text)
    if (run.fontFamily) span.style.fontFamily = run.fontFamily
    if (run.fontSize) span.style.fontSize = Math.max(6, Math.min(144, run.fontSize)) + 'px'
    span.style.color = color(run.foregroundHex)
    span.style.backgroundColor = color(run.highlightHex)
    let node = span
    if (run.bold) node = el('b', {}, node)
    if (run.italic) node = el('i', {}, node)
    if (run.underline) node = el('u', {}, node)
    if (webURL(run.link)) node = el('a', {href: run.link, rel: 'noopener noreferrer',
      title: 'Ctrl or Command-click to open'}, node)
    return node
  }

  function renderBlock(block) {
    const {type, value} = block
    originals.set(value.id, value)
    if (type === 'richText') {
      const row = el('div', {dataset: {block: value.id, style: value.style}},
        value.runs.length ? value.runs.map(renderRun) : el('br'))
      if (value.list?.levels.length > 1) row.style.marginLeft = (value.list.levels.length - 1) * 20 + 'px'
      if (value.style === 'checklist') checkbox(row, value.checked)
      return row
    }
    if (type !== 'table') throw Error('This note contains an unsupported block.')
    return el('div', {contentEditable: 'false', className: 'note-grid', dataset: {block: value.id}},
      el('table', {}, el('tbody', {}, value.rows.map((row, index) => el('tr', {},
        row.cells.map((cell, i) => {
          const td = el(index < value.headerRowCount ? 'th' : 'td', {contentEditable: 'true'},
            cell.runs.map(renderRun))
          td.style.backgroundColor = color(cell.backgroundHex)
          if (value.columns[i].width) td.style.width = value.columns[i].width + 'px'
          return td
        }))))))
  }

  function checkbox(row, checked) {
    row.prepend(el('input', {type: 'checkbox', checked: !!checked, contentEditable: 'false',
      'aria-label': 'Completed'}))
  }

  function runs(nodes) {
    const result = []
    function visit(node, attrs = {}) {
      if (node.nodeType === Node.TEXT_NODE) {
        if (node.data) result.push({bold: false, italic: false, underline: false, ...attrs, text: node.data})
        return
      }
      const tag = node.nodeName
      if (tag === 'BR') {
        if (node.nextSibling) result.push({bold: false, italic: false, underline: false, ...attrs, text: '\n'})
        return
      }
      const source = fragments[node.dataset?.run]
      if (source) {
        const {bold, italic, underline, text, link, ...other} = source
        if (link && !webURL(link)) other.link = link
        attrs = {...other, ...attrs}
        if (!text && !node.textContent && source.databaseLink) result.push(source)
      }
      if (tag === 'A' && webURL(node.href)) attrs = {...attrs, link: node.getAttribute('href')}
      if (tag === 'B' || tag === 'STRONG') attrs = {...attrs, bold: true}
      if (tag === 'I' || tag === 'EM') attrs = {...attrs, italic: true}
      if (tag === 'U') attrs = {...attrs, underline: true}
      if (node.style?.fontWeight === 'normal') attrs = {...attrs, bold: false}
      if (node.style?.fontStyle === 'normal') attrs = {...attrs, italic: false}
      for (const child of node.childNodes) visit(child, attrs)
    }
    for (const node of nodes) visit(node)
    return result
  }

  function publish() {
    const seen = new Set(), blocks = []
    let loose = []
    function flushLoose() {
      if (!loose.length) return
      const block = paragraph()
      block.value.runs = runs(loose)
      blocks.push(block)
      loose = []
    }
    for (const row of editor.childNodes) {
      if (!['DIV', 'P'].includes(row.nodeName)) {
        loose.push(row)
        continue
      }
      flushLoose()
      // Browsers clone the current paragraph on Return. Assign an identity to
      // the new paragraph only, leaving the original one stable for later edits.
      let id = row.dataset.block
      if (!id || seen.has(id)) {
        id = row.dataset.block = uuid()
        if (row.dataset.style?.startsWith('heading')) row.dataset.style = 'paragraph'
        if (row.dataset.style === 'checklist') row.querySelector('input')?.remove()
      }
      seen.add(id)
      const original = originals.get(id)
      if (row.classList.contains('note-grid')) {
        const cells = row.querySelectorAll('td,th')
        let i = 0
        const rows = original.rows.map(r => ({...r, cells: r.cells.map(c =>
          ({...c, runs: runs(cells[i++].childNodes)}))}))
        blocks.push({type: 'table', value: {...original, rows}})
        continue
      }
      const style = row.dataset.style ||= 'paragraph'
      const value = {...original, id, style, runs: runs(row.childNodes)}
      if (style !== original?.style) delete value.list
      if (style === 'checklist' && !row.querySelector('input')) checkbox(row, false)
      value.checked = style === 'checklist' && row.querySelector('input').checked || undefined
      blocks.push({type: 'richText', value})
    }
    flushLoose()
    // Changing the text of a linked value detaches it. Otherwise a future
    // database refresh would overwrite what the person typed.
    if (linkedText.size) {
      const values = new Map()
      for (const {value} of blocks) {
        for (const run of value.runs ?? []) {
          const id = run.databaseValueID
          if (!id) continue
          if (!values.has(id)) values.set(id, [])
          values.get(id).push(run)
        }
      }
      for (const [id, parts] of values) {
        if (parts.map(run => run.text).join('') === linkedText.get(id)) continue
        for (const part of parts) {
          delete part.databaseLink
          delete part.databaseValueID
        }
      }
    }
    doc.blocks = blocks.length ? blocks : [paragraph()]
    changed()
  }

  function command(name, value) {
    if (!editor.contains(getSelection().anchorNode)) editor.focus()
    // Native editing commands retain the browser's undo stack and IME state.
    document.execCommand(name, false, value)
  }

  function action(label, fn) {
    const control = button(label, fn)
    control.onmousedown = event => event.preventDefault()
    return control
  }

  const style = action('Paragraph', () => {
    if (!editor.contains(getSelection().anchorNode)) editor.focus()
    const selection = getSelection()
    if (!selection.rangeCount) return
    const range = selection.getRangeAt(0).cloneRange()
    menu(style, Object.entries(styles).map(([key, label]) => ({
      label, action() {
        editor.focus()
        selection.removeAllRanges()
        selection.addRange(range)
        for (const row of editor.children) {
          if (row.nodeName !== 'DIV' || row.classList.contains('note-grid') || !range.intersectsNode(row)) continue
          row.dataset.style = key
          if (key !== 'checklist') row.querySelector('input')?.remove()
        }
        publish()
      }
    })))
  })
  const toolbar = el('div', {className: 'note-formats row', hidden: true}, style,
    ['Bold', 'Italic', 'Underline'].map(label => action(label, () => command(label.toLowerCase()))),
    action('Link', () => {
      const url = prompt('Web address')
      if (webURL(url)) command('createLink', url)
      else if (url === '') command('unlink')
    }),
    action('Table', () => {
      const columns = Array.from({length: 3}, () => ({id: uuid()}))
      const rows = columns.map(() => ({id: uuid(), cells: columns.map(() => ({id: uuid(), runs: []}))}))
      const grid = renderBlock({type: 'table', value: {id: uuid(), columns, rows, headerRowCount: 1}})
      editor.append(grid, renderBlock(paragraph()))
      grid.querySelector('th').focus()
      publish()
    }))
  if (!doc.blocks?.length) doc.blocks = [paragraph()]
  editor.append(...doc.blocks.map(renderBlock))
  return {editor, toolbar, command}
}
