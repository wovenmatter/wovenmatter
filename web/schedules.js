// Scheduled tasks: the tasks in this machine's library, their runs, and the
// sheet that shows, adds, edits and deletes one. Mirrors the Mac's
// ScheduledTasksSurface, ScheduledTaskSheet and ScheduledTaskFields.

import { el, icon, button, toast, dialog } from './ui.js';
import { call, subscribe } from './client.js';

import { runtimes } from './runtimes.js';

const RUNTIMES = runtimes.map(([id, name]) => ({ id, name }));
const UNITS = ['minute', 'hour', 'day', 'week', 'month'];
const UNIT_LABELS = { minute: 'Every minute', hour: 'Hourly', day: 'Daily', week: 'Weekly', month: 'Monthly' };
const utf8 = (text) => new TextEncoder().encode(text).length;

const taskRuntime = (draft) => RUNTIMES.find((r) => r.id === draft.runtime) ?? RUNTIMES[1];
const recurrenceLabel = (r) => (r.interval === 1 ? UNIT_LABELS[r.unit] : `Every ${r.interval} ${r.unit}s`);
const sessionModeLabel = (fresh) => (fresh ? 'New session each time' : 'Same session');
const zoneLabel = (zone) => zone.replaceAll('_', ' ');
const startsNewSessions = (task) => task.draft.recurrence != null && task.draft.newSessionEachRun;
const lastRunLabel = (task) => (task.state?.lastFiredAt != null ? (task.state.lastError == null ? 'Completed' : 'Failed') : null);
const lastRunSessionID = (task) =>
  task.state?.lastFiredAt != null ? task.state.lastSessionID ?? task.draft.sessionID ?? null : null;
const clone = (value) => JSON.parse(JSON.stringify(value));

function validZone(zone) {
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: zone });
    return true;
  } catch {
    return false;
  }
}

function zones(current) {
  const known = typeof Intl.supportedValuesOf === 'function' ? Intl.supportedValuesOf('timeZone') : [];
  return [...new Set([...known, current])].sort();
}

function formatDate(ms, timeZone) {
  try {
    return new Date(ms).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short', timeZone });
  } catch {
    return new Date(ms).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' });
  }
}

/// Like the Mac's eventTime: the time today, the weekday this week, else the date.
function eventTime(ms) {
  const date = new Date(ms);
  const start = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  const days = Math.round((start(new Date()) - start(date)) / 86_400_000);
  if (days === 0) return date.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  if (days >= 1 && days <= 6) {
    return date.toLocaleString(undefined, { weekday: 'long', hour: 'numeric', minute: '2-digit' });
  }
  return formatDate(ms);
}

// Wall-clock times in a chosen zone, for a datetime-local input.
function wallParts(ms, timeZone) {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', second: '2-digit',
  }).formatToParts(new Date(ms));
  return Object.fromEntries(parts.map((p) => [p.type, p.value]));
}
function zoneOffset(ms, timeZone) {
  const p = wallParts(ms, timeZone);
  return Date.UTC(+p.year, +p.month - 1, +p.day, +p.hour % 24, +p.minute, +p.second) - Math.floor(ms / 1000) * 1000;
}
function toWallInput(ms, timeZone) {
  const p = wallParts(ms, timeZone);
  return `${p.year}-${p.month}-${p.day}T${p.hour}:${p.minute}`;
}
function fromWallInput(value, timeZone) {
  const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})/.exec(value);
  if (!m) return NaN;
  const wall = Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5]);
  const first = wall - zoneOffset(wall, timeZone);
  return wall - zoneOffset(first, timeZone);
}

function withoutNulls(object) {
  return Object.fromEntries(Object.entries(object).filter(([, v]) => v !== null && v !== undefined));
}

