/* field-agent, as an application.
 *
 * No framework and no build step: a page this size does not need one, and a
 * dependency here would be the project's first.
 *
 * The token arrives in the URL and is taken out of it on the first line of
 * work, so it is not left in the address bar, in history, or in a referrer.
 * It is sent as a header, never as a query parameter or a form field, which
 * is what stops another site from making one of these calls: it cannot set
 * the header, and the preflight that would ask permission is refused.
 *
 * Everything below the API client divides in two. The pure half - what a step
 * means in English, what a typed line asks for, the geometry of both charts -
 * takes data and returns data, and the suite checks it with node and no
 * browser. The other half puts those answers in the DOM.
 */
'use strict';

var TOKEN = (function () {
  if (typeof location === 'undefined') { return ''; }   // under a test runner
  var m = /[?&]t=([a-f0-9]+)/.exec(location.search || '');
  var t = m ? m[1] : '';
  if (m) {
    try { history.replaceState(null, '', location.pathname); } catch (e) { /* file:// */ }
  }
  return t;
})();

var POLL_MS = 1200;

var state = {
  run: null, agents: [], byName: {}, runs: [],
  stream: [], openSteps: {}, model: null, pending: null, timer: null, failed: 0
};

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
    return (options.text ? res.text() : res.json()).then(function (data) {
      if (!res.ok) { throw new Error((data && data.error) || ('HTTP ' + res.status)); }
      return data;
    }, function () { throw new Error('HTTP ' + res.status); });
  });
}

/* ------------------------------------------------------------ pure: words */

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

/* What a step actually was, in words a person reads rather than the event
 * type codex used. The command is the interesting case: "cat x.py" is reading
 * a file, "grep -rn foo src" is a search, and saying so is the difference
 * between a screen that shows work and one that shows machinery. */
function describeStep(step) {
  if (!step) { return { verb: 'Working', what: '' }; }
  var kind = (step.kind || '').replace(/\.+$/, '');
  var text = step.text || '';
  if (kind === 'command_execution') {
    var words = text.trim().split(/\s+/);
    var head = words[0] || '';
    // Drop the flags, and the numbers that belong to them: `head -n 20 a.py`
    // is reading a.py, not reading "20 a.py".
    var tail = words.slice(1).filter(function (w) {
      return w.charAt(0) !== '-' && !/^\d+$/.test(w);
    });
    if (/^(cat|head|tail|less|more|bat)$/.test(head) && tail.length) {
      return { verb: 'Reading', what: tail.join(' ') };
    }
    if (head === 'sed' && tail.length) { return { verb: 'Reading', what: tail[tail.length - 1] }; }
    if (/^(grep|rg|ag|ack)$/.test(head) && tail.length) {
      return { verb: 'Searching for', what: tail[0], where: tail.slice(1).join(' ') };
    }
    if (/^(ls|find|tree|fd)$/.test(head)) { return { verb: 'Looking around', what: tail.join(' ') }; }
    if (head === 'git') { return { verb: 'Running git', what: tail.join(' ') }; }
    if (/^(wc|sort|uniq|awk|cut)$/.test(head)) { return { verb: 'Counting', what: tail.join(' ') }; }
    return { verb: 'Running', code: text };
  }
  if (kind === 'agent_message' || kind === 'assistant_message') {
    return { verb: step.done ? 'Wrote' : 'Writing', what: text };
  }
  if (kind === 'reasoning') { return { verb: 'Thinking', what: text }; }
  if (kind === 'file_change') { return { verb: 'Edited', what: text || 'some files' }; }
  if (kind === 'web_search') { return { verb: 'Searched the web for', what: text }; }
  if (kind === 'mcp_tool_call') { return { verb: 'Called', what: text }; }
  if (kind === 'todo_list') { return { verb: 'Planning', what: text }; }
  return { verb: kind || 'Working', what: text };
}

/* One line for what the agent is doing right now, from its last step and its
 * state. A state word alone ("running") tells the watcher nothing they did
 * not already know. */
function nowLine(a) {
  if (a.state === 'queued') { return { verb: 'Waiting', what: 'for a free slot' }; }
  if (a.state === 'planned') { return { verb: 'Planned', what: 'never started' }; }
  if (a.state === 'starting') { return { verb: 'Starting', what: 'codex is coming up' }; }
  if (a.state === 'failed') { return { verb: 'Failed', what: a.error || 'no reason recorded' }; }
  if (a.state === 'done') { return { verb: 'Finished', what: 'the answer is below' }; }
  var steps = a.steps || [];
  if (!steps.length) { return { verb: 'Reading', what: 'its brief' }; }
  return describeStep(steps[steps.length - 1]);
}

