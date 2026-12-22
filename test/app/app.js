'use strict';

const REQUEST_HEADERS = [
  'ID_Solicitud_RLM', 'CSI', 'Tech_Stack', 'Componente', 'Jenkins_Job',
  'Ambiente', 'Tipo_Ambiente', 'Servidor_Pivote', 'OS_Pivote',
  'Destino_Real', 'Destino_OS', 'Proyecto (OSE)', 'FID', 'FID_Grupo'
];

const state = {
  requestRows: [],
  auditRows: [],
  requestFileName: '',
  auditFileName: '',
  requestMatches: [],
  auditMatches: [],
  requestPage: 1,
  auditPage: 1,
  requestPageSize: 50,
  auditPageSize: 50,
  requestCounts: { stack: new Map(), environment: new Map() },
  auditCounts: new Map(),
  requestHeaders: REQUEST_HEADERS.slice(),
  auditHeaders: ['request_id', 'estado']
};

const $ = (id) => document.getElementById(id);
const formatCount = (value) => Number(value || 0).toLocaleString('es-CO');
const escapeCsv = (value) => '"' + String(value == null ? '' : value).replace(/"/g, '""') + '"';

function toast(message, type = 'success') {
  const node = document.createElement('div');
  node.className = `toast ${type}`;
  node.textContent = message;
  $('toastRegion').appendChild(node);
  window.setTimeout(() => node.remove(), 5000);
}

function setLoadProgress(percent, message) {
  $('loadProgressWrap').classList.remove('hidden');
  $('loadProgressBar').style.width = `${Math.max(0, Math.min(100, percent || 0))}%`;
  $('loadProgressText').textContent = message;
}

function hideLoadProgress() {
  $('loadProgressWrap').classList.add('hidden');
}

function updateLoadStatus(message, kind = 'idle') {
  const el = $('loadStatus');
  el.textContent = message;
  el.className = `status-pill ${kind}`;
}

function updateFileInfo(id, label, loaded, fileName) {
  const el = $(id);
  el.classList.toggle('loaded', Boolean(loaded));
  el.innerHTML = '';
  const dot = document.createElement('span');
  dot.className = 'file-dot';
  const text = document.createElement('span');
  text.textContent = loaded ? `${label}: ${fileName}` : `${label}: no cargado`;
  el.append(dot, text);
}

function countMapAdd(map, key) {
  const value = String(key || '').trim() || '(Sin dato)';
  map.set(value, (map.get(value) || 0) + 1);
}

function addSelectOptions(selectId, values) {
  const select = $(selectId);
  const current = select.value;
  select.innerHTML = '<option value="">Todos</option>';
  Array.from(values).sort((a, b) => a.localeCompare(b, 'es', { sensitivity: 'base' })).forEach((value) => {
    const option = document.createElement('option');
    option.value = value;
    option.textContent = value;
    select.appendChild(option);
  });
  if (Array.from(values).includes(current)) select.value = current;
}

/*
 * CSV streaming reader. It handles quoted commas, escaped quotes and
 * quoted line breaks without loading the complete file text into memory.
 */
async function readCsvStream(file, onRecord, onProgress) {
  if (!file || typeof file.stream !== 'function') {
    throw new Error('Este navegador no ofrece lectura streaming de archivos. Utiliza una versión actual de Edge o Chrome.');
  }

  const reader = file.stream().getReader();
  const decoder = new TextDecoder('utf-8');
  let field = '';
  let fields = [];
  let inQuotes = false;
  let quotePending = false;
  let bytesRead = 0;
  let rowCount = 0;

  const emitRecord = () => {
    fields.push(field.replace(/\r$/, ''));
    field = '';
    if (fields.length && fields[0]) fields[0] = fields[0].replace(/^\uFEFF/, '');
    onRecord(fields);
    fields = [];
    rowCount++;
  };

  try {
    while (true) {
      const result = await reader.read();
      if (result.done) break;
      bytesRead += result.value.byteLength;
      const chunk = decoder.decode(result.value, { stream: true });

      for (let i = 0; i < chunk.length; i++) {
        const ch = chunk[i];

        if (quotePending) {
          if (ch === '"') {
            field += '"';
            quotePending = false;
            continue;
          }
          inQuotes = false;
          quotePending = false;
        }

        if (inQuotes) {
          if (ch === '"') quotePending = true;
          else field += ch;
          continue;
        }

        if (ch === '"' && field.length === 0) {
          inQuotes = true;
        } else if (ch === ',') {
          fields.push(field);
          field = '';
        } else if (ch === '\n') {
          emitRecord();
        } else {
          field += ch;
        }
      }

      if (onProgress) onProgress(file.size ? (bytesRead / file.size) * 100 : 100, rowCount);
      // Yield to the browser between stream chunks so progress and UI remain responsive.
      await new Promise((resolve) => window.setTimeout(resolve, 0));
    }

    const tail = decoder.decode();
    if (tail) {
      for (let i = 0; i < tail.length; i++) {
        const ch = tail[i];
        if (quotePending) {
          if (ch === '"') { field += '"'; quotePending = false; continue; }
          inQuotes = false; quotePending = false;
        }
        if (inQuotes) {
          if (ch === '"') quotePending = true;
          else field += ch;
        } else if (ch === ',') {
          fields.push(field); field = '';
        } else if (ch === '\n') {
          emitRecord();
        } else {
          field += ch;
        }
      }
    }

    // A quote at EOF is the closing quote of the final field.
    if (quotePending) { quotePending = false; inQuotes = false; }
    if (field.length > 0 || fields.length > 0) emitRecord();
    if (onProgress) onProgress(100, rowCount);
    return rowCount;
  } catch (error) {
    try { await reader.cancel(); } catch (_) { /* no-op */ }
    throw error;
  } finally {
    reader.releaseLock();
  }
}

function validateRequestHeader(headers) {
  const normalized = headers.map((h) => String(h || '').trim());
  const indexes = REQUEST_HEADERS.map((expected) => normalized.findIndex((h) => h.toLowerCase() === expected.toLowerCase()));
  if (indexes.some((index) => index < 0)) {
    throw new Error('El CSV de solicitudes no contiene los 14 encabezados esperados. Verifica que sea solicitudes_consolidada.csv.');
  }
  return indexes;
}

async function loadRequestsFile(file) {
  const newRows = [];
  const stackCounts = new Map();
  const environmentCounts = new Map();
  let indexes = null;
  let headerSeen = false;

  updateLoadStatus('Cargando solicitudes...', 'running');
  setLoadProgress(0, `Leyendo ${file.name}...`);

  await readCsvStream(file, (record) => {
    if (!headerSeen) {
      indexes = validateRequestHeader(record);
      headerSeen = true;
      return;
    }
    if (record.length < REQUEST_HEADERS.length) return;
    const row = indexes.map((index) => record[index] || '');
    newRows.push(row);
    countMapAdd(stackCounts, row[2]);
    countMapAdd(environmentCounts, row[5]);
  }, (percent, records) => {
    setLoadProgress(percent, `${formatCount(records)} filas leídas · ${Math.round(percent)}%`);
  });

  if (!headerSeen) throw new Error('El CSV de solicitudes está vacío.');
  state.requestRows = newRows;
  state.requestCounts.stack = stackCounts;
  state.requestCounts.environment = environmentCounts;
  state.requestFileName = file.name;
  state.requestPage = 1;
  addSelectOptions('techStackFilter', stackCounts.keys());
  addSelectOptions('ambienteFilter', environmentCounts.keys());
  addSelectOptions('tipoAmbienteFilter', new Set(newRows.map((r) => r[6] || '(Sin dato)')));
  updateFileInfo('requestsFileInfo', 'Solicitudes', true, file.name);
  renderRequestDashboard();
  renderRequests();
}

async function loadAuditFile(file) {
  const newRows = [];
  const counts = new Map();
  let idIndex = -1;
  let stateIndex = -1;
  let headerSeen = false;

  updateLoadStatus('Cargando auditoría...', 'running');
  setLoadProgress(0, `Leyendo ${file.name}...`);

  await readCsvStream(file, (record) => {
    if (!headerSeen) {
      const headers = record.map((h) => String(h || '').trim().toLowerCase());
      idIndex = headers.indexOf('request_id');
      stateIndex = headers.indexOf('estado');
      if (idIndex < 0 || stateIndex < 0) {
        throw new Error('El CSV de auditoría debe contener request_id y estado.');
      }
      headerSeen = true;
      return;
    }
    if (record.length <= Math.max(idIndex, stateIndex)) return;
    const row = [record[idIndex] || '', record[stateIndex] || ''];
    newRows.push(row);
    countMapAdd(counts, row[1]);
  }, (percent, records) => {
    setLoadProgress(percent, `${formatCount(records)} filas leídas · ${Math.round(percent)}%`);
  });

  if (!headerSeen) throw new Error('El CSV de auditoría está vacío.');
  state.auditRows = newRows;
  state.auditCounts = counts;
  state.auditFileName = file.name;
  state.auditPage = 1;
  addSelectOptions('auditStatusFilter', counts.keys());
  updateFileInfo('auditFileInfo', 'Auditoría', true, file.name);
  renderAuditDashboard();
  renderAudit();
}

async function handleFileSelection(files) {
  const selected = Array.from(files || []);
  if (!selected.length) return;

  const requestFile = selected.find((file) => file.name.toLowerCase() === 'solicitudes_consolidada.csv');
  const auditFile = selected.find((file) => file.name.toLowerCase() === 'auditoria_consolidada.csv');
  const unrecognized = selected.filter((file) => file !== requestFile && file !== auditFile);
  if (!requestFile && !auditFile) {
    toast('Selecciona solicitudes_consolidada.csv y/o auditoria_consolidada.csv.', 'warning');
    return;
  }
  if (unrecognized.length) toast(`Se ignoraron ${unrecognized.length} archivo(s) con nombre no reconocido.`, 'warning');

  $('selectFilesBtn').disabled = true;
  try {
    if (requestFile) await loadRequestsFile(requestFile);
    if (auditFile) await loadAuditFile(auditFile);
    updateLoadStatus('Datos cargados', 'completed');
    setLoadProgress(100, 'Carga completada');
    toast('Archivos cargados correctamente.', 'success');
  } catch (error) {
    updateLoadStatus('Error de lectura', 'failed');
    toast(error.message, 'error');
  } finally {
    $('selectFilesBtn').disabled = false;
    window.setTimeout(hideLoadProgress, 1800);
    $('dataFiles').value = '';
  }
}

function renderDistribution(containerId, map, limit = 8) {
  const container = $(containerId);
  container.innerHTML = '';
  const entries = Array.from(map.entries()).sort((a, b) => b[1] - a[1]).slice(0, limit);
  if (!entries.length) {
    const empty = document.createElement('p');
    empty.className = 'muted small';
    empty.textContent = 'Sin datos disponibles.';
    container.appendChild(empty);
    return;
  }
  const max = entries[0][1] || 1;
  entries.forEach(([name, count]) => {
    const row = document.createElement('div');
    row.className = 'dist-row';
    const top = document.createElement('div');
    top.className = 'dist-top';
    const label = document.createElement('span');
    label.className = 'dist-name';
    label.textContent = name;
    const value = document.createElement('strong');
    value.textContent = formatCount(count);
    top.append(label, value);
    const track = document.createElement('div');
    track.className = 'dist-track';
    const fill = document.createElement('div');
    fill.className = 'dist-fill';
    fill.style.width = `${Math.max(2, (count / max) * 100)}%`;
    track.appendChild(fill);
    row.append(top, track);
    container.appendChild(row);
  });
}

function renderRequestDashboard() {
  const rows = state.requestRows;
  $('kpiRequests').textContent = formatCount(rows.length);
  $('kpiRequestsFoot').textContent = state.requestFileName || 'Registros estructurados';
  const topStack = Array.from(state.requestCounts.stack.entries()).sort((a, b) => b[1] - a[1])[0];
  const topEnvironment = Array.from(state.requestCounts.environment.entries()).sort((a, b) => b[1] - a[1])[0];
  $('kpiStack').textContent = topStack ? topStack[0] : '—';
  $('kpiStackFoot').textContent = topStack ? `${formatCount(topStack[1])} solicitudes` : 'Distribución por stack';
  $('kpiEnvironment').textContent = topEnvironment ? topEnvironment[0] : '—';
  $('kpiEnvironmentFoot').textContent = topEnvironment ? `${formatCount(topEnvironment[1])} solicitudes` : 'Distribución por ambiente';
  renderDistribution('stackDistribution', state.requestCounts.stack);
  renderDistribution('environmentDistribution', state.requestCounts.environment);
}

function renderAuditDashboard() {
  $('kpiAudits').textContent = formatCount(state.auditRows.length);
  $('kpiAuditFoot').textContent = state.auditFileName || 'Solicitudes auditadas';
  const container = $('auditDistribution');
  container.innerHTML = '';
  const entries = Array.from(state.auditCounts.entries()).sort((a, b) => b[1] - a[1]);
  if (!entries.length) {
    container.innerHTML = '<p class="muted small">Sin datos disponibles.</p>';
    return;
  }
  entries.forEach(([name, count]) => {
    const row = document.createElement('div');
    row.className = 'status-dist-row';
    const dot = document.createElement('span');
    dot.className = `status-dot status-${name.toLowerCase().replace(/[^a-z0-9]+/g, '-')}`;
    const top = document.createElement('div');
    top.className = 'dist-top';
    const label = document.createElement('span');
    label.className = 'dist-name';
    label.textContent = name;
    const value = document.createElement('strong');
    value.textContent = formatCount(count);
    top.append(label, value);
    row.append(dot, top);
    container.appendChild(row);
  });
}

function getRequestFilters() {
  return {
    query: $('requestSearch').value.trim().toLowerCase(),
    stack: $('techStackFilter').value,
    environment: $('ambienteFilter').value,
    environmentType: $('tipoAmbienteFilter').value,
    csi: $('csiFilter').value.trim().toLowerCase(),
    requestId: $('requestIdFilter').value.trim().toLowerCase()
  };
}

function applyRequestFilters() {
  const f = getRequestFilters();
  const matches = [];
  for (let i = 0; i < state.requestRows.length; i++) {
    const row = state.requestRows[i];
    if (f.stack && row[2] !== f.stack) continue;
    if (f.environment && row[5] !== f.environment) continue;
    if (f.environmentType && row[6] !== f.environmentType) continue;
    if (f.csi && !String(row[1]).toLowerCase().includes(f.csi)) continue;
    if (f.requestId && !String(row[0]).toLowerCase().includes(f.requestId)) continue;
    if (f.query) {
      let found = false;
      for (let j = 0; j < row.length; j++) {
        if (String(row[j] || '').toLowerCase().includes(f.query)) { found = true; break; }
      }
      if (!found) continue;
    }
    matches.push(i);
  }
  state.requestMatches = matches;
}

function renderRequests() {
  applyRequestFilters();
  const matches = state.requestMatches;
  const pageSize = state.requestPageSize;
  const totalPages = Math.max(1, Math.ceil(matches.length / pageSize));
  state.requestPage = Math.max(1, Math.min(state.requestPage, totalPages));
  const start = (state.requestPage - 1) * pageSize;
  const pageIndexes = matches.slice(start, start + pageSize);
  const body = $('requestsBody');
  body.innerHTML = '';

  if (!pageIndexes.length) {
    const tr = document.createElement('tr');
    const td = document.createElement('td');
    td.colSpan = REQUEST_HEADERS.length;
    td.className = 'empty-cell';
    td.textContent = state.requestRows.length ? 'No hay registros que coincidan con los filtros.' : 'Selecciona solicitudes_consolidada.csv.';
    tr.appendChild(td);
    body.appendChild(tr);
  } else {
    const fragment = document.createDocumentFragment();
    pageIndexes.forEach((index) => {
      const tr = document.createElement('tr');
      state.requestRows[index].forEach((value) => {
        const td = document.createElement('td');
        td.textContent = value || '';
        td.title = value || '';
        tr.appendChild(td);
      });
      fragment.appendChild(tr);
    });
    body.appendChild(fragment);
  }

  $('requestResultCount').textContent = formatCount(matches.length);
  $('requestPageLabel').textContent = `Página ${state.requestPage} de ${totalPages}`;
  $('requestPrev').disabled = state.requestPage <= 1;
  $('requestNext').disabled = state.requestPage >= totalPages;
}

function renderAudit() {
  const q = $('auditSearch').value.trim().toLowerCase();
  const status = $('auditStatusFilter').value;
  const matches = [];
  for (let i = 0; i < state.auditRows.length; i++) {
    const row = state.auditRows[i];
    if (status && row[1] !== status) continue;
    if (q && !String(row[0]).toLowerCase().includes(q)) continue;
    matches.push(i);
  }
  state.auditMatches = matches;

  const pageSize = state.auditPageSize;
  const totalPages = Math.max(1, Math.ceil(matches.length / pageSize));
  state.auditPage = Math.max(1, Math.min(state.auditPage, totalPages));
  const start = (state.auditPage - 1) * pageSize;
  const pageIndexes = matches.slice(start, start + pageSize);
  const body = $('auditBody');
  body.innerHTML = '';

  if (!pageIndexes.length) {
    const tr = document.createElement('tr');
    const td = document.createElement('td');
    td.colSpan = 2;
    td.className = 'empty-cell';
    td.textContent = state.auditRows.length ? 'No hay registros que coincidan con los filtros.' : 'Selecciona auditoria_consolidada.csv.';
    tr.appendChild(td);
    body.appendChild(tr);
  } else {
    const fragment = document.createDocumentFragment();
    pageIndexes.forEach((index) => {
      const row = state.auditRows[index];
      const tr = document.createElement('tr');
      const id = document.createElement('td');
      id.textContent = row[0];
      const statusCell = document.createElement('td');
      const badge = document.createElement('span');
      badge.className = `state-badge state-${String(row[1]).toLowerCase().replace(/[^a-z0-9]+/g, '')}`;
      badge.textContent = row[1];
      statusCell.appendChild(badge);
      tr.append(id, statusCell);
      fragment.appendChild(tr);
    });
    body.appendChild(fragment);
  }

  $('auditResultCount').textContent = formatCount(matches.length);
  $('auditPageLabel').textContent = `Página ${state.auditPage} de ${totalPages}`;
  $('auditPrev').disabled = state.auditPage <= 1;
  $('auditNext').disabled = state.auditPage >= totalPages;
}

function currentRequestMatches() {
  applyRequestFilters();
  return state.requestMatches;
}

function downloadBlob(blob, filename) {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = filename;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 30000);
}

