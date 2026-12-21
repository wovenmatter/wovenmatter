import { el, button, toast } from './ui.js'

function formField(field) {
  const title = el('legend', {}, field.title)
  const group = el('fieldset', {}, title, field.detail && el('p', { className: 'muted' }, field.detail))
  const { kind, initial, minimum, maximum } = field
  let read
  if (kind === 'choice' || kind === 'choices') {
    const many = kind === 'choices'
    const selected = new Set(Array.isArray(initial) ? initial : [initial])
    const name = crypto.randomUUID()
    const choices = field.options.map(option => {
      const input = el('input', { type: many ? 'checkbox' : 'radio', name, value: option.id, checked: selected.has(option.id) })
      group.append(el('label', {}, input, el('span', {}, option.name,
        option.detail && el('small', {}, option.detail))))
      return input
    })
    const own = el('input', { type: 'text', placeholder: field.placeholder || 'Your answer' })
    if (field.ownAnswer) {
      own.value = [...selected].filter(value => value && !choices.some(c => c.value === value)).join(', ')
      if (!many) {
        own.oninput = () => choices.forEach(c => { c.checked = false })
        for (const c of choices) c.onchange = () => { own.value = '' }
      }
      group.append(own)
    }
    read = () => {
      const ids = choices.filter(c => c.checked).map(c => c.value)
      if (own.value.trim()) ids.push(own.value.trim())
      if (many && (ids.length || field.required) && (ids.length < minimum || ids.length > maximum)) {
        throw new Error('Check the number of choices for “' + field.title + '”.')
      }
      return many && ids.length ? ids : ids[0]
    }
  } else if (kind === 'boolean') {
    const input = el('input', { type: 'checkbox', checked: !!initial })
    group.append(el('label', {}, input, 'Yes'))
    read = () => input.checked
  } else {
    const numeric = kind === 'integer' || kind === 'number'
    const input = el(field.multiline ? 'textarea' : 'input', {
      value: initial ?? '', required: field.required, placeholder: field.placeholder || ''
    })
    if (numeric) {
      input.type = 'number'
      input.step = kind === 'integer' ? '1' : 'any'
      if (minimum != null) input.min = minimum
      if (maximum != null) input.max = maximum
    } else {
      if (minimum != null) input.minLength = minimum
      if (maximum != null) input.maxLength = maximum
    }
    input.setAttribute('aria-label', field.title || 'Answer')
    group.append(input)
    read = () => input.value.trim() ? (numeric ? input.valueAsNumber : input.value) : undefined
  }
  return {
    group,
    read() {
      const value = read()
      if (field.required && value == null) throw new Error('Please answer “' + field.title + '”.')
      return value
    }
  }
}

export function promptCard(prompt, answer) {
  const form = el('form', { className: 'chat-prompt' }, el('strong', {}, prompt.text))
  const fields = el('div', { className: 'chat-fields' })
  const actions = el('div', { className: 'row' })
  let sending = false
  async function send(response) {
    if (sending) return
    sending = true
    try { await answer(response) }
    catch (error) { toast(error) }
    finally { sending = false }
  }
  const decline = button('Decline', () => send({ type: 'declined' }))
  decline.type = 'button'
  actions.append(decline)
  form.append(fields, actions)

  let read
  if (prompt.secret) {
    // A private request must never travel as an ordinary answer.
    fields.append(el('p', {}, 'Open this chat in Woven Matter on Mac to save the requested secret securely.'))
  } else if (prompt.kind === 'form') {
    const inputs = prompt.fields.map(field => {
      const input = formField(field)
      fields.append(input.group)
      return [field.id, input.read]
    })
    read = () => ({ type: 'values', values: Object.fromEntries(inputs.map(([id, value]) => [id, value()])) })
  } else {
    for (const option of prompt.options) {
      fields.append(el('button', {
        type: 'button', onclick: () => send({ type: 'option', id: option.id })
      }, option.name, option.detail && el('small', {}, option.detail)))
    }
    if (prompt.kind === 'question') {
      const input = el('input', { placeholder: 'Your answer', required: true, 'aria-label': 'Your answer' })
      fields.append(input)
      read = () => ({ type: 'text', text: input.value })
    }
  }
  if (read) actions.append(el('button', { className: 'primary', type: 'submit' }, 'Submit'))
  form.onsubmit = event => {
    event.preventDefault()
    if (read) {
      try { send(read()) } catch (error) { toast(error) }
    }
  }
  return form
}