/* A name for an agent nobody named, taken from the brief itself.
 *
 * It has to satisfy runner.NAME_RE - lower case, starts alphanumeric, 32
 * characters at most - because it becomes a directory. Text with no ASCII
 * letters in it at all, which is most of the languages in the world, still
 * has to produce a name, so there is a fallback rather than an empty string
 * and a refusal.
 */
function autoName(prompt, taken) {
  taken = taken || {};
  var words = String(prompt || '').toLowerCase()
    .replace(/[^a-z0-9\s-]+/g, ' ')
    .split(/\s+/)
    .filter(function (w) {
      return w && w.length > 2 && !/^(the|and|for|that|this|with|from|into|please|can|you|what|how|why|are|its|our|all|any|but|not|out|get|say|tell|does|did|was|were|has|have|had)$/.test(w);
    });
  var base = words.slice(0, 3).join('-').replace(/^-+|-+$/g, '').slice(0, 28);
  if (!/^[a-z0-9]/.test(base)) { base = 'ask'; }
  var name = base;
  var n = 2;
  while (taken[name]) { name = base.slice(0, 26) + '-' + (n++); }
  return name;
}

var NAME_COLON = /^\s*([a-z0-9][a-z0-9_,\s-]{0,120}?)\s*:\s*(\S[\s\S]*)$/i;

/* The jobs in one piece of typed text.
 *
 * Three shapes, and anything else is one agent with the whole text as its
 * brief:
 *
 *   read src/ and say what is wrong        one agent, named from the brief
 *   reviewer: read src/                    one agent, named
 *   a, b, c: read src/                     three agents, one brief - the
 *                                          independent-reads case
 *   reviewer: read src/                    one agent per line, when EVERY
 *   tests: read tests/                     line is of that shape
 *
 * Every line or none: a block where only some lines look like a name and a
 * colon is a brief that happens to contain a colon, and guessing which is
 * which would spend an allowance on the wrong thing.
 */
function parseJobs(text, taken) {
  taken = Object.assign({}, taken || {});
  var lines = String(text || '').split(/\n/).filter(function (l) { return l.trim(); });
  var jobs = [];

  function add(name, prompt, auto) {
    var chosen = name || autoName(prompt, taken);
    // Only ever reached by a generated name today, because every shape that
    // produces more than one job names them all. It is here so that a shape
    // that does not, later, cannot quietly produce two agents called the
    // same thing - and the suite cannot reach it, which is why this says so
    // rather than pretending otherwise.
    taken[chosen] = true;
    jobs.push({ name: chosen, prompt: prompt, auto: auto });
  }

  if (lines.length > 1 && lines.every(function (l) { return NAME_COLON.test(l); })) {
    lines.forEach(function (l) {
      var m = NAME_COLON.exec(l);
      names(m[1]).forEach(function (n) { add(n, m[2].trim(), false); });
    });
    return jobs;
  }
  var whole = String(text || '').trim();
  var one = lines.length === 1 ? NAME_COLON.exec(whole) : null;
  if (one && names(one[1]).length) {
    names(one[1]).forEach(function (n) { add(n, one[2].trim(), false); });
    return jobs;
  }
  add(null, whole, true);
  return jobs;
}

/* "a, b, c" -> three names; anything that is not a name at all -> none, so
 * the caller falls back to treating the line as prose. */
function names(blob) {
  var out = String(blob).split(',').map(function (n) { return n.trim().toLowerCase(); })
                        .filter(function (n) { return /^[a-z0-9][a-z0-9_-]{0,31}$/.test(n); });
  var seen = {};
  return out.filter(function (n) {
    if (seen[n]) { return false; }
    seen[n] = true;
    return true;
  });
}

/* A typed line. Deliberately not a shell: the prompt is the rest of the line
 * verbatim, with no quoting rules to get wrong, because a prompt silently cut
 * at the first unescaped space is a wasted allowance.
 *
 * Anything that is not one of the verbs is a brief for a new agent, which is
 * what a box you type into should do. A line that STARTS WITH A SLASH is a
 * command and an unknown one is an error: that is the difference between a
 * typo in a command and a sentence, and it keeps a mistyped `/colect` from
 * quietly becoming an agent. Either way nothing is sent until the question in
 * the stream is answered.
 */