function exportRequests(format) {
  const indexes = currentRequestMatches();
  if (!indexes.length) { toast('No hay registros para exportar.', 'warning'); return; }
  const parts = [];
  const chunkSize = 5000;

  if (format === 'csv') {
    parts.push('\uFEFF' + REQUEST_HEADERS.map(escapeCsv).join(',') + '\r\n');
    for (let offset = 0; offset < indexes.length; offset += chunkSize) {
      const lines = [];
      for (const index of indexes.slice(offset, offset + chunkSize)) {
        lines.push(state.requestRows[index].map(escapeCsv).join(','));
      }
      parts.push(lines.join('\r\n') + '\r\n');
    }
    downloadBlob(new Blob(parts, { type: 'text/csv;charset=utf-8' }), 'solicitudes_filtradas.csv');
  } else {
    parts.push('[');
    for (let offset = 0; offset < indexes.length; offset += chunkSize) {
      const objects = indexes.slice(offset, offset + chunkSize).map((index) => {
        const row = state.requestRows[index];
        const item = {};
        REQUEST_HEADERS.forEach((header, column) => { item[header] = row[column] || ''; });
        return JSON.stringify(item);
      });
      parts.push((offset ? ',' : '') + objects.join(','));
    }
    parts.push(']');
    downloadBlob(new Blob(parts, { type: 'application/json;charset=utf-8' }), 'solicitudes_filtradas.json');
  }
  toast(`Exportando ${formatCount(indexes.length)} registros de solicitudes.`, 'success');
}

