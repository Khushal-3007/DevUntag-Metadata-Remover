const api = window.pixelproof;
const jokes = [
  'I take out the tags. You take the credit.',
  'My camera rolls. My code occasionally trips.',
  'Pixels get VIP passes. Tags meet the bouncer.',
  'Developed on Earth. Debugged at 3 AM.',
];
let jokeIndex = 0;
document.getElementById('credit').onclick = () => {
  const line = document.getElementById('joke');
  jokeIndex = (jokeIndex + 1) % jokes.length;
  line.textContent = jokes[jokeIndex];
  if (!matchMedia('(prefers-reduced-motion: reduce)').matches) {
    line.animate([{opacity:0,transform:'translateY(4px)'},{opacity:1,transform:'none'}],{duration:260});
  }
};
const $ = (id) => document.getElementById(id);
const queue = new Map();
const reports = [];
const labels = { ready: 'Ready', running: 'Cleaning…', done: 'Verified', error: 'Failed' };
let busy = false;
let stopping = false;
let inspection = null;

function node(tag, text, className) {
  const element = document.createElement(tag);
  if (text !== undefined) element.textContent = text;
  if (className) element.className = className;
  return element;
}

function action(text, handler, style = 'button') {
  const button = node('button', text, style);
  button.addEventListener('click', handler);
  return button;
}

function reason(error) {
  return error.message.replace(/^Error invoking remote method '[^']+': (Error: )?/, '');
}

function notice(text) {
  $('notice').textContent = text;
  $('notice').hidden = !text;
}