function parseLine(line) {
  var raw = String(line === null || line === undefined ? '' : line);
  line = raw.trim();
  if (!line) { return { verb: null }; }
  var slashed = line.charAt(0) === '/';
  if (slashed) { line = line.slice(1); }
  var parts = line.split(/\s+/);
  var verb = parts[0].toLowerCase();
  var rest = line.slice(parts[0].length).trim();
  var alias = { 'follow-up': 'followup', 'follow_up': 'followup', resume: 'followup',
                refresh: 'collect', ls: 'runs', '?': 'help', h: 'help' };
  verb = alias[verb] || verb;

  if (verb === 'help' || verb === 'collect' || verb === 'runs') { return { verb: verb }; }
  if (verb === 'followup') {
    var m = /^([^\s:]+)\s*:?\s*([\s\S]*)$/.exec(rest);
    if (!m || !m[1] || !m[2].trim()) {
      return { verb: null,
               error: 'followup needs a name and then what to ask, like  followup reviewer: ' +
                      'now say which to fix first' };
    }
    return { verb: 'followup', name: m[1], prompt: m[2].trim() };
  }
  if (verb === 'send') {
    if (!rest.trim()) {
      return { verb: null,
               error: 'send needs a brief. Write one, or several lines of  name: brief  to send ' +
                      'more than one agent at a time.' };
    }
    return { verb: 'send', rest: rest };
  }
  if (verb === 'stop') { return { verb: 'stop', name: rest.split(/\s+/)[0] || null }; }
  if (verb === 'report') {
    if (!rest) { return { verb: null, error: 'report needs an agent name' }; }
    return { verb: 'report', name: rest.split(/\s+/)[0] };
  }
  if (verb === 'use') {
    if (!rest) { return { verb: null, error: 'use needs a run id' }; }
    return { verb: 'use', run: rest.split(/\s+/)[0] };
  }
  if (verb === 'model') {
    if (!rest) { return { verb: null, error: 'model needs a name, or the word default' }; }
    var want = rest.split(/\s+/)[0];
    return { verb: 'model', model: want === 'default' ? null : want };
  }
  if (slashed) {
    return { verb: null,
             error: 'I do not have a command called "' + parts[0] + '". Type help to see what ' +
                    'there is, or write the brief without a slash and I will send it as an agent. ' +
                    'Nothing was sent, and nothing was spent.' };
  }
  // Not a command: a brief, or several. The caller turns it into jobs,
  // because it is the only place that knows what names the run already has.
  return { verb: 'send', rest: raw };
}

/* ------------------------------------------------------------ pure: theme */

/* Three states, in one button: follow the machine, or override it either way.
 * "system" is the default rather than a guess at what the user wants, and it
 * is the only one that changes when the machine does. */
var THEMES = ['system', 'light', 'dark'];

function nextTheme(current) {
  // Anything unrecognised counts as "system", so the next press starts the
  // cycle rather than appearing to do nothing.
  var i = THEMES.indexOf(current);
  if (i < 0) { i = 0; }
  return THEMES[(i + 1) % THEMES.length];
}

function resolveTheme(stored, prefersDark) {
  if (stored === 'light' || stored === 'dark') { return stored; }
  return prefersDark ? 'dark' : 'light';
}

function themeLabel(stored, prefersDark) {
  if (stored === 'light') { return 'Theme: light'; }
  if (stored === 'dark') { return 'Theme: dark'; }
  return 'Theme: following the system (' + (prefersDark ? 'dark' : 'light') + ')';
}

/* ------------------------------------------------------------ pure: charts */

function tokenBars(agents) {
  var rows = agents.map(function (a) {
    var tok = a.tokens || {};
    var inp = typeof tok.input_tokens === 'number' ? tok.input_tokens : null;
    var outp = typeof tok.output_tokens === 'number' ? tok.output_tokens : null;
    return { name: a.name, state: a.state, input: inp, output: outp, reported: inp !== null };
  });
  var max = 0;
  rows.forEach(function (r) { if (r.input > max) { max = r.input; } });
  rows.forEach(function (r) { r.pct = (max > 0 && r.reported) ? (r.input * 100 / max) : 0; });
  rows.sort(function (x, y) {
    if (y.pct !== x.pct) { return y.pct - x.pct; }
    return x.name < y.name ? -1 : 1;
  });
  return { rows: rows, max: max, any: max > 0 };
}

function timeline(agents, now) {
  var lanes = [];
  var t0 = null, t1 = null;
  agents.forEach(function (a) {
    var begin = a.queued_at || a.started_at;
    var ran = a.started_at || null;
    var end = a.ended_at || (ran ? now : null);
    if (begin === null || begin === undefined) { return; }
    if (t0 === null || begin < t0) { t0 = begin; }
    var last = end || begin;
    if (t1 === null || last > t1) { t1 = last; }
    lanes.push({ name: a.name, state: a.state, begin: begin, ran: ran, end: end,
                 live: !a.ended_at && !!ran });
  });
  if (!lanes.length) { return { lanes: [], span: 0, t0: 0, t1: 0 }; }
  var span = Math.max(1, t1 - t0);
  lanes.forEach(function (l) {
    var runFrom = l.ran === null ? l.begin : l.ran;
    l.waitLeft = (l.begin - t0) * 100 / span;
    l.waitWidth = Math.max(0, (runFrom - l.begin) * 100 / span);
    l.left = (runFrom - t0) * 100 / span;
    l.width = l.end === null ? 0 : Math.max(0.6, (l.end - runFrom) * 100 / span);
    l.seconds = l.end === null ? null : Math.round((l.end - runFrom) * 10) / 10;
  });
  return { lanes: lanes, span: span, t0: t0, t1: t1 };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { tokenBars: tokenBars, timeline: timeline, shortTokens: shortTokens,
                     describeStep: describeStep, nowLine: nowLine, parseLine: parseLine,
                     autoName: autoName, parseJobs: parseJobs,
                     nextTheme: nextTheme, resolveTheme: resolveTheme,
                     themeLabel: themeLabel };
}

