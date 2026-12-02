/* field-agent, in a browser.
 *
 * No framework and no build step: the page is small, and a dependency here
 * would be the project's first.
 *
 * The token arrives in the URL and is taken out of it on the first line of
 * work, so it is not left in the address bar, in history, or in a referrer.
 * It is sent as a header, never as a query parameter or a form field, which
 * is what stops another site from making one of these calls: it cannot set
 * the header, and the preflight that would ask permission is refused.
 */
'use strict';

var TOKEN = (function () {
  var m = /[?&]t=([a-f0-9]+)/.exec(location.search || '');
  var t = m ? m[1] : '';
  if (m) {
    try { history.replaceState(null, '', location.pathname); } catch (e) { /* file:// */ }
  }
  return t;
})();

var state = { run: null, agents: [], open: {}, timer: null, pending: null, failedPolls: 0 };

function api(path, options) {
  options = options || {};
  var headers = { 'X-Field-Agent-Token': TOKEN };
  if (options.body) { headers['Content-Type'] = 'application/json'; }
  return fetch(path, {
    method: options.method || 'GET',
    headers: headers,
    body: options.body ? JSON.stringify(options.body) : undefined,
    cache: 'no-store'
  }).then(function (res) {
    var asText = options.text;
    return (asText ? res.text() : res.json()).then(function (data) {
      if (!res.ok) {
        throw new Error((data && data.error) || ('HTTP ' + res.status));
      }
      return data;
    }, function () {
      throw new Error('HTTP ' + res.status);
    });
  });
}

function el(id) { return document.getElementById(id); }

function say(message, bad) {
  var li = document.createElement('li');
  if (bad) { li.className = 'bad'; }
  var at = document.createElement('span');
  at.className = 'at';
  at.textContent = new Date().toTimeString().slice(0, 8);
  li.appendChild(at);
  li.appendChild(document.createTextNode(message));
  var log = el('log');
  log.insertBefore(li, log.firstChild);
  while (log.children.length > 60) { log.removeChild(log.lastChild); }
}

/* -------------------------------------------------------------- rendering */

function shortTokens(tok) {
  if (!tok) { return '-/-'; }
  function one(n) {
    if (n === null || n === undefined || isNaN(n)) { return '?'; }
    if (n < 1000) { return String(n); }
    if (n < 1000000) { return (n / 1000).toFixed(1) + 'k'; }
    return (n / 1000000).toFixed(1) + 'M';
  }
  return one(tok.input_tokens) + '/' + one(tok.output_tokens);
}

function timeOf(a) {
  if (a.duration_s !== null && a.duration_s !== undefined) { return a.duration_s + 's'; }
  if (a.started_at) { return Math.max(0, Math.round(Date.now() / 1000 - a.started_at)) + 's'; }
  return '-';
}

/* The same column the terminal screen draws, from the same event stream:
 * what codex is doing, not a restatement of the state word. */
function doingOf(a) {
  var act = a.activity;
  if (a.state === 'queued') { return { text: 'waiting for a free slot' }; }
  if (a.state === 'planned') { return { text: 'planned, never started' }; }
  if (a.state === 'failed' && a.error) { return { text: a.error, bad: true }; }
  if (act && (act.text || act.kind)) {
    var kind = act.kind || '';
    if (kind.indexOf('command_execution') === 0) { return { code: act.text || 'a command' }; }
    if (kind.indexOf('agent_message') === 0 || kind.indexOf('assistant_message') === 0) {
      return { text: act.text || 'writing' };
    }
    if (kind.indexOf('reasoning') === 0) { return { text: 'thinking: ' + (act.text || '') }; }
    if (kind.indexOf('file_change') === 0) { return { text: 'editing ' + (act.text || 'files') }; }
    if (kind.indexOf('web_search') === 0) { return { text: 'searching: ' + (act.text || '') }; }
    return { text: (kind.replace(/\.+$/, '') + ' ' + (act.text || '')).trim() };
  }
  if (a.state === 'starting') { return { text: 'starting up' }; }
  if (a.state === 'done') { return { text: 'finished, report is in' }; }
  return { text: 'no output yet' };
}

function cell(row, text, cls) {
  var td = document.createElement('td');
  if (cls) { td.className = cls; }
  td.textContent = text;
  row.appendChild(td);
  return td;
}