function exportAudit(format) {
  const indexes = state.auditMatches;
  if (!indexes.length) { toast('No hay registros para exportar.', 'warning'); return; }
  const parts = [];
  const headers = ['request_id', 'estado'];
  if (format === 'csv') {
    parts.push('\uFEFF' + headers.map(escapeCsv).join(',') + '\r\n');
    for (let offset = 0; offset < indexes.length; offset += 10000) {
      const lines = indexes.slice(offset, offset + 10000).map((index) => state.auditRows[index].map(escapeCsv).join(','));
      parts.push(lines.join('\r\n') + '\r\n');
    }
    downloadBlob(new Blob(parts, { type: 'text/csv;charset=utf-8' }), 'auditoria_filtrada.csv');
  } else {
    parts.push('[');
    for (let offset = 0; offset < indexes.length; offset += 10000) {
      const objects = indexes.slice(offset, offset + 10000).map((index) => JSON.stringify({
        request_id: state.auditRows[index][0],
        estado: state.auditRows[index][1]
      }));
      parts.push((offset ? ',' : '') + objects.join(','));
    }
    parts.push(']');
    downloadBlob(new Blob(parts, { type: 'application/json;charset=utf-8' }), 'auditoria_filtrada.json');
  }
  toast(`Exportando ${formatCount(indexes.length)} registros de auditoría.`, 'success');
}