/* ------------------------------------------------------------ the DOM */

function el(id) { return document.getElementById(id); }

function node(tag, cls, text) {
  var n = document.createElement(tag);
  if (cls) { n.className = cls; }
  if (text !== undefined && text !== null) { n.textContent = text; }
  return n;
}

function button(label, cls, onClick) {
  var b = node('button', 'act ' + (cls || ''), label);
  b.addEventListener('click', onClick);
  return b;
}

function say(text, bad) {
  state.stream.push({ kind: 'note', text: text, bad: bad, at: new Date() });
  render();
}

function phrase(parent, d) {
  var verb = node('span', 'verb', d.verb);
  parent.appendChild(verb);
  // A real space, not a CSS gap: this text is read aloud as well as looked at,
  // and "WroteI'll read only runner.py" is not a sentence.
  parent.appendChild(document.createTextNode(' '));
  var what = node('span', 'what');
  if (d.code) {
    var code = node('code', null, d.code);
    what.appendChild(code);
  } else {
    what.textContent = d.what + (d.where ? ' in ' + d.where : '');
  }
  parent.appendChild(what);
}

function agentCard(a) {
  var card = node('div', 'agent');
  var head = node('header');
  head.appendChild(node('span', 'who', a.name));
  head.appendChild(node('span', 'chip', a.model || 'default model'));
  var badge = node('span', 'state ' + a.state);
  badge.appendChild(node('span', 'dot'));
  badge.appendChild(node('span', null, a.state));
  head.appendChild(badge);
  head.appendChild(node('span', 'spacer'));
  var figures = [];
  if (a.tokens) { figures.push(shortTokens(a.tokens) + ' tokens'); }
  if (a.duration_s !== null && a.duration_s !== undefined) { figures.push(a.duration_s + 's'); }
  else if (a.started_at) { figures.push(Math.max(0, Math.round(Date.now() / 1000 - a.started_at)) + 's'); }
  if (figures.length) { head.appendChild(node('span', 'figure', figures.join(' / '))); }
  card.appendChild(head);

  var now = node('div', 'now');
  phrase(now, nowLine(a));
  card.appendChild(now);

  var steps = a.steps || [];
  if (steps.length) {
    var box = node('div', 'steps');
    var open = !!state.openSteps[a.name];
    var toggle = button((open ? 'Hide' : 'Show') + ' what it did  (' + steps.length + ' steps)',
                        'quiet', function () {
      state.openSteps[a.name] = !open;
      render();
    });
    toggle.className = '';
    box.appendChild(toggle);
    if (open) {
      var list = node('ol');
      steps.forEach(function (s) {
        var li = node('li', s.done ? '' : 'live');
        phrase(li, describeStep(s));
        list.appendChild(li);
      });
      box.appendChild(list);
    }
    card.appendChild(box);
  }

  if (a.state === 'done' && a.report) {
    var text = typeof a.report === 'string' ? a.report : JSON.stringify(a.report, null, 1);
    card.appendChild(node('div', 'answer', text));
  }
  if (a.state === 'failed') {
    card.appendChild(node('div', 'answer error',
                          a.error || ('it exited ' + (a.exit_code === null ? 'without a code' : a.exit_code))));
  }

  var foot = node('footer');
  if (a.state === 'running' || a.state === 'starting') {
    foot.appendChild(button('Stop', 'quiet', function () { stopOne(a.name); }));
  }
  if ((a.state === 'done' || a.state === 'failed') && a.thread_id) {
    foot.appendChild(button('Ask it one more thing', 'quiet', function () {
      el('box').value = 'followup ' + a.name + ': ';
      el('box').focus();
    }));
  }
  if (a.report_truncated) {
    foot.appendChild(node('span', 'figure', 'the whole answer is in ' + a.report_path));
  }
  if (foot.childNodes.length) { card.appendChild(foot); }
  return card;
}

var LANE = 20, BAR = 9, PAD_LEFT = 96, PAD_RIGHT = 84;