function bytes(value) {
  if (value < 1024) return `${value} B`;
  if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`;
  return `${(value / (1024 * 1024)).toFixed(2)} MB`;
}

function navigate(page) {
  window.scrollTo(0, 0);
  notice('');
  document.querySelectorAll('.page').forEach((element) => { element.hidden = element.id !== page; });
  document.querySelectorAll('.nav').forEach((button) => {
    const active = button.dataset.page === page;
    button.classList.toggle('active', active);
    if (active) button.setAttribute('aria-current', 'page');
    else button.removeAttribute('aria-current');
  });
}

function drawQueue() {
  $('queue-count').textContent = queue.size;
  $('clear').disabled = busy || queue.size === 0;
  const selected = [...queue.values()].filter(image => image.selected).length;
  $('select-all').checked = selected > 0 && selected === queue.size;
  $('select-all').indeterminate = selected > 0 && selected < queue.size;
  $('select-all').disabled = busy || !queue.size;
  $('selected-count').textContent = selected + ' selected';
  $('run').disabled = busy || !selected;
  $('save-all').disabled = busy || !queue.size;
  for (const id of ['mode', 'folder', 'reset', 'add', 'drop']) $(id).disabled = busy;
  $('run').firstChild.textContent = busy ? 'Saving… ' : 'Save selected (' + selected + ') ';
  const list = $('queue');
  list.replaceChildren();
  if (!queue.size) list.append(node('p', 'Add images to start a batch.', 'empty'));
  for (const image of queue.values()) {
    const row = node('div', undefined, `row ${image.status}`);
    const details = node('div', undefined, 'row-main');
    const name = node('strong', image.name);
    name.title = image.name;
    details.append(name, node('small', bytes(image.size)));
    const status = node('span', labels[image.status], `status ${image.status}`);
    if (image.error) {
      const message = node('p', image.error, 'hint details');
      details.append(message);
    }
    const inspect = action('Inspect', () => {
      navigate('inspector');
      $('inspect-select').value = image.id;
      loadInspector();
    }, 'text-button');
    const remove = action('×', () => {
      queue.delete(image.id);
      queueChanged();
    }, 'text-button');
    remove.setAttribute('aria-label', `Remove ${image.name}`);
    remove.disabled = busy;
    const check = node('input');
    check.type = 'checkbox';
    check.checked = image.selected;
    check.disabled = busy;
    check.setAttribute('aria-label', 'Select ' + image.name);
    check.onchange = () => { image.selected = check.checked; drawQueue(); };
    const save = action('Save as…', () => runBatch([image], true));
    save.disabled = busy;
    row.append(check, details, status, inspect, save, remove);
    if (image.output) {
      row.append(action('Open · ' + image.output, () => api.reveal(image.output), 'path text-button'));
    }
    list.append(row);
  }
}

function queueChanged() {
  drawQueue();
  const select = $('inspect-select');
  const previous = select.value;
  select.replaceChildren(new Option('Choose an image', ''));
  for (const image of queue.values()) select.append(new Option(image.name, image.id));
  if (queue.has(previous)) select.value = previous;
  else {
    inspection = null;
    drawInspector();
  }
}

async function add(source) {
  if (busy) return;
  try {
    const items = await source();
    for (const image of items) {
      if (!queue.has(image.id)) queue.set(image.id, { ...image, status: 'ready', selected: true });
    }
    queueChanged();
  } catch (error) {
    notice(reason(error));
  }
}

function drawInspector() {
  const view = $('inspection');
  view.replaceChildren();
  if (!inspection) {
    view.append(node('p', 'Choose an image from the workspace queue.', 'empty'));
    return;
  }
  const summary = node('div', undefined, 'card details');
  if (inspection.preview) {
    const image = node('img', undefined, 'preview');
    image.src = inspection.preview;
    
    image.alt = 'Selected image preview';
    summary.append(image);
  }
  summary.append(node('h2', inspection.name),
    node('p', `${inspection.format} · ${inspection.width} × ${inspection.height}`),
    node('p', inspection.format === 'HEIC' ? 'HEIC provenance scanning is unavailable.' : inspection.provenance ? 'Provenance fields detected' : 'No recognized provenance fields'));
  const metadata = node('div', undefined, 'card');
  const query = $('tag-search').value.toLowerCase();
  const entries = Object.entries(inspection.tags).filter(([key, value]) =>
    `${key} ${JSON.stringify(value)}`.toLowerCase().includes(query));
  const title = node('h2', `Metadata fields (${entries.length})`, 'card-title');
  metadata.append(title);
  for (const [key, value] of entries) {
    const row = node('div', undefined, 'tag');
    row.append(node('code', key), node('span', typeof value === 'string' ? value : JSON.stringify(value)));
    metadata.append(row);
  }
  if (!entries.length) metadata.append(node('p', 'No matching metadata fields.', 'empty'));
  view.append(summary, metadata);
}

async function loadInspector() {
  const id = $('inspect-select').value;
  inspection = null;
  if (!id) return drawInspector();
  $('inspection').replaceChildren(node('p', 'Reading metadata…', 'empty'));
  try {
    const result = await api.inspect(id);
    if ($('inspect-select').value !== id) return;
    inspection = result;
    drawInspector();
  } catch (error) {
    if ($('inspect-select').value === id) {
      $('inspection').replaceChildren(node('p', reason(error), 'empty'));
    }
  }
}

function drawReports() {
  const list = $('reports-list');
  list.replaceChildren();
  $('report-count').textContent = reports.length;
  $('report-count').hidden = reports.length === 0;
  if (!reports.length) list.append(node('p', 'Completed exports appear here for this session.', 'empty'));
  for (const report of reports) {
    const details = node('details', undefined, 'card');
    const summary = node('summary');
    const count = report.removed.length;
    summary.append(node('strong', report.name), node('span', ` · ${count} ${count === 1 ? 'block' : 'blocks'} removed · Verified`, 'verified'));
    const buttons = node('div', undefined, 'actions');
    buttons.append(action('Open image', () => api.reveal(report.output)));
    const groups = [...new Set(report.removed.map(key => key.split(':')[0]))];
    const removed = groups.length ? 'Removed from ' + groups.join(', ') : 'No blocks removed.';
    const findings = report.signals.length ? 'Removed ' + report.signals.join(', ') + '. ' : '';
    details.append(summary, node('p', findings + 'The saved copy passed the metadata check.', 'scan'),
      node('p', removed, 'report-heading'),
      node('p', report.dimensions.join(' × ') + ' · ' + bytes(report.inputBytes) + ' → ' + bytes(report.outputBytes)),
      node('p', report.converted ? 'HEIC converted to PNG with orientation applied.' : 'Image data preserved. Dimensions and orientation verified.', 'verified'),
      node('p', report.output, 'path'), buttons);
    list.append(details);
  }
}

async function runBatch(batch, saveAs = false) {
  if (busy || !batch.length) return;
  const mode = $('mode').value;
  const progress = $('progress');
  progress.hidden = false;
  progress.max = batch.length;
  progress.value = 0;
  busy = true;
  stopping = false;
  $('stop').hidden = batch.length < 2;
  $('stop').disabled = false;
  notice('');
  let completed = 0;
  for (const image of batch) {
    if (stopping) break;
    const previous = { ...image };
    image.status = 'running';
    image.error = '';
    drawQueue();
    try {
      const report = await api.clean(image.id, mode, saveAs);
      if (!report) {
        Object.assign(image, previous);
        break;
      }
      image.output = report.output;
      image.selected = false;
      reports.unshift(report);
      image.status = 'done';
      completed++;
      drawReports();
    } catch (error) {
      image.status = 'error';
      image.error = reason(error);
    }
    progress.value++;
  }
  busy = false;
  $('stop').hidden = true;
  progress.hidden = true;
  drawQueue();
  if (saveAs && !progress.value) return notice('Save canceled.');
  notice(`${completed} of ${batch.length} saved. ${completed ? 'View reports for details.' : 'See the queue for errors.'}`);
}

document.querySelectorAll('.nav').forEach((button) => {
  button.onclick = () => navigate(button.dataset.page);
});
$('add').onclick = $('drop').onclick = () => add(api.pick);
$('drop').ondragover = (event) => {
  event.preventDefault();
  if (!busy) $('drop').classList.add('drag');
};
$('drop').ondragleave = () => $('drop').classList.remove('drag');
$('drop').ondrop = (event) => {
  event.preventDefault();
  $('drop').classList.remove('drag');
  if (!busy) add(() => api.pick());
};
document.addEventListener('dragover', (event) => event.preventDefault());
document.addEventListener('drop', (event) => event.preventDefault());
$('clear').onclick = () => { queue.clear(); queueChanged(); };
$('mode').onchange = () => {
  $('mode-description').textContent = $('mode').value === 'privacy'
    ? 'Strip removable tags. HEIC exports as PNG.'
    : 'Remove recognized content credentials and AI source tags.';
};
$('folder').onclick = async () => {
  try {
    const folder = await api.destination();
    if (folder) {
      $('destination').textContent = folder;
      $('reset').hidden = false;
    }
  } catch (error) {
    notice(reason(error));
  }
};
$('reset').onclick = async () => {
  await api.resetDestination();
  $('destination').textContent = 'Files / On My iPhone / DevUntag';
  $('reset').hidden = true;
};
$('select-all').onchange = () => {
  for (const image of queue.values()) image.selected = $('select-all').checked;
  drawQueue();
};
$('stop').onclick = () => { stopping = true; $('stop').disabled = true; };
$('run').onclick = () => runBatch([...queue.values()].filter(image => image.selected));
$('save-all').onclick = async () => {
  try {
    const folder = await api.destination(true);
    if (!folder) return;
    $('destination').textContent = folder;
    $('reset').hidden = false;
    await runBatch([...queue.values()]);
  } catch (error) {
    notice(reason(error));
  }
};
$('inspect-select').onchange = loadInspector;
$('tag-search').oninput = drawInspector;
$('mode').onchange();
queueChanged();
drawReports();
navigate('workspace');