function drawAgents(data) {
  var body = el('agents');
  body.textContent = '';
  var counts = data.counts || {};
  var total = data.agents.length;
  var finished = (counts.done || 0) + (counts.failed || 0);
  var parts = Object.keys(counts).sort().map(function (k) { return counts[k] + ' ' + k; });
  el('tally').textContent = total
    ? (total + (total === 1 ? ' agent: ' : ' agents: ') + parts.join(', ') +
       (data.done ? ' - everything is in' : ' - still working'))
    : 'no agents in this run';
  el('bar').style.width = total ? Math.round(finished * 100 / total) + '%' : '0%';
  el('no-agents').hidden = total > 0;

  data.agents.forEach(function (a) {
    var row = document.createElement('tr');
    cell(row, a.name, 'name');
    var st = document.createElement('td');
    var badge = document.createElement('span');
    badge.className = 'badge ' + a.state;
    badge.textContent = a.state;
    st.appendChild(badge);
    row.appendChild(st);
    cell(row, a.model || 'default', 'mono');
    cell(row, shortTokens(a.tokens), 'num');
    cell(row, timeOf(a), 'num');

    var what = doingOf(a);
    var td = document.createElement('td');
    td.className = 'doing';
    if (what.code) {
      td.appendChild(document.createTextNode('$ '));
      var code = document.createElement('code');
      code.textContent = what.code;
      td.appendChild(code);
    } else {
      var span = document.createElement('span');
      span.className = what.bad ? '' : 'what';
      span.textContent = what.text;
      td.appendChild(span);
    }
    row.appendChild(td);

    var act = document.createElement('td');
    act.className = 'act';
    if (a.state === 'done' || a.state === 'failed') {
      act.appendChild(button('Report', 'link', function () { toggleReport(a.name); }));
      if (a.thread_id) {
        act.appendChild(button('Follow up', 'link', function () { askFollowUp(a.name); }));
      }
    } else if (a.state === 'running' || a.state === 'starting') {
      act.appendChild(button('Stop', 'danger', function () { stopOne(a.name); }));
    }
    row.appendChild(act);
    body.appendChild(row);

    if (state.open[a.name]) {
      var holder = document.createElement('tr');
      var wide = document.createElement('td');
      wide.colSpan = 7;
      wide.style.padding = '0';
      var pre = document.createElement('pre');
      pre.className = 'report';
      pre.textContent = state.open[a.name];
      wide.appendChild(pre);
      holder.appendChild(wide);
      body.appendChild(holder);
    }
  });
}

function button(label, cls, onClick) {
  var b = document.createElement('button');
  b.className = cls;
  b.textContent = label;
  b.addEventListener('click', onClick);
  return b;
}

function drawRuns(data) {
  var select = el('run');
  if (select.dataset.runs === data.runs.join(',') && select.value === data.run_id) { return; }
  select.dataset.runs = data.runs.join(',');
  select.textContent = '';
  (data.runs.length ? data.runs : (data.run_id ? [data.run_id] : [])).forEach(function (rid) {
    var opt = document.createElement('option');
    opt.value = rid;
    opt.textContent = rid;
    if (rid === data.run_id) { opt.selected = true; }
    select.appendChild(opt);
  });
}

/* -------------------------------------------------------------- actions */

function poll() {
  var want = el('run').value || '';
  return api('/api/state' + (want ? '?run=' + encodeURIComponent(want) : ''))
    .then(function (data) {
      state.failedPolls = 0;
      state.run = data.run_id;
      state.agents = data.agents;
      el('version').textContent = data.version;
      drawRuns(data);
      drawAgents(data);
    })
    .catch(function (err) {
      state.failedPolls += 1;
      if (state.failedPolls === 1 || state.failedPolls % 20 === 0) {
        say('cannot read the run: ' + err.message, true);
      }
    });
}

function toggleReport(name) {
  if (state.open[name]) {
    delete state.open[name];
    poll();
    return;
  }
  api('/api/report?name=' + encodeURIComponent(name) +
      (state.run ? '&run=' + encodeURIComponent(state.run) : ''), { text: true })
    .then(function (text) {
      state.open[name] = text || '(the report is empty)';
      poll();
    })
    .catch(function (err) { say(name + ': ' + err.message, true); });
}

function stopOne(name) {
  api('/api/stop', { method: 'POST', body: { run_id: state.run, name: name } })
    .then(function (res) {
      if (res.stopped.length) {
        say('signalled ' + res.stopped.join(', ') + '; what it spent is not refunded');
      }
      (res.left || []).forEach(function (x) { say(x.name + ' not stopped: ' + x.why, true); });
      poll();
    })
    .catch(function (err) { say('stop: ' + err.message, true); });
}

function askFollowUp(name) {
  var prompt = window.prompt('One more turn for ' + name +
    '. It keeps everything it already read.\n\nThis spends one turn of your allowance.');
  if (!prompt || !prompt.trim()) { return; }
  api('/api/followup', { method: 'POST',
                         body: { run_id: state.run, name: name, prompt: prompt } })
    .then(function (res) {
      say('resumed ' + name + ' as ' + res.name + ' on thread ' + res.thread_id);
      say('a resumed turn carries no sandbox flag: codex exec resume accepts none');
      poll();
    })
    .catch(function (err) { say('follow up: ' + err.message, true); });
}