function svgEl(name, attrs) {
  var n = document.createElementNS('http://www.w3.org/2000/svg', name);
  Object.keys(attrs || {}).forEach(function (k) { n.setAttribute(k, attrs[k]); });
  return n;
}
function titled(n, text) {
  var t = svgEl('title', {});
  t.textContent = text;
  n.appendChild(t);
  return n;
}
function hatchDefs() {
  var defs = svgEl('defs', {});
  var pat = svgEl('pattern', { id: 'hatch', width: 6, height: 6,
                               patternUnits: 'userSpaceOnUse', patternTransform: 'rotate(45)' });
  pat.appendChild(svgEl('line', { x1: 0, y1: 0, x2: 0, y2: 6, class: 'c-hatch' }));
  defs.appendChild(pat);
  return defs;
}

function tokensChart(agents, width) {
  var data = tokenBars(agents);
  var height = data.rows.length * LANE + 6;
  var svg = svgEl('svg', { width: '100%', height: height, viewBox: '0 0 ' + width + ' ' + height,
                           role: 'img', preserveAspectRatio: 'none' });
  svg.appendChild(hatchDefs());
  var plot = width - PAD_LEFT - PAD_RIGHT;
  data.rows.forEach(function (r, i) {
    var y = i * LANE + 3;
    var label = svgEl('text', { x: PAD_LEFT - 8, y: y + BAR / 2, 'text-anchor': 'end', class: 'c-name' });
    label.textContent = r.name;
    svg.appendChild(label);
    svg.appendChild(svgEl('rect', { x: PAD_LEFT, y: y + 2, width: plot, height: BAR - 4, rx: 2, class: 'c-track' }));
    if (r.reported) {
      var w = Math.max(2, plot * r.pct / 100);
      svg.appendChild(titled(svgEl('rect', { x: PAD_LEFT, y: y, width: w, height: BAR, rx: 4, class: 'c-bar' }),
                             r.name + ': ' + r.input + ' in, ' + r.output + ' out'));
      if (r.state === 'failed') {
        svg.appendChild(svgEl('rect', { x: PAD_LEFT, y: y, width: w, height: BAR, rx: 4,
                                        fill: 'url(#hatch)' }));
      }
      var value = svgEl('text', { x: PAD_LEFT + w + 7, y: y + BAR / 2, class: 'c-value' });
      value.textContent = shortTokens({ input_tokens: r.input, output_tokens: r.output }) +
                          (r.state === 'failed' ? ', failed' : '');
      svg.appendChild(value);
    } else {
      var none = svgEl('text', { x: PAD_LEFT + 4, y: y + BAR / 2, class: 'c-none' });
      none.textContent = 'none reported yet';
      svg.appendChild(none);
    }
  });
  return svg;
}

function timelineChart(agents, width) {
  var data = timeline(agents, Date.now() / 1000);
  var height = data.lanes.length * LANE + 22;
  var svg = svgEl('svg', { width: '100%', height: height, viewBox: '0 0 ' + width + ' ' + height,
                           role: 'img', preserveAspectRatio: 'none' });
  svg.appendChild(hatchDefs());
  var plot = width - PAD_LEFT - PAD_RIGHT;
  data.lanes.forEach(function (l, i) {
    var y = i * LANE + 3;
    var label = svgEl('text', { x: PAD_LEFT - 8, y: y + BAR / 2, 'text-anchor': 'end', class: 'c-name' });
    label.textContent = l.name;
    svg.appendChild(label);
    if (l.waitWidth > 0.4) {
      svg.appendChild(titled(svgEl('rect', { x: PAD_LEFT + plot * l.waitLeft / 100, y: y + 2,
                                             width: Math.max(1, plot * l.waitWidth / 100),
                                             height: BAR - 4, rx: 2, class: 'c-wait' }),
                             l.name + ' waited for a free slot'));
    }
    if (l.width > 0) {
      var x = PAD_LEFT + plot * l.left / 100;
      var w = Math.max(2, plot * l.width / 100);
      svg.appendChild(titled(svgEl('rect', { x: x, y: y, width: w, height: BAR, rx: 4, class: 'c-bar' }),
                             l.name + ': ' + (l.seconds === null ? 'running' : l.seconds + 's')));
      if (l.state === 'failed') {
        svg.appendChild(svgEl('rect', { x: x, y: y, width: w, height: BAR, rx: 4, fill: 'url(#hatch)' }));
      }
      var value = svgEl('text', { x: x + w + 7, y: y + BAR / 2, class: 'c-value' });
      value.textContent = l.live ? 'running' : (l.seconds + 's' + (l.state === 'failed' ? ', failed' : ''));
      svg.appendChild(value);
    } else {
      var none = svgEl('text', { x: PAD_LEFT + plot * l.waitLeft / 100 + 4, y: y + BAR / 2, class: 'c-none' });
      none.textContent = 'not started';
      svg.appendChild(none);
    }
  });
  svg.appendChild(svgEl('line', { x1: PAD_LEFT, x2: PAD_LEFT + plot, y1: height - 14,
                                  y2: height - 14, class: 'c-axis' }));
  [0, 0.5, 1].forEach(function (f) {
    var t = svgEl('text', { x: PAD_LEFT + plot * f, y: height - 3,
                            'text-anchor': f === 0 ? 'start' : (f === 1 ? 'end' : 'middle'),
                            class: 'c-tick' });
    t.textContent = Math.round(data.span * f * 10) / 10 + 's';
    svg.appendChild(t);
  });
  return svg;
}

