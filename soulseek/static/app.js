'use strict';
const el = id => document.getElementById(id);
const put = (id, text) => { el(id).textContent = text; };
function node(tag, text, style) {
  const n = document.createElement(tag);
  n.textContent = text;
  if (style) n.className = style;
  return n;
}
const bytes = n => n >= 2 ** 30 ? `${(n / 2 ** 30).toFixed(2)} GiB` : `${(n / 2 ** 20).toFixed(1)} MiB`;
let token, requests, timer, confirmAction;
async function api(path, data) {
  const opts = { headers: {Authorization: `Bearer ${token}`} };
  if (data) {
    opts.headers['Content-Type'] = 'application/json';
    opts.method = 'POST';
    opts.body = JSON.stringify(data);
  }
  const res = await fetch(`/api/${path}`, opts);
  const result = await res.json().catch(() => null);
  if (!res.ok || !result) throw Error(result?.error || `Service unavailable (${res.status})`);
  return result;
}
function button(text, action) {
  const b = node('button', text);
  b.type = 'button';
  b.onclick = action;
  return b;
}
function review(step, title, summary, label, action, files = []) {
  put('review-step', step);
  put('review-title', title);
  put('summary', summary);
  put('review-error', '');
  el('files').replaceChildren(...files.map(f => node('li', `${f.name} · ${bytes(f.size)}`)));
  put('confirm', label);
  confirmAction = action;
  el('review').showModal();
}
el('cancel').onclick = () => el('review').close();
el('confirm').onclick = async () => {
  el('confirm').disabled = el('cancel').disabled = true;
  try {
    await confirmAction();
    el('review').close();
  } catch (e) { put('review-error', e.message); }
  finally { el('confirm').disabled = el('cancel').disabled = false; await poll(); }
};
el('review').oncancel = event => { if (el('confirm').disabled) event.preventDefault(); };
function renderJobs(jobs) {
  clearTimeout(timer);
  el('empty').hidden = jobs.length > 0;
  el('jobs').replaceChildren(...jobs.map(job => {
    const item = node('li', '');
    const state = node('span', job.state, `label ${job.state}`);
    item.append(state, node('h4', job.title), node('p', `${job.peer} · ${bytes(job.total)}`, 'small'));
    item.append(node('small', `Batch: bookorbit/${job.id}`));
    if (['downloading', 'uploading'].includes(job.state)) {
      const progress = document.createElement('progress');
      progress.max = job.total;
      progress.value = job.received;
      progress.setAttribute('aria-label', job.state);
      item.append(progress, node('small', `${bytes(job.received)} / ${bytes(job.total)}`));
    }
    if (job.message) item.append(node('p', job.message));
    if (job.state === 'ready' || job.state === 'failed') {
      item.append(button(job.state === 'ready' ? 'Send to BookOrbit' : 'Retry upload', () => review(
        'Request upload', job.title, `Send ${bytes(job.total)} for verification against request #${job.requestId}?`,
        'Send files', () => api(`jobs/${job.id}/upload`, {}))));
    }
    if (job.state !== 'uploading') item.append(button('Dismiss', () => review('Remove from list', job.title,
      'Only the companion record will be removed. Transfers, files and BookOrbit requests are not cancelled or deleted. You cannot resume from here afterwards.',
      'Dismiss', () => api(`jobs/${job.id}/dismiss`, {}))));
    return item;
  }));
  if (jobs.some(j => ['downloading', 'uploading'].includes(j.state))) timer = setTimeout(poll, 6000);
}
async function poll() {
  try { renderJobs((await api('jobs')).jobs); put('jobs-error', ''); }
  catch (e) { put('jobs-error', `${e.message} Use Refresh to retry.`); }
}
function selectRequest() {
  const row = requests.find(r => r.id === Number(el('request').value));
  el('results').replaceChildren();
  put('search-status', '');
  put('search-error', '');
  el('query').value = row ? [row.title, row.authors[0]].filter(Boolean).join(' ').slice(0, 250) : '';
  el('query').disabled = el('search').querySelector('button').disabled = !row?.targetLibraryId;
  put('details', !row ? 'No available requests. Approve a request in BookOrbit, then refresh.' :
    !row.targetLibraryId ? 'Choose a destination library in BookOrbit first.' :
    [row.mediaKind, ...row.authors, ...row.preferredFormats].join(' · '));
}
el('request').onchange = selectRequest;
async function refresh() {
  const previous = el('request').value;
  const data = await api('requests');
  requests = data.requests;
  el('request').replaceChildren(...requests.map(r => new Option(`#${r.id} · ${r.title} (${r.mediaKind})`, r.id)));
  if (requests.some(r => r.id === Number(previous))) el('request').value = previous;
  selectRequest();
  renderJobs(data.jobs);
  put('refresh-error', '');
  put('jobs-error', '');
}
el('refresh').onclick = () => refresh().catch(e => put('refresh-error', e.message));
el('login').onsubmit = async event => {
  event.preventDefault();
  token = el('key').value.trim();
  el('key').value = '';
  el('login').querySelector('button').disabled = true;
  try {
    await refresh();
    el('login').hidden = true;
    el('workspace').hidden = el('logout').hidden = false;
    el('heading').focus();
  } catch (e) { token = null; put('login-error', e.message); }
  finally { el('login').querySelector('button').disabled = false; }
};
el('logout').onclick = () => { token = null; location.reload(); };
el('search').onsubmit = async event => {
  event.preventDefault();
  const requestId = Number(el('request').value);
  const title = el('request').selectedOptions[0].textContent;
  const controls = [...el('search').elements, el('refresh')];
  controls.forEach(c => c.disabled = true);
  el('results').replaceChildren();
  put('search-status', 'Waiting for peers…');
  put('search-error', '');
  try {
    const {results} = await api('search', {requestId, query: el('query').value});
    put('search-status', results.length ? `${results.length} matches · preview before downloading` : 'No supported files found. Try fewer search terms.');
    for (const result of results) {
      const item = node('li', '');
      const size = bytes(result.files.reduce((n, f) => n + f.size, 0));
      const info = `${result.peer} · ${result.files.length} file(s) · ${size}`;
      item.append(node('h4', result.title), node('p', info, 'small'), button('View files', () =>
        review(title, result.title, info, 'Queue download', async () => {
          await api('queue', {id: result.id});
          el('results').replaceChildren();
          put('search-status', 'Queued. Check Transfers for progress.');
        }, result.files)));
      el('results').append(item);
    }
  } catch (e) { put('search-status', ''); put('search-error', e.message); }
  finally { controls.forEach(c => c.disabled = false); }
};
