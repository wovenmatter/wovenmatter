// Databases: every machine's databases, by owner, as this machine's server
// lists them. Mirrors the Mac's DatabasesView (sources, list, create, copy to
// a device) and adds what a browser needs to work with one: its tables and
// rows, read-only queries, writes and deletion, all through the server.

import { el, icon, button, iconButton, toast, dialog } from './ui.js';
import { call, subscribe } from './client.js';

const PAGE = 100;
const PLATFORMS = { mac: 'Mac', linux: 'Linux', iphone: 'iPhone', ipad: 'iPad' };
const plural = (n) => `${n} ${n === 1 ? 'database' : 'databases'}`;
const quote = (name) => `"${name.replaceAll('"', '""')}"`;

/// Like the Mac's eventTime: the time today, the weekday this week, else the date.
function eventTime(ms) {
  const date = new Date(ms);
  const start = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  const days = Math.round((start(new Date()) - start(date)) / 86_400_000);
  if (days === 0) return date.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  if (days >= 1 && days <= 6) return date.toLocaleString(undefined, { weekday: 'long', hour: 'numeric', minute: '2-digit' });
  return date.toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' });
}

function freshness(db) {
  if (db.copiedAt == null) return db.offline ? 'Offline · Last synced snapshot' : 'Managed SQLite database';
  return `${db.offline ? 'Offline · ' : ''}Data updated ${eventTime(db.copiedAt)}`;
}