function chartsBlock(agents) {
  var wrap = node('div', 'charts');
  var a = node('div', 'chart-card');
  a.appendChild(node('h4', null, 'Tokens, per agent'));
  var ah = node('div', 'chart');
  ah.appendChild(tokensChart(agents, 420));
  a.appendChild(ah);
  a.appendChild(node('p', null, 'In / out. An agent that has reported nothing yet gets no bar.'));
  wrap.appendChild(a);

  var b = node('div', 'chart-card');
  b.appendChild(node('h4', null, 'When they ran'));
  var bh = node('div', 'chart');
  bh.appendChild(timelineChart(agents, 420));
  b.appendChild(bh);
  b.appendChild(node('p', null, 'Grey is the wait for a free slot. Bars that line up ran at the same time.'));
  wrap.appendChild(b);
  return wrap;
}

function render() {
  var stream = el('stream');
  var stuck = stream.scrollHeight - stream.scrollTop - stream.clientHeight < 80;
  var inner = node('div', 'inner');

  // Built here, not fished out of the document with getElementById. The first
  // version kept the empty state as a node in index.html and moved it in and
  // out - and the line below wipes the stream, which took that node out of
  // the document for good. Every render after the first one then threw on
  // `null.hidden`, so the page froze on its first paint and a run that was
  // already finished looked perfectly fine.
  if (!state.stream.length && !state.agents.length) {
    var empty = node('div', 'empty');
    empty.appendChild(node('h2', null, 'Nobody is out yet.'));
    var p = node('p');
    p.appendChild(document.createTextNode('Type '));
    p.appendChild(node('code', null, 'send reviewer: read src/ and name the three worst bugs'));
    p.appendChild(document.createTextNode(' below. Each agent spends one turn of your ChatGPT '
      + 'allowance, and nothing is sent until you confirm.'));
    empty.appendChild(p);
    inner.appendChild(empty);
  }

  state.stream.forEach(function (entry) {
    var turn = node('div', 'turn');
    if (entry.kind === 'you') {
      turn.appendChild(node('div', 'you', entry.text));
    } else if (entry.kind === 'note') {
      var n = node('div', 'note' + (entry.bad ? ' bad' : ''));
      n.appendChild(node('span', 'at', entry.at.toTimeString().slice(0, 8)));
      n.appendChild(node('span', null, entry.text));
      turn.appendChild(n);
    } else if (entry.kind === 'confirm') {
      var box = node('div', 'confirm');
      box.appendChild(node('p', null, entry.text));
      var buttons = node('div', 'buttons');
      buttons.appendChild(button(entry.yes, 'primary', function () { confirmYes(entry); }));
      buttons.appendChild(button('Cancel', '', function () { confirmNo(entry); }));
      box.appendChild(buttons);
      turn.appendChild(box);
    } else if (entry.kind === 'run') {
      var any = false;
      entry.names.forEach(function (name) {
        var a = state.byName[name];
        if (!a) { return; }
        any = true;
        turn.appendChild(agentCard(a));
      });
      if (any && entry.names.length > 1) {
        turn.appendChild(chartsBlock(entry.names.map(function (n) { return state.byName[n]; })
                                                .filter(Boolean)));
      }
    }
    inner.appendChild(turn);
  });

  stream.textContent = '';
  stream.appendChild(inner);
  if (stuck) { stream.scrollTop = stream.scrollHeight; }

  el('run-name').textContent = state.run || 'no run yet';
  var counts = {};
  state.agents.forEach(function (a) { counts[a.state] = (counts[a.state] || 0) + 1; });
  el('run-tally').textContent = state.agents.length
    ? Object.keys(counts).sort().map(function (k) { return counts[k] + ' ' + k; }).join(', ')
    : '';
  el('stop-all').hidden = !(counts.running || counts.starting);

  var rail = el('runs');
  if (rail.dataset.list !== state.runs.join(',') + '|' + state.run) {
    rail.dataset.list = state.runs.join(',') + '|' + state.run;
    rail.textContent = '';
    state.runs.forEach(function (rid) {
      var b = node('button', null, rid);
      b.setAttribute('aria-current', rid === state.run ? 'true' : 'false');
      b.addEventListener('click', function () { useRun(rid); });
      rail.appendChild(b);
    });
  }
}

/* ------------------------------------------------------------ actions */