function setView(view) {
  const requests = view === 'requests';
  $('requestsView').classList.toggle('hidden', !requests);
  $('auditView').classList.toggle('hidden', requests);
  $('requestsTab').classList.toggle('active', requests);
  $('auditTab').classList.toggle('active', !requests);
  $('requestsTab').setAttribute('aria-selected', String(requests));
  $('auditTab').setAttribute('aria-selected', String(!requests));
}

function debounce(fn, delay = 180) {
  let timer;
  return (...args) => {
    window.clearTimeout(timer);
    timer = window.setTimeout(() => fn(...args), delay);
  };
}

function clearData() {
  if (!window.confirm('¿Limpiar los datos cargados en esta vista? Los CSV originales no se modificarán.')) return;
  state.requestRows = [];
  state.auditRows = [];
  state.requestFileName = '';
  state.auditFileName = '';
  state.requestCounts = { stack: new Map(), environment: new Map() };
  state.auditCounts = new Map();
  state.requestMatches = [];
  state.auditMatches = [];
  updateFileInfo('requestsFileInfo', 'Solicitudes', false, '');
  updateFileInfo('auditFileInfo', 'Auditoría', false, '');
  renderRequestDashboard();
  renderAuditDashboard();
  renderRequests();
  renderAudit();
  $('kpiRequests').textContent = '—';
  $('kpiAudits').textContent = '—';
  updateLoadStatus('Esperando archivos', 'idle');
  toast('Vistas limpiadas.', 'success');
}

