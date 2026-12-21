// Use text nodes for library content, even when it came from an agent.
export function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag)
  node.append(...children.flat(Infinity).filter(child => child != null && child !== false))
  for (const [key, value] of Object.entries(attrs)) {
    if (value == null) continue
    if (key === 'dataset' || key === 'style' && typeof value === 'object') Object.assign(node[key], value)
    else if (key.startsWith('on') && typeof value === 'function') {
      node.addEventListener(key.slice(2), function (event) {
        try { Promise.resolve(value.call(this, event)).catch(toast) } catch (error) { toast(error) }
      })
    } else if (key in node && key !== 'list' && key !== 'form') node[key] = value
    else node.setAttribute(key, value)
  }
  return node
}

export function icon(name, size = 16) {
  const base = { 'chevron-up': 'chevron-down', 'chevron-right': 'chevron-down', 'paperclip': 'upload',
    'sliders-horizontal': 'list-filter', 'square': 'panel-top', 'trash': 'trash-2' }[name] || name
  const file = base.startsWith('sidebar-') ? base : 'lucide-' + base
  return el('span', { className: 'glyph glyph-' + name, 'aria-hidden': 'true',
    style: { maskImage: 'url("/' + file + '.svg")', width: size + 'px', height: size + 'px' } })
}

const logos = { piDurable: 'pi', codex: 'codex', claudeCode: 'claude', grokBuild: 'grok', openCode: 'opencode' }
export function runtimeIcon(runtime, size = 16) {
  const name = logos[runtime]
  return name ? el('img', { src: '/harness-' + name + '.svg', alt: '', width: size, height: size,
    className: 'logo logo-' + name }) : icon(runtime === 'channels' ? 'bot' : 'terminal', size)
}

export function button(label, onclick, iconName, className = '') {
  return el('button', { type: 'button', className, onclick }, iconName && icon(iconName), label)
}

export function iconButton(label, iconName, onclick) {
  return el('button', { type: 'button', className: 'icon-button', title: label, 'aria-label': label, onclick }, icon(iconName))
}

export function toast(message) {
  const notice = el('div', { className: 'notice row' }, el('span', {}, message?.message || String(message)),
    iconButton('Dismiss', 'x', () => notice.remove()))
  document.querySelector('#notices').append(notice)
  setTimeout(() => notice.remove(), 8000)
}

export function dialog(title, body) {
  const modal = el('dialog', { 'aria-label': title },
    el('div', { className: 'row dialog-heading' }, title, el('span', { className: 'spacer' }),
      iconButton('Close', 'x', () => modal.close())), body)
  modal.addEventListener('close', () => modal.remove(), { once: true })
  document.body.append(modal)
  modal.showModal()
  return modal
}

// A native popover closes on Escape or an outside click and works above a modal.
export function menu(anchor, items) {
  const list = el('div', { className: 'menu', popover: 'auto', role: 'menu' })
  for (const item of items) {
    if (!item) { list.append(el('hr')); continue }
    const row = button(item.label, () => {
      list.hidePopover()
      return item.action?.()
    }, item.icon, item.danger ? 'danger' : '')
    row.role = 'menuitem'
    row.disabled = Boolean(item.disabled)
    if (item.checked) row.append(el('span', { className: 'spacer' }), icon('check'))
    list.append(row)
  }
  list.onkeydown = event => {
    if (!['ArrowUp', 'ArrowDown'].includes(event.key)) return
    event.preventDefault()
    const rows = [...list.querySelectorAll('button:enabled')]
    const direction = event.key === 'ArrowDown' ? 1 : -1
    rows[(rows.indexOf(document.activeElement) + direction + rows.length) % rows.length]?.focus()
  }
  list.ontoggle = () => {
    if (!list.matches(':popover-open')) list.remove()
  }
  const bounds = anchor.getBoundingClientRect()
  ;(anchor.closest('dialog') || document.body).append(list)
  list.showPopover()
  const { width, height } = list.getBoundingClientRect()
  list.style.left = Math.max(6, Math.min(innerWidth - width - 6, bounds.left)) + 'px'
  const top = bounds.bottom + 4 + height <= innerHeight ? bounds.bottom + 4 : bounds.top - height - 4
  list.style.top = Math.max(6, top) + 'px'
  list.querySelector('button:enabled')?.focus({ preventScroll: true })
  return list
}

export function shortDate(timestamp) {
  const now = new Date()
  const date = new Date(timestamp)
  const midnight = now.setHours(0, 0, 0, 0)
  if (date >= midnight) return date.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })
  if (date >= now.setDate(now.getDate() - 6)) return date.toLocaleDateString([], { weekday: 'short' })
  return date.toLocaleDateString([], { month: 'short', day: 'numeric',
    year: date.getFullYear() === new Date().getFullYear() ? undefined : 'numeric' })
}