function poll() {
  var want = state.run || '';
  return api('/api/state' + (want ? '?run=' + encodeURIComponent(want) : ''))
    .then(function (data) {
      state.failed = 0;
      var firstLook = state.run === null;
      state.run = data.run_id;
      state.runs = data.runs;
      state.agents = data.agents;
      state.byName = {};
      data.agents.forEach(function (a) { state.byName[a.name] = a; });
      el('version').textContent = data.version;
      if (firstLook && data.agents.length) {
        state.stream.push({ kind: 'run', run: data.run_id,
                            names: data.agents.map(function (a) { return a.name; }) });
      } else {
        adopt(data.agents);
      }
      render();
    })
    .catch(function (err) {
      state.failed += 1;
      if (state.failed === 1) { say('cannot read the run: ' + err.message, true); }
    });
}

/* An agent that appeared without this page asking - a follow-up turn, or
 * another window's dispatch - still belongs on screen. */
function adopt(agents) {
  var shown = {};
  state.stream.forEach(function (e) {
    if (e.kind === 'run') { e.names.forEach(function (n) { shown[n] = true; }); }
  });
  var fresh = agents.filter(function (a) { return !shown[a.name]; })
                    .map(function (a) { return a.name; });
  if (fresh.length) {
    state.stream.push({ kind: 'run', run: state.run, names: fresh });
  }
}

function useRun(rid) {
  state.run = rid;
  state.stream = [];
  state.openSteps = {};
  api('/api/state?run=' + encodeURIComponent(rid)).then(function (data) {
    state.agents = data.agents;
    state.byName = {};
    data.agents.forEach(function (a) { state.byName[a.name] = a; });
    state.runs = data.runs;
    state.stream.push({ kind: 'run', run: rid,
                        names: data.agents.map(function (a) { return a.name; }) });
    render();
  }).catch(function (err) { say(err.message, true); });
}

function stopOne(name) {
  api('/api/stop', { method: 'POST', body: { run_id: state.run, name: name } })
    .then(function (res) {
      if (res.stopped.length) {
        say('stopped ' + res.stopped.join(', ') + '. What it spent is not refunded.');
      }
      (res.left || []).forEach(function (x) { say(x.name + ' was not stopped: ' + x.why, true); });
      poll();
    })
    .catch(function (err) { say('stop: ' + err.message, true); });
}

function confirmYes(entry) {
  entry.done = true;
  state.stream = state.stream.filter(function (e) { return e !== entry; });
  var payload = entry.payload;
  if (entry.what === 'send') {
    api('/api/send', { method: 'POST', body: payload })
      .then(function (res) {
        state.run = res.run_id;
        state.stream.push({ kind: 'run', run: res.run_id,
                            names: payload.jobs.map(function (j) { return j.name; }) });
        say('sent ' + payload.jobs.map(function (j) { return j.name; }).join(', ') +
            ' on run ' + res.run_id +
            (res.queued ? ' (' + res.queued + ' queued behind it)' : ''));
        if (!res.launched) { say('nothing started; the run directory is ' + res.run_dir, true); }
        poll();
      })
      .catch(function (err) { say('send: ' + err.message, true); render(); });
  } else {
    api('/api/followup', { method: 'POST', body: payload })
      .then(function (res) {
        say('resumed ' + payload.name + ' as ' + res.name + ' on its own thread. ' +
            'A resumed turn carries no sandbox flag.');
        poll();
      })
      .catch(function (err) { say('follow up: ' + err.message, true); render(); });
  }
  render();
}

function confirmNo(entry) {
  state.stream = state.stream.filter(function (e) { return e !== entry; });
  say('not sent, nothing spent');
}

var HELP = [
  'just type a brief         one agent goes out with it, named from the brief',
  'name: brief               name it yourself',
  'a, b, c: brief            the same brief to three agents, independently',
  'one per line              a line each, and one agent each',
  'send ...                  all of the above, said out loud',
  'followup NAME: ask this   one more turn on an agent that finished (asks first)',
  'stop [NAME]               signal what is still running',
  'collect                   look again now, and start anything queued',
  'report NAME               put that agent’s whole answer in the stream',
  'runs / use RUN_ID         the runs on this machine, and which one to watch',
  'model NAME | default      the model the next send asks for',
  'help                      this'
];