function bindEvents() {
  $('selectFilesBtn').addEventListener('click', () => $('dataFiles').click());
  $('dataFiles').addEventListener('change', (event) => handleFileSelection(event.target.files));
  $('clearDataBtn').addEventListener('click', clearData);

  $('requestsTab').addEventListener('click', () => setView('requests'));
  $('auditTab').addEventListener('click', () => setView('audit'));

  const requestReload = debounce(() => { state.requestPage = 1; renderRequests(); });
  ['requestSearch', 'techStackFilter', 'ambienteFilter', 'tipoAmbienteFilter', 'csiFilter', 'requestIdFilter'].forEach((id) => {
    const control = $(id);
    control.addEventListener(control.tagName === 'SELECT' ? 'change' : 'input', requestReload);
  });
  $('requestPageSize').addEventListener('change', () => { state.requestPageSize = Number($('requestPageSize').value); state.requestPage = 1; renderRequests(); });
  $('requestPrev').addEventListener('click', () => { state.requestPage = Math.max(1, state.requestPage - 1); renderRequests(); });
  $('requestNext').addEventListener('click', () => { state.requestPage++; renderRequests(); });

  const auditReload = debounce(() => { state.auditPage = 1; renderAudit(); });
  $('auditSearch').addEventListener('input', auditReload);
  $('auditStatusFilter').addEventListener('change', auditReload);
  $('auditPageSize').addEventListener('change', () => { state.auditPageSize = Number($('auditPageSize').value); state.auditPage = 1; renderAudit(); });
  $('auditPrev').addEventListener('click', () => { state.auditPage = Math.max(1, state.auditPage - 1); renderAudit(); });
  $('auditNext').addEventListener('click', () => { state.auditPage++; renderAudit(); });

  $('exportRequestsCsv').addEventListener('click', () => exportRequests('csv'));
  $('exportRequestsJson').addEventListener('click', () => exportRequests('json'));
  $('exportAuditCsv').addEventListener('click', () => exportAudit('csv'));
  $('exportAuditJson').addEventListener('click', () => exportAudit('json'));
}

document.addEventListener('DOMContentLoaded', () => {
  bindEvents();
  renderRequests();
  renderAudit();
});