export function mountSchedules(root, ctx) {
  let tasks = [];
  let sessionsOf = null;
  let loaded = false;
  let subscription = null;
  let subscribing = false;
  let destroyed = false;
  let reloadTimer = null;
  let wasConnected = ctx.connected;
  const open = new Set();

  const machineName = (id) => {
    if (!id) return 'This device';
    return ctx.machines.find((m) => m.machine.id === id)?.machine.name ?? 'Unavailable device';
  };
  const projectName = (id) => (id ? ctx.projects.find((p) => p.id === id)?.name ?? 'Unavailable project' : 'All projects');
  const projectMachines = (project) => [...new Set((project?.folders ?? []).map((f) => f.machineID))];
  const findSession = (id) => ctx.sessions.find((s) => s.id === id && !s.archived);
  const peer = (id) => (id && id !== ctx.machineID ? id : undefined);

  async function reload() {
    if (!ctx.connected) return;
    const listed = await call('schedules.list');
    if (destroyed) return;
    tasks = listed.filter((entry) => entry.draft.kind === 'task');
    loaded = true;
    render();
  }
  const reloadSoon = () => {
    clearTimeout(reloadTimer);
    reloadTimer = setTimeout(() => reload().catch(toast), 150);
  };

  function ensureSubscription() {
    if (subscription || subscribing || destroyed || !ctx.connected) return;
    subscribing = true;
    subscribe('library.subscribe', {}, (event) => {
      if (event?.tables?.some((t) => t === 'schedules')) reloadSoon();
    }, undefined, () => { subscription = null; })
      .then((s) => {
        subscribing = false;
        if (destroyed) s.close();
        else subscription = s;
      })
      .catch(() => { subscribing = false; });
  }

  // MARK: Pages

  function render() {
    const task = sessionsOf && tasks.find((t) => t.id === sessionsOf);
    if (sessionsOf && !task) sessionsOf = null;
    const page = task ? 'sessions' : 'list';
    const scrollTop = root.firstChild?.dataset?.page === page ? root.querySelector('.sch-scroll')?.scrollTop ?? 0 : 0;
    root.replaceChildren(el('div', { className: 'page sch-page', dataset: { page } }, task ? sessionsPage(task) : listPage()));
    const scroller = root.querySelector('.sch-scroll');
    if (scroller) scroller.scrollTop = scrollTop;
  }

  function listPage() {
    const header = el('div', { className: 'sch-header' },
      el('div', { className: 'row sch-title-row' },
        el('div', { className: 'sch-tile' }, icon('calendar-clock', 18)),
        el('h1', { className: 'sch-title' }, 'Scheduled tasks')),
      el('div', { className: 'row sch-sub-row' },
        el('div', { className: 'muted sch-small' }, 'Schedule a task to run once or on repeat.'),
        el('div', { className: 'spacer' }),
        button('New task', () => openSheet(null, newDraft(), true), null, 'primary')));
    const list = el('div', { className: 'sch-list' },
      loaded && tasks.length === 0 ? el('div', { className: 'muted' }, 'No scheduled tasks.') : null,
      !loaded && !ctx.connected ? el('div', { className: 'muted' }, 'Not connected.') : null,
      tasks.map(taskRow));
    return [header, el('div', { className: 'scroll sch-scroll' }, list)];
  }

  function taskRow(task) {
    const draft = task.draft;
    const sessionID = lastRunSessionID(task);
    let action = null;
    if (startsNewSessions(task)) {
      if (sessionID) action = button('Show recent sessions', () => { sessionsOf = task.id; render(); });
    } else if (sessionID && findSession(sessionID)) {
      action = button('Open session', () => ctx.openChat(findSession(sessionID)));
    }
    const status = lastRunLabel(task);
    return el('div', { className: 'sch-task' },
      el('button', { className: 'sch-task-main', onclick: () => openSheet(task, task.draft, false) },
        el('div', { className: 'sch-task-title' }, draft.title),
        el('div', { className: 'muted sch-small' }, taskRuntime(draft).name)),
      el('div', { className: 'row muted sch-small sch-meta' },
        el('span', {}, formatDate(draft.startsAt)),
        draft.recurrence ? el('span', {}, recurrenceLabel(draft.recurrence)) : null,
        status ? el('span', { className: status === 'Failed' ? 'sch-failed' : null }, status) : null),
      el('div', { className: 'sch-prompt' }, draft.prompt),
      action ? el('div', { className: 'row' }, action) : null);
  }

  function sessionsOfTask(task) {
    const all = ctx.sessions.filter((s) => !s.archived);
    const found = all.filter((s) => s.scheduleID === task.id);
    const latest = lastRunSessionID(task);
    if (latest && !found.some((s) => s.id === latest)) {
      const session = all.find((s) => s.id === latest);
      if (session) found.push(session);
    }
    return found.sort((a, b) => b.createdAt - a.createdAt || (a.id < b.id ? 1 : -1));
  }

  function sessionsPage(task) {
    const sessions = sessionsOfTask(task);
    const header = el('div', { className: 'sch-header sch-header-sessions' },
      el('button', { className: 'sch-back', onclick: () => { sessionsOf = null; render(); } },
        icon('arrow-left', 14), 'Scheduled tasks'),
      el('h1', { className: 'sch-title sch-clamp' }, task.draft.title),
      el('div', { className: 'muted sch-small' }, 'Recent sessions, newest first. Each run starts a new session.'));
    const list = el('div', { className: 'sch-sessions' },
      sessions.length === 0 ? el('div', { className: 'muted sch-pad' }, 'No sessions.') : null,
      sessions.map((session) => el('button', { className: 'sch-session', onclick: () => ctx.openChat(session) },
        el('div', { className: 'sch-session-text' },
          el('div', { className: 'sch-session-title' }, session.title || task.draft.title),
          el('div', { className: 'muted sch-small sch-ellipsis' },
            [formatDate(session.createdAt), machineName(session.machineID)].join(' · '))),
        el('span', { className: 'muted sch-chevron' }, icon('chevron-right', 12)))));
    return [header, el('div', { className: 'scroll sch-scroll' }, list)];
  }

  function newDraft() {
    const project = ctx.projects.find((p) => p.id === ctx.projectID);
    return {
      machineID: project?.preferredMachineID ?? ctx.machineID ?? '',
      kind: 'task', title: '', details: '', prompt: '', sessionID: null, newSessionEachRun: false,
      runtime: 'codex', projectID: project?.id ?? null, directory: null, model: null, thinking: null, permission: null,
      startsAt: Date.now() + 3_600_000,
      timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC',
      recurrence: null, excluded: [], enabled: true,
    };
  }

  // MARK: The sheet

  function openSheet(entry, original, editing) {
    const live = entry ? tasks.find((t) => t.id === entry.id) ?? entry : null;
    const title = editing ? (live ? 'Edit task' : 'Add task') : live.draft.title;
    const body = el('div', { className: 'sch-sheet' });
    const d = dialog(title, body);
    d.classList.add('sch-dialog');
    let cleanup = null;
    const settle = () => { cleanup?.(); cleanup = null; open.delete(close); };
    const close = () => { settle(); d.close(); d.remove(); };
    open.add(close);
    d.addEventListener('close', settle);
    const reopen = (asEditing) => { close(); openSheet(live, live.draft, asEditing); };
    if (editing) cleanup = editor(body, live, clone(original), close, () => reopen(false));
    else information(body, live, close, () => reopen(true));
  }

  function attribution(entry) {
    const author = (id) => {
      if (!id) return 'You';
      const session = ctx.sessions.find((s) => s.id === id);
      if (!session) return 'Agent';
      return `${RUNTIMES.find((r) => r.id === session.runtime)?.name ?? 'Agent'} · ${session.title}`;
    };
    return el('div', { className: 'muted sch-attribution' },
      el('div', {}, `Created by ${author(entry.createdBy)}`),
      entry.editedAt != null ? el('div', {}, `Edited ${eventTime(entry.editedAt)} by ${author(entry.editedBy)}`) : null);
  }

  function information(body, entry, close, edit) {
    const draft = entry.draft;
    const line = (label, value) => el('div', { className: 'sch-info-row' },
      el('div', { className: 'muted sch-info-label' }, label), el('div', { className: 'sch-info-value' }, value));
    const status = lastRunLabel(entry);
    const sessionID = lastRunSessionID(entry);
    let runAction = null;
    if (status && startsNewSessions(entry)) {
      if (sessionID) runAction = button('Show recent sessions', () => { close(); sessionsOf = entry.id; render(); }, null, 'primary');
    } else if (status && sessionID) {
      runAction = button('Open session', () => { close(); ctx.openChat(findSession(sessionID)); }, null, 'primary');
      runAction.disabled = !findSession(sessionID);
    }
    const deleteButton = button('Delete', () => confirmDelete(entry, close), 'trash-2', 'danger');
    body.replaceChildren(
      el('div', { className: 'sch-sheet-body scroll' },
        line('Starts', formatDate(draft.startsAt, draft.timeZone)),
        line('Time zone', zoneLabel(draft.timeZone)),
        draft.recurrence ? line('Repeats', recurrenceLabel(draft.recurrence)) : null,
        draft.details ? el('div', { className: 'sch-pre' }, draft.details) : null,
        el('hr', { className: 'sch-divider' }),
        line('Agent', taskRuntime(draft).name),
        line('Model', draft.model ?? 'Agent default'),
        line('Thinking level', draft.thinking ?? 'Agent default'),
        line('Access', draft.permission ?? 'Agent default'),
        line('Project', projectName(draft.projectID)),
        line('Preferred device', machineName(draft.machineID)),
        draft.directory ? line('Directory', draft.directory) : null,
        draft.recurrence ? line('Session', sessionModeLabel(draft.newSessionEachRun)) : null,
        el('div', { className: 'sch-strong' }, 'Prompt'),
        el('div', { className: 'sch-pre' }, draft.prompt),
        status ? [
          el('hr', { className: 'sch-divider' }),
          line('Status', status),
          entry.state?.lastError ? el('div', { className: 'sch-error sch-pre' }, entry.state.lastError) : null,
          runAction ? el('div', { className: 'row' }, runAction) : null,
        ] : null,
        el('hr', { className: 'sch-divider' }),
        attribution(entry)),
      el('div', { className: 'row sch-footer' },
        deleteButton, el('div', { className: 'spacer' }), button('Edit', edit, null, 'primary')));
  }

  function confirmDelete(entry, closeSheet) {
    const series = entry.draft.recurrence != null;
    const message = el('div', { className: 'muted' }, 'Sessions that already ran will remain in your library.');
    const failure = el('div', { className: 'sch-error' });
    const body = el('div', { className: 'sch-confirm' }, message, failure);
    const d = dialog('Delete this task?', body);
    const closeConfirm = () => { open.delete(closeConfirm); d.close(); d.remove(); };
    open.add(closeConfirm);
    d.addEventListener('close', () => open.delete(closeConfirm));
    const run = async (occurrence) => {
      for (const b of body.querySelectorAll('button')) b.disabled = true;
      failure.textContent = '';
      try {
        await call('schedules.delete', withoutNulls({ id: entry.id, occurrence }));
        closeConfirm();
        closeSheet();
      } catch (error) {
        failure.textContent = error.message;
        for (const b of body.querySelectorAll('button')) b.disabled = false;
      }
      await reload().catch(() => {});
    };
    const actions = series
      ? [button('Delete first occurrence', () => run(0), null, 'danger'), button('Delete entire series', () => run(null), null, 'danger')]
      : [button('Delete task', () => run(null), null, 'danger')];
    body.append(el('div', { className: 'row sch-footer' },
      el('div', { className: 'spacer' }), button('Cancel', closeConfirm), actions));
  }

  function editor(body, entry, draft, close, cancelToInfo) {
    const original = entry?.draft ?? clone(draft);
    const isSeries = original.recurrence != null;
    let scope = 'series';
    let saving = false;
    let metadata = null;
    let loadingOptions = false;
    let optionsError = null;
    let optionsKey = '';
    let optionsTimer = null;
    let optionsRequest = 0;
    let closed = false;

    const errorLine = el('div', { className: 'sch-error' });
    const form = el('div', { className: 'sch-form' });
    const saveButton = button('Save', () => save(), null, 'primary');
    const cancelButton = button('Cancel', () => (entry ? cancelToInfo() : close()));

    const machine = () => draft.machineID || ctx.machineID || '';
    const catalogKey = () => [taskRuntime(draft).id, draft.machineID, draft.directory ?? '', draft.model ?? ''].join('|');

    function canSave() {
      const title = draft.title.trim();
      const prompt = draft.prompt.trim();
      return title !== '' && utf8(title) <= 4096 && utf8(draft.details) <= 65_536
        && prompt !== '' && utf8(prompt) <= 65_536 && Number.isFinite(draft.startsAt) && validZone(draft.timeZone)
        && (draft.recurrence == null || (Number.isInteger(draft.recurrence.interval)
          && draft.recurrence.interval >= 1 && draft.recurrence.interval <= 10_000))
        && (draft.directory == null || (draft.directory.startsWith('/') && !draft.directory.includes('\0')
          && utf8(draft.directory) <= 4096));
    }
    const refreshSave = () => {
      saveButton.disabled = saving || !canSave();
      cancelButton.disabled = saving;
    };

    const field = (label, control) => el('label', { className: 'sch-field' },
      el('span', { className: 'sch-field-label' }, label), control);
    const select = (label, value, options, onchange) => {
      const node = el('select', { className: 'sch-input', 'aria-label': label, onchange: () => onchange(node.value) },
        options.map(([id, text]) => el('option', { value: id, selected: id === value }, text)));
      node.value = value;
      return node;
    };
    const input = (label, value, oninput, attrs = {}) =>
      el('input', { className: 'sch-input', 'aria-label': label, placeholder: label, value, oninput: (e) => oninput(e.target.value), ...attrs });

    function setMachine(id) {
      draft.machineID = id;
      changeAgent(taskRuntime(draft).id);
    }
    function changeAgent(runtime) {
      draft.runtime = runtime;
      draft.model = null;
      draft.thinking = null;
      draft.permission = null;
      draft.directory = null;
      metadata = null;
      optionsError = null;
    }
    function setProject(id) {
      draft.projectID = id || null;
      const chosen = ctx.projects.find((p) => p.id === id);
      const devices = projectMachines(chosen);
      if (!chosen || devices.includes(machine())) return;
      const device = chosen.preferredMachineID ?? devices[0];
      if (device) setMachine(device);
    }

    const settings = el('div', { className: 'sch-form' });

    function renderSettings() {
      const picker = (label, key, choices) => {
        const value = draft[key] ?? '';
        const ids = choices.map((c) => c.id);
        const options = [['', 'Agent default'], ...choices.map((c) => [c.id, c.name || c.id])];
        if (value && !ids.includes(value)) options.push([value, value]);
        const node = select(label, value, options, (v) => {
          draft[key] = v || null;
          if (key === 'model') draft.thinking = null;
          scheduleOptions();
          renderSettings();
          refreshSave();
        });
        node.disabled = loadingOptions;
        return field(label, node);
      };
      const refresh = button('Refresh', () => loadOptions(true));
      refresh.disabled = loadingOptions;
      settings.replaceChildren(
        el('div', { className: 'row' },
          el('span', { className: 'sch-strong sch-small' }, 'Session settings'),
          el('div', { className: 'spacer' }),
          loadingOptions ? el('span', { className: 'muted sch-small' }, 'Loading…') : null,
          refresh),
        picker('Model', 'model', metadata?.models ?? []),
        picker('Thinking level', 'thinking', metadata?.thinkingLevels ?? []),
        picker('Access', 'permission', metadata?.permissionModes ?? []),
        optionsError ? el('div', { className: 'sch-error sch-small' }, optionsError) : null);
    }

    function scheduleOptions() {
      const key = catalogKey();
      if (key === optionsKey) return;
      loadOptions(false);
    }

    // The device's options for a new chat of the runtime, kept current while the sheet is open.
    let optionsSubscription = null;
    function closeOptions() {
      optionsSubscription?.close();
      optionsSubscription = null;
    }

    function loadOptions(force) {
      const key = catalogKey();
      if (!force && key === optionsKey) return;
      optionsKey = key;
      clearTimeout(optionsTimer);
      closeOptions();
      const request = ++optionsRequest;
      loadingOptions = true;
      optionsError = null;
      metadata = null;
      renderSettings();
      optionsTimer = setTimeout(async () => {
        const runtime = taskRuntime(draft);
        const apply = (configuration) => {
          if (request !== optionsRequest) return;
          metadata = configuration ?? null;
          optionsError = configuration ? null : `Start a chat with ${runtime.name} on this machine to see its options.`;
          loadingOptions = false;
          renderSettings();
        };
        try {
          const subscription = await subscribe('runtimes.options', { runtime: runtime.id }, apply, peer(draft.machineID),
            () => { if (request === optionsRequest) optionsSubscription = null; });
          if (request !== optionsRequest || closed) { subscription.close(); return; }
          optionsSubscription = subscription;
          apply(subscription.result);
        } catch (error) {
          if (request !== optionsRequest) return;
          optionsError = error.message;
          loadingOptions = false;
          renderSettings();
        }
      }, 400);
    }

    function renderForm() {
      const zone = validZone(draft.timeZone) ? draft.timeZone : 'UTC';
      const machineOptions = (() => {
        const project = ctx.projects.find((p) => p.id === draft.projectID);
        const ids = project ? projectMachines(project) : ctx.machines.map((m) => m.machine.id);
        if (!ids.includes(machine())) ids.push(machine());
        return ids.map((id) => [id, machineName(id)]);
      })();
      const projectOptions = [['', 'All projects'], ...ctx.projects.map((p) => [p.id, p.name])];
      if (draft.projectID && !ctx.projects.some((p) => p.id === draft.projectID)) {
        projectOptions.push([draft.projectID, 'Unavailable project']);
      }
      const structural = (fn) => (value) => { fn(value); renderForm(); refreshSave(); };

      const starts = el('input', {
        className: 'sch-input', type: 'datetime-local', 'aria-label': 'Starts', value: toWallInput(draft.startsAt, zone),
        oninput: (e) => { draft.startsAt = fromWallInput(e.target.value, zone); refreshSave(); },
      });
      const repeat = el('input', {
        type: 'checkbox', className: 'sch-switch', checked: draft.recurrence != null, 'aria-label': 'Repeat',
        onchange: (e) => structural(() => { draft.recurrence = e.target.checked ? { unit: 'week', interval: 1 } : null; })(),
      });
      const prompt = el('textarea', {
        className: 'sch-input sch-textarea-tall', 'aria-label': 'Scheduled task prompt', value: draft.prompt,
        oninput: (e) => { draft.prompt = e.target.value; refreshSave(); },
      });
      const details = el('textarea', {
        className: 'sch-input sch-textarea', placeholder: 'Optional description', 'aria-label': 'Description', rows: 3,
        value: draft.details, oninput: (e) => { draft.details = e.target.value; refreshSave(); },
      });

      form.replaceChildren(
        isSeries ? field('Apply changes to', el('div', { className: 'sch-segments', role: 'radiogroup' },
          [['series', 'Entire series'], ['firstOccurrence', 'Detach first occurrence']].map(([id, text]) =>
            el('button', {
              type: 'button', className: id === scope ? 'sch-segment sch-segment-on' : 'sch-segment',
              role: 'radio', 'aria-checked': String(id === scope),
              onclick: () => structural(() => {
                scope = id;
                draft.startsAt = original.startsAt;
                draft.recurrence = scope === 'series' ? clone(original.recurrence) : null;
              })(),
            }, text)))) : null,
        field('Title', input('Task title', draft.title, (v) => { draft.title = v; refreshSave(); })),
        field('Starts', starts),
        field('Time zone', select('Time zone', draft.timeZone, zones(draft.timeZone).map((z) => [z, zoneLabel(z)]),
          structural((v) => { draft.timeZone = v; }))),
        scope === 'series' ? el('label', { className: 'row sch-toggle' }, repeat, 'Repeat') : null,
        scope === 'series' && draft.recurrence ? el('div', { className: 'row' },
          el('span', {}, 'Every'),
          el('input', {
            className: 'sch-input sch-interval', type: 'number', min: 1, max: 10_000, step: 1, 'aria-label': 'Interval',
            value: String(draft.recurrence.interval),
            oninput: (e) => { draft.recurrence.interval = Number(e.target.value); refreshSave(); },
          }),
          select('Repeat unit', draft.recurrence.unit,
            UNITS.map((u) => [u, u[0].toUpperCase() + u.slice(1) + 's']), (v) => { draft.recurrence.unit = v; })) : null,
        field('Description', details),
        el('hr', { className: 'sch-divider' }),
        el('div', { className: 'sch-section-title' }, 'Session'),
        field('Project', select('Project', draft.projectID ?? '', projectOptions, structural(setProject))),
        field('Preferred device', select('Preferred device', machine(), machineOptions, structural(setMachine))),
        field('Agent', select('Agent', taskRuntime(draft).id, RUNTIMES.map((r) => [r.id, r.name]), structural(changeAgent))),
        field('Working directory', input('Working directory', draft.directory ?? '', (v) => {
          draft.directory = v === '' ? null : v;
          refreshSave();
          clearTimeout(optionsTimer);
          optionsTimer = setTimeout(scheduleOptions, 400);
        })),
        settings,
        draft.recurrence ? field('Send each occurrence to', select('Send each occurrence to',
          String(draft.newSessionEachRun), [['false', sessionModeLabel(false)], ['true', sessionModeLabel(true)]],
          (v) => { draft.newSessionEachRun = v === 'true'; })) : null,
        field('Prompt', prompt));
      renderSettings();
      scheduleOptions();
    }

    async function save() {
      if (saving || !canSave()) return;
      const detaching = scope === 'firstOccurrence';
      const next = clone(draft);
      next.details = next.details.trim();
      if (!next.machineID) next.machineID = ctx.machineID ?? '';
      if (!next.machineID) { errorLine.textContent = 'Not connected.'; return; }
      if (detaching) {
        next.sessionID = null;
        next.excluded = [];
        next.enabled = true;
      } else if (entry && (entry.draft.machineID !== next.machineID || entry.draft.runtime !== next.runtime)) {
        next.sessionID = null;
      }
      saving = true;
      saveButton.textContent = 'Saving…';
      refreshSave();
      errorLine.textContent = '';
      let failed = false;
      try {
        if (entry && detaching) {
          await call('schedules.save', { draft: withoutNulls(next) });
          await call('schedules.delete', { id: entry.id, occurrence: 0 });
        } else {
          await call('schedules.save', withoutNulls({ id: entry?.id, draft: withoutNulls(next) }));
        }
      } catch (error) {
        failed = true;
        errorLine.textContent = error.message;
      }
      saving = false;
      saveButton.textContent = 'Save';
      refreshSave();
      await reload().catch(() => {});
      if (!failed) close();
    }

    body.replaceChildren(
      el('div', { className: 'sch-sheet-body scroll' }, form, entry ? [el('hr', { className: 'sch-divider' }), attribution(entry)] : null, errorLine),
      el('div', { className: 'row sch-footer' }, el('div', { className: 'spacer' }), cancelButton, saveButton));
    renderForm();
    refreshSave();
    body.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); save(); }
    });
    return () => {
      closed = true;
      optionsRequest += 1;
      clearTimeout(optionsTimer);
      closeOptions();
    };
  }

  render();
  ensureSubscription();
  reload().catch(toast);

  return {
    update() {
      if (ctx.connected && !wasConnected) reload().catch(toast);
      wasConnected = ctx.connected;
      ensureSubscription();
      render();
    },
    destroy() {
      destroyed = true;
      clearTimeout(reloadTimer);
      subscription?.close();
      for (const close of [...open]) close();
    },
  };
}