function run(cmd, typed) {
  if (cmd.error) { say(cmd.error, true); return; }
  if (!cmd.verb) { return; }
  if (cmd.verb === 'help') { HELP.forEach(function (l) { say(l); }); return; }
  if (cmd.verb === 'collect') { poll().then(function () { say('looked again; anything queued has started'); }); return; }
  if (cmd.verb === 'runs') {
    if (!state.runs.length) { say('no runs yet'); return; }
    state.runs.slice(0, 8).forEach(function (r) { say(r + (r === state.run ? '   <- watching' : '')); });
    return;
  }
  if (cmd.verb === 'use') { useRun(cmd.run); return; }
  if (cmd.verb === 'model') {
    state.model = cmd.model;
    say('the next send will ask for ' + (cmd.model || "codex's own default"));
    return;
  }
  if (cmd.verb === 'stop') { stopOne(cmd.name); return; }
  if (cmd.verb === 'report') {
    api('/api/report?name=' + encodeURIComponent(cmd.name) +
        (state.run ? '&run=' + encodeURIComponent(state.run) : ''), { text: true })
      .then(function (text) { say(text || '(the report is empty)'); })
      .catch(function (err) { say(cmd.name + ': ' + err.message, true); });
    return;
  }
  if (cmd.verb === 'send') {
    var jobs = parseJobs(cmd.rest, state.byName);
    if (!jobs.length) { say('there is nothing to send', true); return; }
    var payload = { jobs: jobs.map(function (j) { return { name: j.name, prompt: j.prompt }; }) };
    if (state.model) { payload.model = state.model; }
    var who = jobs.map(function (j) { return j.name; }).join(', ');
    // The cost is per agent, so the question has to say how many. "That
    // spends one turn" in front of six agents would be a lie by template.
    var cost = jobs.length === 1 ? 'one turn' : jobs.length + ' turns';
    state.stream.push({ kind: 'confirm', what: 'send', payload: payload, yes: 'Yes, send ' +
                          (jobs.length === 1 ? 'it' : 'them'),
                        text: 'Send ' + (jobs.length === 1 ? 'one agent' : jobs.length + ' agents') +
                              ' (' + who + ') on ' + (state.model || "codex's default model") +
                              '? That spends ' + cost + ' of your ChatGPT allowance, and a model ' +
                              'your plan does not cover fails the agent after it starts.' });
    render();
    return;
  }
  if (cmd.verb === 'followup') {
    var body = { run_id: state.run, name: cmd.name, prompt: cmd.prompt };
    if (state.model) { body.model = state.model; }
    state.stream.push({ kind: 'confirm', what: 'followup', payload: body, yes: 'Yes, ask it',
                        text: 'Give ' + cmd.name + ' one more turn? It keeps everything it already ' +
                              'read, and it spends one more turn of your allowance.' });
    render();
  }
}

function submit() {
  var box = el('box');
  var text = box.value;
  if (!text.trim()) { return; }
  box.value = '';
  box.style.height = 'auto';
  state.stream.push({ kind: 'you', text: text.trim() });
  run(parseLine(text), text);
  render();
}

function prefersDark() {
  try {
    return !!(window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches);
  } catch (e) {
    return false;
  }
}

function applyTheme() {
  var stored = null;
  try { stored = localStorage.getItem('field-agent-theme'); } catch (e) { stored = null; }
  var dark = prefersDark();
  // The attribute is set only for an override. Left off, the media query in
  // the stylesheet does the work, so the page follows the machine live.
  if (stored === 'light' || stored === 'dark') {
    document.documentElement.setAttribute('data-theme', stored);
  } else {
    document.documentElement.removeAttribute('data-theme');
  }
  var button = el('theme');
  if (button) { button.textContent = themeLabel(stored, dark); }
  return resolveTheme(stored, dark);
}

function cycleTheme() {
  var stored = null;
  try { stored = localStorage.getItem('field-agent-theme'); } catch (e) { stored = null; }
  var next = nextTheme(stored === 'light' || stored === 'dark' ? stored : 'system');
  try {
    if (next === 'system') { localStorage.removeItem('field-agent-theme'); }
    else { localStorage.setItem('field-agent-theme', next); }
  } catch (e) { /* a browser with storage off still gets the change, just not kept */ }
  applyTheme();
  render();
}

function start() {
  applyTheme();
  el('theme').addEventListener('click', cycleTheme);
  try {
    var mq = window.matchMedia('(prefers-color-scheme: dark)');
    if (mq.addEventListener) { mq.addEventListener('change', applyTheme); }
  } catch (e) { /* older browser: the page still follows on reload */ }
  if (!TOKEN) {
    state.stream.push({ kind: 'note', bad: true, at: new Date(),
                        text: 'This page was opened without the token from the link the server '
                              + 'printed, so it cannot read anything. Open the link again from '
                              + 'the terminal where you ran field-agent serve.' });
    render();
    return;
  }
  var box = el('box');
  box.addEventListener('input', function () {
    box.style.height = 'auto';
    box.style.height = Math.min(180, box.scrollHeight) + 'px';
  });
  box.addEventListener('keydown', function (e) {
    if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); submit(); }
  });
  el('go').addEventListener('click', submit);
  el('new-run').addEventListener('click', function () {
    state.stream = [];
    state.openSteps = {};
    say('ready. The next send starts a new run.');
    el('box').focus();
  });
  el('stop-all').addEventListener('click', function () { stopOne(null); });
  poll();
  state.timer = setInterval(poll, POLL_MS);
}

if (typeof document !== 'undefined') { start(); }