function jobFromForm() {
  var name = el('name').value.trim();
  var prompt = el('prompt').value;
  if (!name) { throw new Error('give it a name'); }
  if (!prompt.trim()) { throw new Error('give it a brief'); }
  var job = { name: name, prompt: prompt };
  if (el('cwd').value.trim()) { job.cwd = el('cwd').value.trim(); }
  if (el('writable').checked) { job.writable = true; }
  if (el('worktree').checked) { job.worktree = true; }
  return job;
}

function body(dry) {
  var out = { jobs: [jobFromForm()] };
  var model = el('model').value.trim();
  if (model) { out.model = model; }
  var parallel = parseInt(el('parallel').value, 10);
  if (parallel > 0) { out.max_parallel = parallel; }
  if (dry) { out.dry_run = true; }
  return out;
}

function dryRun() {
  var payload;
  try { payload = body(true); } catch (err) { say(err.message, true); return; }
  api('/api/send', { method: 'POST', body: payload })
    .then(function (res) {
      var out = el('dry-out');
      out.hidden = false;
      out.textContent = res.agents.map(function (a) {
        return a.name + '  ' + a.mode + '\n  ' + a.argv.join(' ') + '\n  in ' + a.cwd;
      }).join('\n\n') + '\n\nNothing started, nothing spent.';
    })
    .catch(function (err) { say('dry run: ' + err.message, true); });
}

/* A send is two clicks, never one: the first only asks. */
function askSend() {
  var payload;
  try { payload = body(false); } catch (err) { say(err.message, true); return; }
  state.pending = payload;
  el('confirm-what').textContent = 'Send ' + payload.jobs[0].name + ' on ' +
    (payload.model || "codex's default model") + '?';
  el('confirm-row').hidden = false;
  el('send').disabled = true;
  el('confirm').focus();
}

function cancelSend() {
  state.pending = null;
  el('confirm-row').hidden = true;
  el('send').disabled = false;
  say('not sent');
}

function reallySend() {
  var payload = state.pending;
  if (!payload) { return; }
  state.pending = null;
  el('confirm-row').hidden = true;
  el('send').disabled = false;
  api('/api/send', { method: 'POST', body: payload })
    .then(function (res) {
      say('sent ' + payload.jobs[0].name + ' on run ' + res.run_id +
          ' (' + res.launched + ' started, ' + res.queued + ' queued)');
      if (!res.launched) { say('nothing started; the run is at ' + res.run_dir, true); }
      el('prompt').value = '';
      el('run').dataset.runs = '';
      el('run').value = res.run_id;
      state.run = res.run_id;
      showTab('agents');
      poll();
    })
    .catch(function (err) { say('send: ' + err.message, true); });
}

function showTab(which) {
  ['agents', 'send', 'setup'].forEach(function (name) {
    el('tab-' + name).hidden = name !== which;
  });
  Array.prototype.forEach.call(document.querySelectorAll('[role=tab]'), function (b) {
    b.setAttribute('aria-selected', b.dataset.tab === which ? 'true' : 'false');
  });
  if (which === 'setup') {
    api('/api/setup').then(function (s) {
      el('setup-out').textContent =
        'codex       : ' + (s.version || '(not found)') + '  ' + (s.codex || '') + '\n' +
        'signed in as: ' + (s.auth_mode || '(not signed in)') + '\n' +
        'state       : ' + s.home + ' (' + s.runs + ' runs kept)\n' +
        'ready       : ' + (s.ready ? 'yes' : 'no') +
        (s.warnings && s.warnings.length ? '\n\n' + s.warnings.join('\n\n') : '');
    }).catch(function (err) { el('setup-out').textContent = err.message; });
  }
}

function start() {
  if (!TOKEN) {
    say('this page was opened without the token from the link the server printed; ' +
        'nothing can be read or sent', true);
    return;
  }
  el('refresh').addEventListener('click', function () { poll(); });
  el('run').addEventListener('change', function () { state.open = {}; poll(); });
  el('send').addEventListener('click', askSend);
  el('confirm').addEventListener('click', reallySend);
  el('cancel').addEventListener('click', cancelSend);
  el('dry').addEventListener('click', dryRun);
  Array.prototype.forEach.call(document.querySelectorAll('[role=tab]'), function (b) {
    b.addEventListener('click', function () { showTab(b.dataset.tab); });
  });
  poll();
  state.timer = setInterval(poll, 1500);
}

start();
