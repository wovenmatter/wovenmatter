import { el, button, dialog, menu } from './ui.js'
import { call } from './client.js'

export function newProject(ctx, project, deviceID) {
  const device = el('select', {}, ctx.machines.map(({ machine, online }) =>
    el('option', { value: machine.id, disabled: !online, selected: machine.id === (deviceID ?? ctx.machineID) },
      machine.name + (online ? '' : ' · Offline'))))
  const name = el('input', { value: project?.name ?? '', required: true, placeholder: 'Name' })
  const path = el('input', { placeholder: 'New folder', readOnly: true })
  const list = el('div', { className: 'scroll' })
  const save = button(project ? 'Link folder' : 'Create', submit, null, 'primary')
  const form = el('form', { className: 'project-form', onsubmit: event => {
    event.preventDefault()
    return submit()
  } }, el('label', {}, 'Device', device), el('label', {}, project ? 'Folder name' : 'Project name', name),
  el('label', {}, 'Folder', path),
  el('div', { className: 'row' }, button('New folder', clear), button('Choose existing folder…', () => browse())),
  list, el('div', { className: 'row' }, el('span', { className: 'spacer' }), button('Cancel', () => modal.close()), save))
  const modal = dialog(!project ? 'New project' : deviceID ? 'Change folder' : 'Add device', form)
  name.focus()
  let version = 0
  device.onchange = clear
  function clear() {
    version++
    path.value = ''
    list.replaceChildren()
  }
  async function browse(location) {
    const current = ++version
    const data = await call('folders.directories', { path: location }, device.value)
    if (current !== version) return
    path.value = data.path
    list.replaceChildren()
    if (data.parent) list.append(button('Parent folder', () => browse(data.parent), 'arrow-left'))
    for (const dir of data.directories) {
      list.append(button(dir.name, () => {
        if (!name.value) name.value = dir.name
        return browse(dir.path)
      }, 'folder'))
    }
    if (data.truncated) list.append(el('span', { className: 'muted' }, 'More directories were omitted.'))
    list.scrollTop = 0
  }
  async function submit() {
    if (save.disabled || !form.reportValidity() || !name.value.trim()) return
    if (project && path.value && !confirm('Link this folder? If it belongs to another project, the projects will merge.')) return
    save.disabled = true
    try {
      const result = await call('folders.create', { name: name.value.trim(), projectID: project?.id,
        path: path.value || undefined }, device.value)
      modal.close()
      await ctx.refresh()
      ctx.showProject(result.projectID)
    } finally { save.disabled = false }
  }
}

export function devices(ctx, project) {
  const content = el('div', {})
  const modal = dialog(project.name, content)
  const add = machineID => { modal.close(); newProject(ctx, project, machineID) }
  async function mutate(method, params) {
    await call(method, params)
    modal.close()
    await ctx.refresh()
    const updated = ctx.projects.find(p => p.id === project.id)
    if (updated) devices(ctx, updated)
  }
  const current = project.folders.filter(f => f.current)
  for (const folder of current) {
    const { machineID, path, references } = folder
    const machine = ctx.machines.find(m => m.machine.id === machineID)
    const isDefault = (project.defaultMachineID ?? current[0].machineID) === machineID
    const options = button('Manage', () => menu(options, [
      { label: 'Make default', disabled: isDefault, action: () =>
        mutate('projects.update', { projectID: project.id, defaultMachineID: machineID }) },
      { label: 'Change folder…', disabled: !machine?.online, action: () => add(machineID) },
      { label: 'Reference locations…', action: () => {
        const input = el('textarea', { rows: 5, value: references.join('\n'), placeholder: 'One directory per line' })
        const editor = dialog('Reference locations', el('div', { className: 'project-form' },
          el('p', {}, 'Other directories agents may use on this device.'), input, button('Save', async () => {
            const paths = input.value.split('\n').map(line => line.trim()).filter(Boolean)
            await call('folders.update', { folderID: folder.id, references: paths }, machineID)
            editor.close()
            modal.close()
            await ctx.refresh()
          }, null, 'primary')))
      } },
      { label: 'Unlink', disabled: current.length <= 1, action: () => {
        if (confirm('Move this device and its chats into a separate project?')) {
          return mutate('projects.unlink', { projectID: project.id, machineID })
        }
      } }
    ]), 'chevron-down')
    content.append(el('div', { className: 'project-device' },
      el('div', { className: 'row' }, el('strong', {}, machine?.machine.name || machineID),
        isDefault && 'Default', el('span', { className: 'spacer' }), options),
      el('span', { className: 'muted' }, path), references.map(ref => el('small', {}, ref))))
  }
  content.append(button('Add device…', () => add(), 'plus'))
}

export function projectMenu(ctx, anchor, project) {
  const projectID = project.id
  const list = ctx.projects.filter(p => p.pinned === project.pinned)
  const index = list.indexOf(project)
  const update = async params => {
    await call('projects.update', { projectID, ...params })
    await ctx.refresh()
  }
  async function move(by) {
    const ids = ctx.projects.map(p => p.id)
    const i = ids.indexOf(projectID)
    ids.splice(i, 1)
    ids.splice(i + by, 0, projectID)
    await call('projects.order', { projectIDs: ids })
    await ctx.refresh()
  }
  menu(anchor, [
    { label: project.pinned ? 'Unpin' : 'Pin', icon: 'pin', action: () => update({ pinned: !project.pinned }) },
    { label: 'Move up', disabled: index === 0, action: () => move(-1) },
    { label: 'Move down', disabled: index === list.length - 1, action: () => move(1) },
    { label: 'Rename', action: () => {
      const name = prompt('Project name', project.name)?.trim()
      if (name) return update({ name })
    } },
    { label: 'Devices…', action: () => devices(ctx, project) },
    { label: 'Remove project…', danger: true, action: async () => {
      if (!confirm('Remove “' + project.name + '” on all devices? Chats, notes, apps and directories will be kept.')) return
      await call('projects.delete', { projectID })
      if (ctx.projectID === projectID) ctx.showProject(null)
      await ctx.refresh()
    } }
  ])
}