function formatBytes(bytes) {
  if (bytes == null) return null;
  if (bytes < 1024) return `${bytes} bytes`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

export function mountDatabases(root, ctx) {
  let databases = [];
  let listError = null;
  let refreshing = false;
  let refreshAgain = false;
  let loaded = false;
  let selectedSourceID = null;
  let selectedDatabaseID = null;
  let description = null;
  let describeError = null;
  let describing = false;
  let describedKey = '';
  let selectedTable = null;
  let offset = 0;
  let rows = null;
  let rowsError = null;
  let rowsRequest = 0;
  let describeRequest = 0;
  let subscription = null;
  let subscribing = false;
  let destroyed = false;
  let refreshTimer = null;
  let wasConnected = ctx.connected;
  let machinesKey = '';
  const open = new Set();

  // MARK: Sources

  function sources() {
    const thisMachine = ctx.machines.find((m) => m.isThisMachine);
    const source = (id, name, local, detail, online, platform) => {
      const owned = databases.filter((d) => d.machineID === id)
        .map((d) => ({ ...d, offline: !online }))
        .sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()) || (a.id < b.id ? -1 : 1));
      return {
        id, name, local, detail, online, platform, databases: owned,
        error: listError ?? (online ? null : `${name} is offline.`),
        allowsCreation: listError == null && online,
      };
    };
    const thisName = (platform) => (platform === 'mac' ? 'This Mac' : 'This machine');
    const ordered = [...ctx.machines].sort((a, b) => Number(b.isThisMachine) - Number(a.isThisMachine));
    const list = ordered.map((m) => {
      const platform = PLATFORMS[m.machine.platform] ?? m.machine.platform;
      return source(m.machine.id, m.machine.name, m.isThisMachine,
        m.isThisMachine ? `${platform} · ${thisName(m.machine.platform)}` : platform, m.online, m.machine.platform);
    });
    if (!thisMachine && ctx.machineID && ctx.connected && !list.some((s) => s.id === ctx.machineID)) {
      list.unshift(source(ctx.machineID, 'This machine', true, 'This machine', true, null));
    }
    const unknown = [...new Set(databases.map((d) => d.machineID))].filter((id) => !list.some((s) => s.id === id));
    return [...list, ...unknown.map((id) => source(id, id, false, '', false, null))];
  }
  const kindLabel = (s) => (s.local ? (s.platform === 'mac' ? 'This Mac' : 'This machine') : 'Other devices');

  const current = () => {
    const all = sources();
    const source = all.find((s) => s.id === selectedSourceID) ?? null;
    const database = source?.databases.find((d) => d.id === selectedDatabaseID) ?? null;
    return { all, source, database, writable: all.filter((s) => s.allowsCreation) };
  };

  function selectDefaultSource() {
    const all = sources();
    if (!all.some((s) => s.id === selectedSourceID)) {
      selectedSourceID = all[0]?.id ?? null;
      selectDatabase(null);
    } else if (selectedDatabaseID && !databases.some((d) => d.id === selectedDatabaseID)) {
      selectDatabase(null);
    }
  }

  // MARK: Reading

  async function refresh() {
    refreshAgain = true;
    if (refreshing) return;
    refreshing = true;
    renderHeader();
    try {
      while (refreshAgain && !destroyed) {
        refreshAgain = false;
        try {
          if (!ctx.connected) throw new Error('Not connected.');
          databases = await call('databases.list');
          listError = null;
        } catch (error) {
          databases = [];
          listError = error.message;
        }
      }
    } finally {
      refreshing = false;
    }
    if (destroyed) return;
    loaded = true;
    selectDefaultSource();
    render();
    const { database } = current();
    if (database && describedKey !== `${database.id}|${database.copyDigest ?? ''}`) describe();
  }
  const refreshSoon = () => {
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(() => refresh(), 150);
  };

  function selectDatabase(id) {
    if (id === selectedDatabaseID) return;
    selectedDatabaseID = id;
    description = null;
    describeError = null;
    describedKey = '';
    selectedTable = null;
    offset = 0;
    rows = null;
    rowsError = null;
    resetSQL();
    if (id) describe();
  }

  async function describe() {
    const database = databases.find((d) => d.id === selectedDatabaseID);
    if (!database) return;
    const request = ++describeRequest;
    describing = true;
    describedKey = `${database.id}|${database.copyDigest ?? ''}`;
    renderInspect();
    try {
      const result = await call('databases.describe', { databaseID: database.id });
      if (request !== describeRequest || destroyed) return;
      description = result;
      describeError = null;
      if (!result.tables.some((t) => t.name === selectedTable)) {
        selectedTable = result.tables[0]?.name ?? null;
        offset = 0;
      }
    } catch (error) {
      if (request !== describeRequest || destroyed) return;
      description = null;
      describeError = error.message;
    }
    describing = false;
    renderInspect();
    loadRows();
  }

  async function loadRows() {
    const request = ++rowsRequest;
    if (!selectedDatabaseID || !selectedTable) { rows = null; renderRows(); return; }
    rowsError = null;
    try {
      const result = await call('databases.query', {
        databaseID: selectedDatabaseID,
        sql: `SELECT * FROM ${quote(selectedTable)} LIMIT ${PAGE} OFFSET ${Math.max(0, offset)}`,
      });
      if (request !== rowsRequest || destroyed) return;
      rows = result;
    } catch (error) {
      if (request !== rowsRequest || destroyed) return;
      rows = null;
      rowsError = error.message;
    }
    renderRows();
  }

  function ensureSubscription() {
    if (subscription || subscribing || destroyed || !ctx.connected) return;
    subscribing = true;
    subscribe('library.subscribe', {}, (event) => {
      if (event?.tables?.includes('databases')) refreshSoon();
    }, undefined, () => { subscription = null; })
      .then((s) => {
        subscribing = false;
        if (destroyed) s.close();
        else subscription = s;
      })
      .catch(() => { subscribing = false; });
  }

  // MARK: Layout

  const headerEl = el('div', { className: 'db-header' });
  const sourcesEl = el('div', { className: 'scroll db-sources' });
  const sourceHeaderEl = el('div', { className: 'db-source-header' });
  const bannerEl = el('div', { className: 'db-banner' });
  const listEl = el('div', { className: 'scroll db-list' });
  const barEl = el('div', { className: 'db-bar' });
  const tablesEl = el('div', { className: 'db-tables' });
  const rowsEl = el('div', { className: 'db-rows' });
  const sqlEl = el('div', { className: 'db-sql' });
  const inspectEl = el('div', { className: 'scroll db-inspect' }, tablesEl, rowsEl, sqlEl);
  const detailEl = el('div', { className: 'db-detail' }, barEl, inspectEl);
  const mainEl = el('div', { className: 'db-main' }, sourceHeaderEl, bannerEl, listEl, detailEl);
  root.replaceChildren(el('div', { className: 'page db-page' },
    headerEl, el('div', { className: 'db-body' }, sourcesEl, mainEl)));

  function render() {
    renderHeader();
    renderSources();
    renderMain();
  }

  function renderHeader() {
    const { source } = current();
    const reload = iconButton('Refresh databases', 'rotate-ccw', () => refresh());
    reload.disabled = refreshing;
    reload.title = 'Refresh databases';
    reload.classList.toggle('db-spinning', refreshing);
    const create = button('New database', () => beginCreate(), 'plus', 'primary');
    create.disabled = !source?.allowsCreation;
    create.title = source?.allowsCreation
      ? 'Create a database owned by this machine.' : 'Connect the owning device to create a database.';
    headerEl.replaceChildren(
      el('div', { className: 'db-tile' }, icon('database', 18)),
      el('h1', { className: 'db-title' }, 'Databases'),
      el('div', { className: 'spacer' }), reload, create);
  }

  function renderSources() {
    const scrollTop = sourcesEl.scrollTop;
    const all = sources();
    sourcesEl.replaceChildren(...all.map((s) => {
      const count = s.error == null ? plural(s.databases.length)
        : s.databases.length === 0 ? 'Unavailable' : `Offline · ${plural(s.databases.length)}`;
      return el('button', {
        className: s.id === selectedSourceID ? 'db-source db-source-on' : 'db-source',
        'aria-pressed': String(s.id === selectedSourceID),
        onclick: () => { selectedSourceID = s.id; selectDatabase(null); render(); },
      },
      el('span', { className: 'muted db-source-icon' }, icon(s.local ? 'monitor' : 'container', 15)),
      el('span', { className: 'db-source-text' },
        el('span', { className: 'db-ellipsis' }, s.name),
        el('span', { className: s.error == null ? 'muted db-caption' : 'db-caption db-warning' }, count)));
    }));
    sourcesEl.scrollTop = scrollTop;
  }

  function emptyState(iconName, title, text, action) {
    return el('div', { className: 'empty db-empty' },
      el('span', { className: 'muted' }, icon(iconName, 22)),
      el('div', { className: 'db-empty-title' }, title),
      el('div', { className: 'muted' }, text),
      action);
  }

  function renderMain() {
    const { source, database } = current();
    const scrollTop = listEl.scrollTop;
    if (!source) {
      listEl.classList.remove('db-list-short');
      sourceHeaderEl.hidden = true;
      bannerEl.hidden = true;
      detailEl.hidden = true;
      listEl.replaceChildren(loaded || !ctx.connected
        ? emptyState('triangle-alert', 'No database location', ctx.connected ? 'Choose an available device.' : 'Not connected.')
        : el('div', { className: 'muted db-pad' }, 'Loading…'));
      return;
    }
    sourceHeaderEl.hidden = false;
    sourceHeaderEl.replaceChildren(
      el('div', { className: 'db-source-heading' },
        el('div', { className: 'db-source-name' }, source.name),
        source.detail ? el('div', { className: 'muted db-small db-ellipsis' }, source.detail) : null),
      el('div', { className: 'spacer' }),
      el('span', { className: 'muted db-badge' }, kindLabel(source)));

    bannerEl.hidden = !(source.error && source.databases.length);
    bannerEl.title = source.error ?? '';
    bannerEl.replaceChildren(icon('triangle-alert', 13), 'Owner offline. Showing the last complete synced data.');

    if (source.error && source.databases.length === 0) {
      listEl.replaceChildren(emptyState('triangle-alert', 'Databases unavailable', source.error,
        button('Refresh', () => refresh())));
    } else if (source.databases.length === 0) {
      listEl.replaceChildren(emptyState('database', 'No databases yet',
        source.allowsCreation ? 'Create a managed database owned by this machine.' : 'Connect the device to create a database.',
        source.allowsCreation ? button('New database', () => beginCreate(), null, 'primary') : null));
    } else {
      listEl.replaceChildren(el('div', { className: 'db-rows-list' }, source.databases.map((db) =>
        el('button', {
          className: db.id === selectedDatabaseID ? 'db-row db-row-on' : 'db-row',
          'aria-pressed': String(db.id === selectedDatabaseID),
          onclick: () => { selectDatabase(db.id); renderMain(); },
        },
        el('span', { className: 'db-row-icon' }, icon('database', 17)),
        el('span', { className: 'db-row-text' },
          el('span', { className: 'db-row-name db-ellipsis' }, db.name),
          el('span', { className: db.offline ? 'db-caption db-warning' : 'muted db-caption' }, freshness(db)),
          db.description ? el('span', { className: 'muted db-caption db-ellipsis' }, db.description) : null),
        el('span', { className: 'spacer' }),
        db.id === selectedDatabaseID ? el('span', { className: 'db-check' }, icon('circle-check', 16)) : null))));
      listEl.scrollTop = scrollTop;
    }
    listEl.classList.toggle('db-list-short', Boolean(database));
    detailEl.hidden = !database;
    if (database) renderDetail(database);
  }

  function renderDetail(database) {
    const { writable } = current();
    const copy = button('Copy to device…', () => beginCopy(database), 'copy');
    copy.disabled = writable.length === 0 || (database.offline && database.copyDigest == null);
    copy.title = writable.length === 0 ? 'Connect a destination device to create a copy.'
      : 'Create an independent database. Existing artifact links keep using the original.';
    const remove = button('Delete…', () => confirmDelete(database), 'trash-2', 'danger');
    remove.disabled = database.offline;
    remove.title = database.offline ? 'Connect the owning device to delete it.' : 'Delete it on its owner and from every library.';
    const size = formatBytes(database.copySize);
    barEl.replaceChildren(
      el('div', { className: 'db-bar-text' },
        el('div', { className: 'db-bar-name db-ellipsis' }, database.name),
        el('div', { className: database.offline ? 'db-caption db-warning db-ellipsis' : 'muted db-caption db-ellipsis' },
          [freshness(database), size].filter(Boolean).join(' · '))),
      el('div', { className: 'spacer' }), copy, remove);
    renderInspect();
    renderSQLControls();
  }

  function renderInspect() {
    if (!selectedDatabaseID) return;
    let content;
    if (describeError) {
      content = [el('div', { className: 'db-error' }, describeError), button('Try again', () => describe())];
    } else if (!description) {
      content = el('div', { className: 'muted db-small' }, describing ? 'Reading tables…' : '');
    } else if (description.tables.length === 0) {
      content = el('div', { className: 'muted db-small' }, 'No tables yet. Agents create and update tables through Woven Matter’s database tools, or run SQL below.');
    } else {
      content = el('div', { className: 'db-chips', role: 'tablist' }, description.tables.map((t) =>
        el('button', {
          className: t.name === selectedTable ? 'db-chip db-chip-on' : 'db-chip', role: 'tab',
          'aria-selected': String(t.name === selectedTable),
          onclick: () => { selectedTable = t.name; offset = 0; rows = null; renderInspect(); loadRows(); },
        }, el('span', {}, t.name), el('span', { className: 'muted' }, String(t.rowCount)))));
    }
    tablesEl.replaceChildren(
      el('div', { className: 'row' },
        el('span', { className: 'db-section' }, 'Tables'),
        description?.fromCopy ? el('span', { className: 'muted db-caption' }, 'From the latest synced copy') : null),
      content);
    renderRows();
  }

  function grid(result) {
    if (result.columns.length === 0) return el('div', { className: 'muted db-small' }, 'No columns.');
    const types = new Map((description?.tables.find((t) => t.name === selectedTable)?.columns ?? []).map((c) => [c.name, c.type]));
    return el('div', { className: 'db-grid-wrap' }, el('table', { className: 'db-grid' },
      el('thead', {}, el('tr', {}, result.columns.map((c) => el('th', { title: types.get(c) ?? '' },
        el('span', {}, c), types.get(c) ? el('span', { className: 'muted db-type' }, types.get(c)) : null)))),
      el('tbody', {}, result.rows.length === 0
        ? el('tr', {}, el('td', { className: 'muted', colSpan: result.columns.length }, 'No rows.'))
        : result.rows.map((row) => el('tr', {}, row.map((value) => el('td', { title: value }, value)))))));
  }

  function renderRows() {
    const table = description?.tables.find((t) => t.name === selectedTable);
    if (!selectedDatabaseID || !table) { rowsEl.replaceChildren(); return; }
    const total = Number(table.rowCount);
    const shown = rows?.rows.length ?? 0;
    const previous = button('Previous', () => { offset = Math.max(0, offset - PAGE); loadRows(); });
    previous.disabled = offset === 0;
    const next = button('Next', () => { offset += PAGE; loadRows(); });
    next.disabled = shown < PAGE || offset + shown >= total;
    rowsEl.replaceChildren(
      el('div', { className: 'row' },
        el('span', { className: 'db-section' }, table.name),
        el('span', { className: 'muted db-caption' }, table.columns.map((c) => c.type ? `${c.name} ${c.type}` : c.name).join(', ')),
        el('div', { className: 'spacer' }),
        el('span', { className: 'muted db-caption' }, shown ? `${offset + 1}–${offset + shown} of ${total}` : `${total} rows`),
        previous, next),
      rowsError ? el('div', { className: 'db-error' }, rowsError)
        : rows ? grid(rows) : el('div', { className: 'muted db-small' }, 'Reading rows…'));
  }

  // The SQL editor is built once so typing survives every redraw around it.
  const sqlInput = el('textarea', {
    className: 'db-input db-code', rows: 4, spellcheck: false, 'aria-label': 'SQL',
    placeholder: 'SELECT * FROM … — or a change such as INSERT, UPDATE, DELETE, CREATE TABLE',
    oninput: () => renderSQLControls(),
    onkeydown: (e) => {
      if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); runSQL(e.shiftKey ? 'execute' : 'query'); }
    },
  });
  const queryButton = button('Run query', () => runSQL('query'), null, 'primary');
  const executeButton = button('Run change', () => runSQL('execute'));
  const sqlResultEl = el('div', { className: 'db-sql-result' });
  let sqlRunning = false;
  sqlEl.append(
    el('div', { className: 'row' },
      el('span', { className: 'db-section' }, 'SQL'),
      el('span', { className: 'muted db-caption' }, 'Queries read only. A change runs as one transaction on the owner.')),
    sqlInput,
    el('div', { className: 'row' }, el('div', { className: 'spacer' }), executeButton, queryButton),
    sqlResultEl);

  function resetSQL() {
    sqlInput.value = '';
    sqlResultEl.replaceChildren();
  }

  function renderSQLControls() {
    const database = databases.find((d) => d.id === selectedDatabaseID);
    const empty = sqlInput.value.trim() === '';
    const offline = !current().source?.online;
    queryButton.disabled = sqlRunning || empty;
    executeButton.disabled = sqlRunning || empty || offline || !database;
    executeButton.title = offline ? 'Connect the owning device to change it.' : 'Run SQL that changes the database (⇧⌘↩)';
    queryButton.title = 'Run one read-only statement (⌘↩)';
  }

  async function runSQL(kind) {
    const databaseID = selectedDatabaseID;
    const sql = sqlInput.value.trim();
    if (!databaseID || !sql || sqlRunning) return;
    if (kind === 'execute' && executeButton.disabled) return;
    sqlRunning = true;
    renderSQLControls();
    sqlResultEl.replaceChildren(el('div', { className: 'muted db-small' }, 'Running…'));
    try {
      if (kind === 'query') {
        const result = await call('databases.query', { databaseID, sql });
        if (databaseID !== selectedDatabaseID) return;
        sqlResultEl.replaceChildren(
          el('div', { className: 'muted db-caption' },
            `${result.rows.length} ${result.rows.length === 1 ? 'row' : 'rows'}${result.fromCopy ? ' · from the latest synced copy' : ''}`),
          grid(result));
      } else {
        const result = await call('databases.execute', { databaseID, sql });
        if (databaseID !== selectedDatabaseID) return;
        sqlResultEl.replaceChildren(el('div', { className: 'db-success' },
          `Done. ${result.changes} ${Number(result.changes) === 1 ? 'row' : 'rows'} changed.`));
        const index = databases.findIndex((d) => d.id === result.database.id);
        if (index >= 0) databases[index] = result.database;
        renderMain();
        describe();
      }
    } catch (error) {
      if (databaseID === selectedDatabaseID) sqlResultEl.replaceChildren(el('div', { className: 'db-error' }, error.message));
    } finally {
      sqlRunning = false;
      renderSQLControls();
    }
  }

  // MARK: Sheets

  function track(d) {
    open.add(d);
    d.addEventListener('close', () => open.delete(d));
    return () => { d.close(); d.remove(); open.delete(d); };
  }

  function nameInput(value, onEnter) {
    return el('input', {
      className: 'db-input', placeholder: 'Database name', 'aria-label': 'Database name', value,
      maxLength: 128, autofocus: true,
      onkeydown: (e) => { if (e.key === 'Enter') { e.preventDefault(); onEnter(); } },
    });
  }

  function beginCreate() {
    const { source } = current();
    if (!source?.allowsCreation) return;
    const machineID = source.id;
    const error = el('div', { className: 'db-error' });
    let creating = false;
    const create = async () => {
      const name = input.value.trim();
      if (creating || !name) return;
      creating = true;
      sync();
      error.textContent = '';
      try {
        const database = await call('databases.create', { name, description: '', machineID });
        closeSheet();
        await refresh();
        selectedSourceID = machineID;
        selectDatabase(database.id);
        render();
      } catch (e) {
        error.textContent = e.message;
      } finally {
        creating = false;
        sync();
      }
    };
    const input = nameInput('', create);
    const createButton = button('Create', create, null, 'primary');
    const cancel = button('Cancel', () => closeSheet());
    const sync = () => {
      createButton.disabled = creating || input.value.trim() === '';
      createButton.textContent = creating ? 'Creating…' : 'Create';
      cancel.disabled = creating;
    };
    input.addEventListener('input', sync);
    const body = el('div', { className: 'db-sheet' },
      el('div', { className: 'muted db-small' }, `Create in ${source.name}.`),
      input,
      el('div', { className: 'muted db-caption' }, 'Agents create and update tables through Woven Matter’s database tools.'),
      error,
      el('div', { className: 'row' }, el('div', { className: 'spacer' }), cancel, createButton));
    const closeSheet = track(dialog('New database', body));
    sync();
    input.focus();
  }

  function beginCopy(database) {
    const { writable } = current();
    if (writable.length === 0) return;
    const error = el('div', { className: 'db-error' });
    let copying = false;
    const destination = el('select', { className: 'db-input', 'aria-label': 'Destination device' },
      writable.map((s) => el('option', { value: s.id }, s.name)));
    destination.value = (writable.find((s) => s.id !== database.machineID) ?? writable[0]).id;
    const copy = async () => {
      const name = input.value.trim();
      const machineID = destination.value;
      if (copying || !name || !machineID) return;
      copying = true;
      sync();
      error.textContent = '';
      try {
        const created = await call('databases.create', { name, description: database.description ?? '', machineID, copyOf: database.id });
        closeSheet();
        await refresh();
        selectedSourceID = machineID;
        selectDatabase(created.id);
        render();
      } catch (e) {
        error.textContent = e.message;
      } finally {
        copying = false;
        sync();
      }
    };
    const input = nameInput(`${database.name} copy`, copy);
    const copyButton = button('Copy', copy, null, 'primary');
    const cancel = button('Cancel', () => closeSheet());
    const sync = () => {
      copyButton.disabled = copying || input.value.trim() === '' || !destination.value;
      copyButton.textContent = copying ? 'Copying…' : 'Copy';
      cancel.disabled = copying;
    };
    input.addEventListener('input', sync);
    const body = el('div', { className: 'db-sheet' },
      el('div', { className: 'muted db-small' },
        `Create an independent copy of ${database.name}. Existing artifact links keep using the original database.`),
      database.offline ? el('div', { className: 'db-warning db-small' },
        'The owner is offline. This copy uses the last complete synced snapshot.') : null,
      el('div', { className: 'muted db-caption' }, freshness(database)),
      el('label', { className: 'db-field' }, el('span', { className: 'db-small' }, 'Destination device'), destination),
      input,
      error,
      el('div', { className: 'row' }, el('div', { className: 'spacer' }), cancel, copyButton));
    const closeSheet = track(dialog('Copy to Device', body));
    sync();
    input.focus();
    input.select();
  }

  function confirmDelete(database) {
    const error = el('div', { className: 'db-error' });
    let deleting = false;
    const remove = async () => {
      if (deleting) return;
      deleting = true;
      sync();
      error.textContent = '';
      try {
        await call('databases.delete', { databaseID: database.id });
        closeSheet();
        if (selectedDatabaseID === database.id) selectDatabase(null);
        await refresh();
      } catch (e) {
        error.textContent = e.message;
      } finally {
        deleting = false;
        sync();
      }
    };
    const deleteButton = button('Delete', remove, 'trash-2', 'danger');
    const cancel = button('Cancel', () => closeSheet());
    const sync = () => {
      deleteButton.disabled = deleting;
      cancel.disabled = deleting;
    };
    const body = el('div', { className: 'db-sheet' },
      el('div', { className: 'db-small' },
        `${database.name} is deleted on its owner and from every library. Notes and apps that link to it can no longer read it.`),
      error,
      el('div', { className: 'row' }, el('div', { className: 'spacer' }), cancel, deleteButton));
    const closeSheet = track(dialog(`Delete ${database.name}?`, body));
  }

  // MARK: Lifecycle

  const machinesSignature = () => ctx.machines.map((m) => `${m.machine.id}:${m.online}:${m.machine.name}`).join(',');
  machinesKey = machinesSignature();
  render();
  ensureSubscription();
  refresh().catch(toast);

  return {
    update() {
      const key = machinesSignature();
      const reconnected = ctx.connected && !wasConnected;
      wasConnected = ctx.connected;
      ensureSubscription();
      if (reconnected || key !== machinesKey) {
        machinesKey = key;
        refresh().catch(toast);
      } else {
        selectDefaultSource();
        render();
      }
    },
    destroy() {
      destroyed = true;
      clearTimeout(refreshTimer);
      subscription?.close();
      for (const d of open) { d.close(); d.remove(); }
    },
  };
}
