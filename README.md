# field-agent

**Send several Codex agents out on jobs and collect their reports.** A Claude Code plugin,
an MCP server, and a command you can type yourself: Claude starts up to six `codex exec` processes at once — each with its own brief,
working directory and sandbox — and reads back what they found.

Every agent runs on the **ChatGPT subscription you already pay for**. There is no API-key path
at all: field-agent does not read, pass or fall back to `OPENAI_API_KEY`, and if codex is not
signed in with ChatGPT it says so and stops rather than offering you a billed alternative.

Zero dependencies. Python 3.8+, standard library only.

## What it is for

Three reasons to send an agent rather than doing the work here:

- **An independent read.** A model that did not write the code reviewing the code.
- **Work that would not fit.** An audit across a repository that would swamp this conversation.
- **Several things at once.** Four directories, four agents, one wait.

It is a launcher and a collector. It does not summarise, rank or merge what the agents say, and
it never starts an agent outside an explicit tool call.

## Install

```
/plugin marketplace add TeeScape/field-agent
/plugin install field-agent@field-agent
```

Needs the [Codex CLI](https://github.com/openai/codex), signed in:

```bash
brew install --cask codex    # or: npm install -g @openai/codex
codex login                  # choose ChatGPT, not an API key
```

For the command-line front end, put the repository's `bin` on your `PATH` (nothing is
installed, and it runs from a clone whether or not the plugin is installed):

```bash
export PATH="$PATH:/path/to/field-agent/bin"
```

## The tools

| tool | spends quota | what it does |
|---|---|---|
| `check_setup` | no | is codex installed, signed in, and with what inherited |
| `dispatch` | **yes** | start up to six agents, return immediately |
| `collect` | no new turn | read reports; also starts anything still queued |
| `follow_up` | **yes** | one more turn to an agent that already ran, keeping its context |

A job is a name, a prompt, and optionally a `cwd`, `writable`, `add_dir`, `worktree`, a
`schema` for a structured answer, or a `review` block that runs `codex exec review` instead.

```
Sent 3 agents on the ChatGPT plan.
  review-api     running  ~/work/api
  audit-css      running  ~/work/web
  check-docs     queued
```

## The same thing, typed

`bin/field-agent` is the command-line front end. It is not a reimplementation: it imports the
server and calls the same four functions behind the tools, so the queue, the state machine, the
sandbox guard and the environment scrubbing have exactly one implementation and cannot drift
apart. Nothing is needed to use it beyond what the plugin already needs.

```bash
field-agent doctor                      # the check_setup report
field-agent send reviewer "read src/ and name the three worst bugs" --wait 180
field-agent send a @brief-a.txt b @brief-b.txt --parallel 2
field-agent collect --wait 120          # the latest run, draining its queue
field-agent report reviewer             # that agent's whole answer, on stdout
field-agent runs
field-agent follow-up reviewer "now say which to fix first"
field-agent stop
```

It differs from the tools in four deliberate ways:

- **The wording is for a person.** The tool results are written to a model ("this spends the
  user's quota", "do not start more"). Reusing those strings at a shell would address the
  reader as a third party, so every subcommand renders its own text from the structured result.
- **`report` does not truncate.** `collect` cuts a report at 64 KiB because its answer goes
  into a model's context window. `field-agent report NAME` is going into a pipe, so it hands
  over the file the agent actually wrote, whole.
- **Exit codes, because scripts read them.** `0` did it, `1` refused or failed, `2` you typed
  it wrong, `3` the run **finished** and at least one agent failed. Without the last one no
  pipeline built on this would ever notice a failure — and `3` is terminal-only on purpose: the
  first version returned it the moment any agent read as failed, which is worse than silence,
  because queued agents only ever start inside `collect`, so a caller treating `3` as "stop
  collecting" would abandon agents it had already paid for.
- **A prompt can come from a file.** `@path` reads a file and `-` reads stdin. Both exist for
  one reason: a prompt spelled out on the command line sits in this process's `argv`, where
  every other process of the same user can read it. The MCP server has the same exposure one
  step further down and it is recorded below; here you can avoid it.

- **`stop` identifies the process before it signals one.** It is the only irreversible thing
  here, so it is the only place that asks a positive question. See below.

`--json` on `doctor`, `send`, `collect`, `follow-up`, `runs` and `stop` prints the same
`structuredContent` the MCP tool returns, for feeding something else — exactly one JSON
document and no prose, `--wait` included, where the wait's result and what the dispatch did
come back merged into one object.

What it does **not** have is a per-job flag soup: the shorthand applies every flag to every
agent in the call, and anything finer takes `--jobs-file` with the same JSON the `dispatch`
tool accepts. A half-flexible argv parser that silently applied `--writable` to the wrong
agent would be worse than no shorthand at all.

### The live screen

`field-agent ui` is a screen that answers "how many are out, on what model, doing what" without
you asking again, with a box at the bottom to type into.

```
field-agent 0.5.0                                        run 20261202-001100-aa31bc
5 agents: 1 done, 1 failed, 1 queued, 2 running        queue drains here - type help
-----------------------------------------------------------------------------------
NAME           STATE     MODEL            TOKENS       TIME    DOING
runner         running   default          45.8k/95     9s      $ cat mcp/runner.py
server         running   gpt-6.2-astra    -/-          3s      thinking: what reser~
fake           done      default          40.7k/94     10.2s   It prints an error to~
audit          queued    gpt-6-astra      -/-          -       waiting for a free slot
css            failed    default          -/-          4.0s    failed: The 'gpt-6-pro~
-----------------------------------------------------------------------------------
00:11:00  sent 3 agents on run 20261202-001100-aa31bc
00:11:02  css failed after 4s
-----------------------------------------------------------------------------------
> send reviewer read src/ and report
```

`send`, `followup`, `collect`, `stop`, `report`, `runs`, `use RUN_ID`, `model NAME`, `help`,
`quit`. A prompt is the rest of the line, verbatim — there are no quoting rules here to get
wrong, and a prompt silently cut at the first unescaped space is a wasted allowance. The two
commands that spend — `send` and `followup` — put a `[y/N]` question where the prompt line was
and do nothing until you answer, so neither can happen on one keystroke.

Three things worth knowing about it:

- **The `DOING` column is read from codex's own event stream**, not guessed from the state word:
  the shell command it is running right now, the message it just wrote, the file it changed.
  codex wraps every command in your login shell, so `/bin/zsh -lc 'cat x.py'` is unwrapped to
  `$ cat x.py` rather than spending two thirds of the column saying "a command".
- **The model comes from what we recorded, because it is not in the stream.** codex's
  `thread.started` carries a thread id and nothing else, so `dispatch` and `follow_up` now write
  the resolved model into each agent's `meta.json`. `default` means codex's own default was used.
- **Refreshing drains the queue**, exactly as `collect` does — a queued agent only ever starts
  when something looks at the run, and its allowance was approved when it was sent. The header
  says so, because a screen that quietly started agents would be the worst kind of surprise.
  Leaving the screen stops nothing: it prints which agents are still out and how to collect them.

No curses, no `rich`, no `textual` — ANSI escapes, `termios` and `select`, all standard library,
because a watch screen is not worth this project's first dependency. The layout is a pure
function from the agents on disk to a list of lines, which is how the suite asserts on a whole
screen with no terminal involved; the terminal half gets a real pty.

### An application

`field-agent serve` is a page you talk to: a composer at the bottom, your typed line in the
stream, and a card per agent that fills in while it works.

```
send reviewer: read src/ and tell me what is wrong
```

The card carries the agent's name, its model, a state with a pulse while it runs, its tokens
and its elapsed time — and under that, **one line saying what it is doing right now, in words**:
`Reading README.md`, `Searching for needle in src/`, `Thinking`, `Wrote the answer`. Expand it
and the whole trail is there, numbered, in the same words. That comes from codex's own event
stream, which reports its work as items; `read_events` keeps them, one entry per piece of work
rather than one per event, because codex reports the same item started and then completed and a
list showing both reads as the agent doing everything twice.

**Type a brief and one agent goes out with it.** You do not have to name it: the name is taken
from the brief itself (`Read README.md and summarise it` → `read-readme-summarise`), kept inside
what a directory name allows, and made unique against the names the run already has. Text with
no Latin letters in it at all — most of the languages in the world — still gets a name rather
than a refusal, so it falls back to `ask`. Name it yourself with `send reviewer: ...` when you
want to.

**Several at once, from one box.** A line each sends an agent each, and names on one line send
the same brief to all of them — which is the independent-reads case, three models that did not
write the code looking at it separately:

```
runner: read mcp/runner.py and say what MAX_STEPS is for
web:    read mcp/web.py and say which interface it binds
tests:  read tests/run.sh and say roughly how many checks are in it

a, b, c: read src/auth.py and tell me what is wrong with it
```

It is every line or none: a block where only some lines look like a name and a colon is one
brief that happens to contain a colon, because guessing which is which would spend an allowance
on the wrong thing. The question that follows says how many agents and how many turns — "that
spends one turn" in front of six agents would be a lie by template.

A line that **starts with a slash** is a command, and an unknown one is an error: that is the
difference between a typo in a command and a sentence, and it keeps a mistyped `/colect` from
quietly becoming an agent.

Only `send` and `followup` spend anything, and neither happens on one keystroke: both put a
question in the stream with **Yes** and **Cancel** — naming the agent it is about to create —
and nothing is sent until you answer.

The two charts are at the end of a run with more than one agent.


`field-agent serve` puts the same thing on a local page, for when a terminal is not where you
are looking.

```bash
field-agent serve --open
# field-agent web on http://127.0.0.1:8787/?t=<token>
```

One table of agents with state, model, tokens, elapsed time and the same `DOING` column the
terminal screen draws, a tab to send from with a dry run next to the send button, and the
setup report. It polls; it holds no state of its own; every number on it is read off disk
through `read_agent` at the moment it is asked for, so the page and the terminal cannot
disagree about what is happening.

Two charts sit above the log, drawn as inline SVG from the same data the table shows:

- **Tokens, per agent** — ranked horizontal bars in one hue, because the job is magnitude and
  a single series needs no legend and nothing to tell apart. An agent that has reported no
  usage gets a track and the words "none reported yet", never a zero-width bar: a bar of
  nothing reads as "it used nothing", and what is true is that codex has not said yet.
- **When they ran** — one lane per agent on a shared time axis, from the moment the run was
  written. Grey is the wait for a free slot, and bars that line up ran at the same time. A
  duration alone cannot say whether two agents overlapped, which is the one question
  `max_parallel` exists to answer; this is why `read_agent` reports `started_at`, `ended_at`
  and `queued_at` rather than only `duration_s`.

The two colours that carry meaning — `#007aff` for a bar and the reserved `#c32f2f` for a
failure — were put through the palette validator together rather than eyeballed: deutan ΔE
31.3, normal-vision ΔE 36.8, both over 3:1 against white. The grey is de-emphasis, not a
series, and always arrives with a direct label. The geometry behind both charts is two
functions that take data and return numbers, so the suite checks the arithmetic with node and
no browser; the drawing on top of them is checked by looking at it.

**The security of it, since this is the only part of field-agent that opens a socket and what
is on the other side of a socket can spend money.** Each of these is a test, not a claim:

- It binds `127.0.0.1`. Not `0.0.0.0`, and there is no flag to make it one.
- Loopback is not a boundary a browser respects: any page you have open can `POST` to
  `http://127.0.0.1:8787/api/send`. So every call needs a token and it must arrive in a
  **header** — a cross-site form post cannot set one, and the preflight that would ask
  permission is answered `403`. The token in the query string is refused too, because that is
  the form a hostile page could produce.
- The token is made per run of the server, lives in memory, and is never written to disk. It
  reaches the page once in the URL, and the page removes it from the address bar on its first
  line of work so it is not in history, in a referrer, or on screen.
- No `Access-Control-Allow-Origin` is ever sent, so another site cannot read an answer even if
  it manages to make the request. An `Origin` header, if the browser sent one, must be ours.
- Nothing takes a path from the request: three files are served by name from a dict, so there
  is no traversal to get wrong.

**Dark mode is selected, not flipped.** It follows the machine until you press the theme
button in the rail, which cycles system → light → dark and is remembered. Every value in it was
chosen against the dark surface and measured rather than derived by inverting the light one:
the accent is `#d07a58`, inside the dark lightness band — where the light coral is not — and
5.21:1 against the card, which is enough for the text it also has to be; ink 13.47:1, muted
6.50:1, the three states 6.59:1 to 8.76:1. The surfaces stay warm, because a warm paper that
turns cold grey at night is two products. The suite checks the stylesheet structurally: every
token whose value is a colour exists in both themes, the follow-the-system block matches the
override one, and no colour is left outside either.

No CDN, no webfont fetch, no framework, no build step — the page's own `Content-Security-Policy`
forbids every origin but itself. The design is the project default (DIS v1, Modern SaaS flat):
hairline borders rather than shadows, solid `#007aff`, square-ish badges, underline tabs,
tabular numerals so a column of token counts does not jitter on every poll.

## Three limits, stated rather than discovered

- **Queued agents do not start by themselves.** Beyond `max_parallel` (default 3) they wait, and
  they begin only inside a `collect` call. There is no daemon, no timer, nothing runs while you
  are away. Dispatch six and never collect and three of them never ran. `done` stays false while
  anything is queued, and `dispatch` says so in its own output.
- **`review` and `follow_up` agents carry no sandbox.** `codex exec review` and
  `codex exec resume` reject `--sandbox` outright — exit 2, before any model call — so those two
  are less constrained than an ordinary agent. That is codex's shape, not a missing feature here.
- **An agent that looks alive for more than twelve hours is called failed.** A pid says a
  process exists, not that it is *our* process: after a reboot the number can belong to anything.
  field-agent checks the process start time against the job's, and bounds the rest with time.
- **Two writable agents in one directory will corrupt each other's work.** field-agent cannot
  detect the race. Separate directories, or `worktree: true`.

## Decisions worth knowing about

**stdin is always `/dev/null`.** `codex exec` reads stdin whenever it is not a TTY — even when
the prompt arrived as an argument — and blocks for an EOF that a parent's pipe never sends. That
is a hang with no output and no timeout. The test suite fails loudly if a child ever gets
anything else.

**`--ignore-user-config` is passed by default.** `~/.codex/config.toml` can point
`openai_base_url` at another provider entirely; on the machine this was built on it does, and a
local server is listening. For an unattended fan-out, silently running somewhere else is worse
than losing a model preference — and `~/.field-agent/config.json` can set the model back. Set
`"user_config": true` there to inherit it anyway.

**Read-only unless asked.** `-s read-only` is the default; `writable: true` gives
`-s workspace-write` scoped to the job's directory.

**A job is claimed before it is spawned**, with an `O_EXCL` file. Recording the pid only after
the spawn left a window where the job still read as *queued*, so a second drain — another
`collect`, another session sharing `~/.field-agent`, a restart at the wrong moment — would start
it again: two codex children in one directory, two allowances spent, one of them orphaned.

**A claim is part of the state, not a side note.** `read_agent` used to ignore the claim file,
so a server that died between claiming a job and recording it left the job reading *queued*
forever: every later drain lost the claim, and a lost claim charges a slot, so nothing else
started either. A claim now reads as `starting` while it is fresh, and is taken back only with
evidence that nothing ever launched — no pid, no exit code, and an empty event stream. With
evidence that something *did* launch, the job is `failed`, not retried: a second codex on a live
session is the worse outcome.

**A lost pid does not kill a live agent.** The pid is recorded after the spawn, and that write
can fail. The agent is already running and spending quota, so the failure is logged and the
child is left alone — `read_agent` keeps calling it running because codex is writing events —
and `drain` re-reads the job before writing `failed` over anything. `started_at` is now the
pre-spawn time and is never moved, because setting it again afterwards put it *later* than the
child's own start and the recycled-pid check then read a live wrapper as a stranger.

**Follow-ups queue like everything else.** `follow_up` is the third launch path and used to be
the only one that ignored `max_parallel`, and it accepted a *running* agent — a thread id
appears on codex's first line, so "resume a finished agent" was documented and never enforced.
Both are now refused, and a refused follow-up gives its reserved turn number back.

**Run ids carry random bytes, not the server's pid.** The first version used the pid, which is
constant for the server's lifetime, so two dispatches inside one second produced the same id; the
second overwrote the first's `run.json` and its agents became invisible while still spending
quota. Both of these are now things the test suite goes red about.

**An object in a `schema` must name its fields.** `{"type": "object"}` with nothing in it was
this suite's own example and came out of the strictener unchanged — nothing to list, so no
`additionalProperties` and no `required`. The API rejects that *after* the agent is running,
which is the one failure the strictener exists to prevent, so it is refused here instead.

**A `schema` is made strict before it is sent.** The API rejects any object that does not set
`additionalProperties: false`, at every level including nested ones — and it rejects it *after*
the agent is running, so the allowance is already gone. Three real agents died that way on the
first live run; now every object in a schema gets `additionalProperties: false` and a complete
`required` list on the way out.

**A failed turn says why.** The reason sits in the agent's own event stream as an `error` or
`turn.failed` record. Those same three agents reported only "the output is not valid JSON" —
true, the file was empty — while `Invalid schema for response_format` lay unread one file away.

**An argument name it does not know is an error, not a shrug.** Every schema said
`additionalProperties: false` and nothing enforced it, so `wait_s` instead of `wait_seconds`
read as "do not wait" and `collect` answered *still running* the instant it was called — which
looks exactly like a tool ignoring its own argument. A near-miss key now comes back as
`-32602` naming the key and listing the ones that exist, before anything runs.

**Everything it writes is `0700`/`0600`.** Prompts, argv and reports are the user's business.
That was half true until 0.3.1: `events.jsonl`, `stderr.log`, the wrapper's `exit` file and
codex's own report were created with ordinary modes, so under the usual `umask 022` they came
out `0644`. The `0700` parent hid it, which is not the same as it not being so. The server
opens its own two at `0600` and the child runs under `umask 077`.

**A name in `run.json` is checked as a path, not just as a word.** The index is a file on disk,
and the point of the checks is not what dispatch writes but what could be there instead. A
symlinked agent directory passed the component filter and read somebody else's directory as
this agent's report; an agent's name now comes from its directory entry rather than from its
own `meta.json`, which `drain` was turning back into a path.

**The saved argv is re-checked properly.** Everything after a bare `--` is a positional, so a
brief that discusses `--yolo` is a string — the first version refused those jobs outright. And
an attached value is read as a value: `--sandbox=danger-full-access` used to walk past a guard
that only knew the standalone word.

**The exit code is recorded by a one-line `sh` wrapper**, because an agent outlives the tool
call that started it and nobody is left to `wait()` for it. The wrapper passes argv through
untouched, so a prompt full of quotes is not a quoting problem.

**But something still has to `wait()`.** Reading the exit code out of a file meant nothing ever
did, and a finished child stays a zombie until its parent waits for it — one defunct process per
agent, for the life of the server, each holding its pid, which `ps -p` keeps answering for. The
server now tracks the pids it started and reaps them without blocking, on every `collect` poll
and before every spawn. Only its own: a bare `waitpid(-1)` would race `check_setup`'s own
`subprocess.run` and steal its status.

**`stop` will not signal a pid it cannot positively identify.** The obvious implementation asks
`runner.alive(pid, started_at)`, which is what everything else in field-agent asks, and it is
wrong for this one job. `alive` rules a pid out when the process began *before* the recorded
start — but a pid recycled after a reboot belongs to a process that began *after* it, which is
the only way a stale pid can be live at all. So `alive` calls a stranger alive, `read_agent`
goes on reporting the agent as `running` for twelve hours, and a `stop` built on that answer
sends `SIGTERM` to an unrelated **process group**. That is not a theory: a `sleep` started now,
with a `started_at` two hours old, passes `alive`, and the suite now holds that case with a real
bystander process that has to survive it.

So `stop` asks two positive questions instead, and treats anything it cannot answer as a no:
the process must have begun within two minutes of the time we recorded starting it, and its
command line must still name this agent's own directory (it does — the wrapper's `$0` is that
directory's `exit` file). An agent in `starting` with no pid recorded yet is reported as not
stopped, by name, rather than counted as already finished.

## The protocol end of it

Worth stating because a stdio server is easy to get almost right:

- stdin is **UTF-8 or a parse error**. A bad byte used to kill the server; the fix for that was
  `errors="replace"`, which went too far the other way — a mangled byte inside an id became
  U+FFFD and got a *success* response, as if the client had sent that.
- one line is one frame, with a ceiling on it, refused before it is parsed
- `NaN` and `Infinity` are valid to Python's JSON parser and invalid JSON to everyone else. An
  id containing one produced an error response that itself contained a bare `NaN`.
- an id is a string or a number. An object or an array is not one, and is never echoed back,
  including from the encoder's own fallback path.
- a notification is a message with **no** id. An explicit `"id": null` is malformed, and
  treating the two the same meant a client that sent one got silence and no reason.
- `jsonrpc` must be `"2.0"`; `initialize` needs a protocol version and a client name, and a
  second handshake on one connection is refused
- `-32602` for a bad argument, including a tool name that is not a string — that one used to
  raise on an unhashable dict key and come back as `-32603`, a server fault for a caller's
  mistake. `isError: true` stays for a tool that ran and could not do the job.

## State

Runs live in `~/.field-agent/runs/<run_id>/<agent>/` — the exact argv, the event stream, stderr,
the final report, the exit code. `collect` is a pure function of that tree, which is why a
restarted server can still read a finished run, and why the tests can assert every state from
directories built by hand.

Optional `~/.field-agent/config.json`:

```json
{"max_parallel": 3, "default_cwd": "~/work", "model": null, "user_config": false}
```

## Choosing a model

Three places, the most specific winning:

| Where | Scope |
|---|---|
| `jobs[].model` | that one agent |
| `model` on `dispatch` / `follow_up` | every job in the call that names no model of its own |
| `"model"` in `~/.field-agent/config.json` | the standing default |

Name nothing and codex picks its own default. Whatever you name is passed straight through as
`codex exec -m <name>`; field-agent neither validates it nor keeps a list of valid ones, because
the plan's list changes and a stale allow-list would refuse a model that works.

**A ChatGPT plan covers only some models.** A name the plan does not cover fails the agent
*after* it has started — `turn.failed`, with
`The '<name>' model is not supported when using Codex with a ChatGPT account` — so the allowance
is spent for nothing. Verified by hand on 2026-12-01 against codex-cli 0.172.0 on a ChatGPT
plan:

- answered: `gpt-6-luna` (the CLI's default here), `gpt-6-astra`, `gpt-6.1-terra`, `gpt-6.2-astra`
- refused: `gpt-6-pro`, and the whole `gpt-5.x-codex` family (`gpt-5-codex`, `gpt-5.1-codex`,
  `gpt-5.1-codex-max`, `gpt-5.1-codex-mini`) — these were valid names on an earlier CLI and are
  the ones most documentation still shows

That list is a measurement with a date on it, not a contract. `check_setup` reports the standing
default and says the same thing about it; before a fan-out leans on a name you have not used,
spend one cheap agent on it.

## Tests

```bash
./tests/run.sh
```

473 checks, no network, no model, **no quota**: every agent in them is `tests/fake-codex`, which
emits the same event stream real codex does and refuses to run if its stdin is not `/dev/null`.
The fake is a CLI, not a yes-man: it refuses an unknown subcommand or flag with exit 2 the way
clap does, answers `--version`, and records the thread id a resume was given — before that, a
live test passed just as happily if field-agent had sent the wrong subcommand or resumed
nothing. What the fake still cannot tell you is whether real codex honours the sandbox, the
worktree or the provider flags; those are read off the real CLI's own behaviour, not proved
here.

CI runs them on Linux and macOS, and on Python 3.8 — the oldest supported — on an older image,
because `ubuntu-latest` no longer ships it.

The plumbing was then proved against the real CLI: one agent, one allowance, exit 0, the report
came back.

Before the first release the whole thing was reviewed adversarially across six dimensions, and
every finding was reproduced before being believed. Twenty-five survived, including a critical
one (the run-id collision above) and eight about the tests themselves — among them four checks
that passed with the guard they were named after deleted. Those are fixed and the guards now have
checks that fail without them: reverting the run-id fix turns three red, reverting the claim
turns two red.

## Repo layout

```
.claude-plugin/     plugin.json + marketplace.json (this repo is its own marketplace)
mcp/                field-agent-server.py, and runner.py which builds argv and reads state
bin/field-agent     the CLI, a front end over the very same functions
mcp/ui.py           the live screen, and the only part that owns a terminal
mcp/web.py          the local HTTP server, and the only part that opens a socket
web/                the page it serves: one html, one css, one js, no build step
commands/send.md    the /field-agent:send command
skills/field-agent/ when to send an agent, and when not to
tests/              the suite, and the free codex it runs against
```

## License

MIT.
