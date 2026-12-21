import { el, icon, runtimeIcon } from './ui.js'

import { standardTools, toolGroups } from './runtimes.js'

const permissionModes = {
  codex: [['agent-full-access', 'Full access'], ['agent', 'Approve for me']],
  claudeCode: [['bypassPermissions', 'Full access'], ['auto', 'Auto']],
  grokBuild: [['bypassPermissions', 'Full access'], ['auto', 'Auto']]
}

export const available = status => status.installed && status.adapterInstalled !== false && status.signedIn !== false

export function control(title, glyph, text, action, className = '') {
  return el('button', {
    className: 'chat-control ' + className, title, 'aria-label': title, onclick: action, 'aria-haspopup': 'true'
  }, glyph, el('span', {}, text), icon('chevron-down', 10))
}

function label(options, id, fallback) {
  return options.find(option => option.id === id)?.name || id || fallback
}

export function sessionControls(panel, { runtime, choices, options, harnesses, loading, switching, select, pick }) {
  const models = options.models ?? []
  const levels = options.modelThinkingLevels?.[choices.model] ?? options.thinkingLevels ?? []
  const speeds = options.modelSpeeds?.[choices.model] ?? options.speeds ?? []
  const permissions = permissionModes[runtime]?.filter(([id]) =>
    !options.permissionModes?.length || options.permissionModes.some(option => option.id === id))
    .map(([id, name]) => ({ id, name })) ?? []
  const groups = choices.tools ?? standardTools

  function show(anchor, title, ...children) {
    panel.replaceChildren(el('strong', {}, title), ...children.filter(Boolean))
    const rect = anchor.getBoundingClientRect()
    const width = title === 'Model' ? 432 : 320
    panel.style.width = Math.min(width, window.innerWidth - 16) + 'px'
    panel.style.left = Math.max(8, Math.min(rect.left, window.innerWidth - width - 8)) + 'px'
    panel.style.bottom = (window.innerHeight - rect.top + 5) + 'px'
    panel.style.maxHeight = Math.max(80, rect.top - 16) + 'px'
    panel.showPopover()
    const target = panel.querySelector('button[aria-pressed=true]') ?? panel.querySelector('button:enabled')
    target?.focus({ preventScroll: true })
    target?.scrollIntoView({ block: 'nearest' })
  }

  function rows(field, items, selected = choices[field]) {
    return el('div', { className: 'chat-options' }, items.map(({ id, name, detail }) =>
      el('button', {
        title: id, 'aria-pressed': id === selected,
        onclick: () => { panel.hidePopover(); return select(field, id) }
      }, el('span', {}, name || id, detail && el('small', {}, detail)), id === selected && icon('check', 15))))
  }

  const model = control('Choose session model', runtimeIcon(runtime, 14), label(models, choices.model, 'Model'),
    event => show(event.currentTarget, 'Model',
      models.length ? rows('model', models) : el('p', { className: 'muted' }, loading ? 'Loading models…' : 'No models available'),
      !switching && speeds.length > 1 && el('div', {}, el('strong', {}, 'Speed'), rows('speed', speeds, choices.speed ?? speeds[0].id)),
      el('div', { className: 'chat-harnesses' }, harnesses.filter(h => h.installed).map(h => {
        const reason = h.signedIn === false ? 'Signed out' : h.installingAdapter ? 'Installing…' : 'Not ready'
        return el('button', {
          title: h.detail || h.name, 'aria-pressed': runtime === h.runtime, className: available(h) ? '' : 'muted',
          onclick: () => { panel.hidePopover(); return pick(h) }
        }, runtimeIcon(h.runtime, 18), h.name, !available(h) && el('small', {}, reason))
      }))), 'chat-model')
  const thinking = control('Choose thinking level', icon('brain', 14), label(levels, choices.thinking, 'Thinking'),
    event => show(event.currentTarget, 'Thinking Level', rows('thinking', levels)))
  thinking.disabled = !levels.length
  const permission = control('Choose session permissions', icon('shield-check', 14),
    label(permissions, choices.permission, 'Full access'), event =>
      show(event.currentTarget, 'Permissions', rows('permission', permissions, choices.permission ?? permissions[0]?.id)),
    'chat-permission')
  permission.disabled = !permissions.length
  const toolSelector = control('Session tools', null, 'Tools', event =>
    show(event.currentTarget, 'Tools', el('div', { className: 'chat-options' },
      toolGroups.map(([key, name]) => {
        const enabled = groups.includes(key)
        return el('button', {
          'aria-pressed': enabled, onclick: () => {
            panel.hidePopover()
            return select('tools', enabled ? groups.filter(t => t !== key) : [...groups, key])
          }
        }, name, enabled && icon('check', 15))
      }))), 'chat-tools')
  return [model, thinking, permissionModes[runtime] && permission, toolSelector].filter(Boolean)
}

export function slashPicker(editor, commands, list, insert) {
  let selection = 0, matches = []
  function choose(index) {
    selection = (index + matches.length) % matches.length
    Array.from(list.children).forEach((row, i) => row.classList.toggle('current', i === selection))
    list.children[selection]?.scrollIntoView({ block: 'nearest' })
  }
  function apply(command) {
    insert('/' + command.name + ' ')
    editor.focus()
  }
  function refresh() {
    matches = []
    if (document.activeElement === editor && /^\/\S*$/.test(editor.value) && editor.selectionStart === editor.value.length) {
      const prefix = editor.value.slice(1).toLowerCase()
      matches = [{ name: 'goal', hint: 'objective', detail: 'Ask the agent to pursue a goal' },
        ...commands().filter(c => c.name !== 'goal')].filter(c => c.name.toLowerCase().startsWith(prefix))
    }
    list.replaceChildren(...matches.map(command => el('button', {
      onmousedown: e => e.preventDefault(), onclick: () => apply(command)
    }, '/' + command.name, command.hint && el('span', { className: 'muted' }, command.hint), command.detail && el('small', {}, command.detail))))
    if (matches.length) choose(0)
  }
  editor.addEventListener('focus', refresh)
  editor.addEventListener('blur', refresh)
  editor.addEventListener('input', refresh)
  return event => {
    if (matches.length === 0) return false
    switch (event.key) {
      case 'ArrowDown': choose(selection + 1); break
      case 'ArrowUp': choose(selection - 1); break
      case 'Tab':
      case 'Enter': apply(matches[selection]); matches = []; list.replaceChildren(); break
      case 'Escape': matches = []; list.replaceChildren(); break
      default: return false
    }
    return true
  }
}
