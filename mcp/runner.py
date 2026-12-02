"""
Launching codex agents and reading back what they did.

Separated from the MCP server so the awkward parts - argv construction, job
validation, reading a half-finished run off disk - can be tested without a
protocol handshake, and so the facts this file encodes have one home.

Everything here was established by running codex-cli 0.172.0, not by reading
documentation. Where a rule exists because something failed, the comment says
what failed.

Zero dependencies: Python 3.8+ standard library only.
"""

import json
import os
import re
import signal
import subprocess
import time

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
MAX_JOBS = 6
DEFAULT_PARALLEL = 3
SANDBOXES = {"read-only", "workspace-write"}

# Flags that hand an agent more power than a human is watching it with. A
# caller cannot pass arbitrary flags, so this is defence in depth rather than
# a filter, but the list is here to be read.
# Whole argv ELEMENTS, never substrings, and never checked against the prompt:
# a crew sent to review security writes "--yolo" in its brief all the time, and
# an earlier version refused those jobs outright.
NEVER = frozenset((
    "--dangerously-bypass-approvals-and-sandbox", "--dangerously-bypass-hook-trust",
    "--yolo", "--full-auto", "--remote", "--remote-auth-token-env",
    "--ask-for-approval", "-a", "-c", "--config", "--profile", "-p",
))
NEVER_VALUES = frozenset(("danger-full-access",))
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
                     r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
STALE_AFTER = 12 * 3600      # a "running" agent older than this with no exit is gone
# How long a job may sit claimed-but-not-yet-running before the process that
# claimed it is assumed gone. It covers one spawn, not one turn.
HANDOVER = 120
REPORT_LIMIT = 64 * 1024     # of an agent's report, into a tool result
MAX_STEPS = 60               # of an agent's steps, into whatever is watching
# A ceiling on any single read off disk. meta.json and argv.json are small;
# this is here so a file that is not cannot take the server with it.
MAX_FILE_READ = 4 * 1024 * 1024


def check_flags(argv):
    """Refuse a flag nobody asked for.

    Called on the FLAGS, before the prompt is appended, and again in spawn()
    on whatever was read back off disk - which is the case that matters, since
    by then the argv has been through a file.

    Two things it gets right now and did not before. Everything after a bare
    `--` is a positional, so a review brief that discusses "--yolo" is a
    string and not a flag; the earlier version scanned it and refused the job.
    And an attached value is read as a value: `--sandbox=danger-full-access`
    used to walk straight past a guard that only knew the standalone word.
    """
    positional = False
    for part in argv:
        if positional:
            continue
        if part == "--":
            positional = True
            continue
        if not isinstance(part, str):
            raise Invalid("argv element %r is not a string" % (part,))
        head, sep, attached = part.partition("=")
        if head in NEVER:
            raise Invalid("refusing to pass %s" % head)
        if part in NEVER_VALUES or (sep and attached in NEVER_VALUES):
            raise Invalid("refusing to pass %s" % part)


# `codex exec resume` and `codex exec review` take a SMALLER flag set than
# `codex exec`. Passing -s to resume is a usage error, exit 2, before any
# model call - measured, not assumed.
NO_SANDBOX_MODES = ("review", "resume")


class Invalid(Exception):
    """The caller asked for something that cannot be built. Nothing is spawned."""


def validate(jobs, hard_cap=MAX_JOBS):
    if not isinstance(jobs, list) or not jobs:
        raise Invalid("give at least one job")
    if len(jobs) > hard_cap:
        raise Invalid(
            "%d jobs asked for, %d is the cap. The limit is economic, not technical: every "
            "agent spends the ChatGPT quota you already pay for, and a fan-out nobody meant "
            "to start is the expensive kind of mistake." % (len(jobs), hard_cap))
    seen = set()
    for job in jobs:
        if not isinstance(job, dict):
            raise Invalid("each job must be an object")
        name = job.get("name")
        if not isinstance(name, str) or not NAME_RE.match(name):
            raise Invalid("job name %r is not usable: lower-case letters, digits, - and _, "
                          "up to 32 characters. It becomes a directory name." % (name,))
        if name in seen:
            raise Invalid("two jobs are both called %r" % name)
        seen.add(name)
        if not isinstance(job.get("prompt"), str) or not job["prompt"].strip():
            raise Invalid("job %r has no prompt" % name)
        cwd = job.get("cwd")
        if cwd is not None:
            if not isinstance(cwd, str) or not os.path.isdir(os.path.expanduser(cwd)):
                raise Invalid("job %r: cwd is not a directory: %s" % (name, cwd))
        review = job.get("review")
        if review is not None:
            if not isinstance(review, dict):
                raise Invalid("job %r: review must be an object" % name)
            picked = [k for k in ("uncommitted", "base", "commit") if review.get(k)]
            if not picked:
                raise Invalid(
                    "job %r: review needs one of uncommitted, base or commit. An empty review "
                    "block used to build an ordinary agent instead, which spends the same quota "
                    "on the wrong kind of turn." % name)
            if len(picked) > 1:
                raise Invalid("job %r: review takes one of uncommitted, base or commit, not %s"
                              % (name, " and ".join(picked)))
            if job.get("writable") or job.get("add_dir"):
                raise Invalid(
                    "job %r: a review job cannot take writable or add_dir. `codex exec review` "
                    "accepts no --sandbox at all, so field-agent refuses rather than quietly "
                    "dropping the flag and letting you believe it applied." % name)
        schema = job.get("schema")
        if schema is not None and not isinstance(schema, dict):
            raise Invalid("job %r: schema must be a JSON Schema object" % name)
        add_dir = job.get("add_dir")
        if add_dir is not None:
            if not isinstance(add_dir, list) or not all(isinstance(d, str) for d in add_dir):
                raise Invalid("job %r: add_dir must be a list of paths" % name)
            for d in add_dir:
                if not os.path.isdir(os.path.expanduser(d)):
                    raise Invalid("job %r: add_dir entry is not a directory: %s" % (name, d))
    return True


def build_argv(job, job_dir, codex_bin="codex", model=None, ignore_user_config=True,
               thread_id=None):
    """The exact argv for one agent.

    Order matters in two places and both were learned the hard way:
      * every flag goes BEFORE the subcommand's positionals, or clap exits 2;
      * a literal `--` goes before the prompt, because -i/--image is variadic
        and will otherwise swallow the prompt as a filename.
    """
    review = job.get("review")
    mode = "resume" if thread_id else ("review" if review is not None else "exec")

    argv = [codex_bin, "exec"]
    if mode == "review":
        argv.append("review")
    elif mode == "resume":
        argv.append("resume")

    # Outside a git repository codex refuses to start at all without this.
    argv.append("--skip-git-repo-check")
    # --json gives the event stream (thread id, usage); -o gives the final
    # message as a file. They carry different things, so field-agent takes both.
    argv += ["--json", "-o", os.path.join(job_dir, "final.txt")]

    if ignore_user_config:
        # The user's ~/.codex/config.toml can point openai_base_url at a local
        # provider; on this machine it does, and ollama is listening. For an
        # unattended fan-out, silently running somewhere else is worse than
        # losing the user's model preference - which field-agent's own config
        # can set back.
        argv.append("--ignore-user-config")

    if mode != "resume" and not review:
        sandbox = "workspace-write" if job.get("writable") else "read-only"
        argv += ["-s", sandbox]
        for d in job.get("add_dir") or []:
            argv += ["--add-dir", os.path.abspath(os.path.expanduser(d))]

    if job.get("worktree"):
        argv.append("--worktree")

    chosen = job.get("model") or model
    if chosen:
        argv += ["-m", str(chosen)]

    if job.get("schema"):
        argv += ["--output-schema", os.path.join(job_dir, "schema.json")]

    if mode == "review":
        if review.get("uncommitted"):
            argv.append("--uncommitted")
        elif review.get("base"):
            argv += ["--base", str(review["base"])]
        elif review.get("commit"):
            argv += ["--commit", str(review["commit"])]
        if review.get("title"):
            argv += ["--title", str(review["title"])]

    if mode == "resume":
        if not UUID_RE.match(str(thread_id)):
            raise Invalid("that is not a session id: %r. field-agent will not put an "
                          "unrecognised string where codex expects one." % (thread_id,))
        argv.append(str(thread_id))

    check_flags(argv)                     # flags only: the prompt is not a flag
    argv += ["--", job["prompt"]]
    return argv, mode


# The whole promise of field-agent is that it runs on the subscription the
# user already pays for. codex picks its credentials up from the environment
# before anything else, so a shell that happens to export a billed key - a
# project .envrc, a leftover export - silently turned every agent into an API
# call against that key. Taking them out of the child environment is the only
# place that promise can actually be kept.
BILLED_ENV = ("OPENAI_API_KEY", "OPENAI_API_BASE", "OPENAI_BASE_URL",
              "AZURE_OPENAI_API_KEY", "AZURE_OPENAI_ENDPOINT")


def plan_env():
    """The environment a codex child gets: this one, minus any billed key."""
    env = {k: v for k, v in os.environ.items() if k not in BILLED_ENV}
    return env


# Every pid this process started with spawn(), until it has been waited for.
# A child that finishes stays a zombie until its parent waits: the server reads
# the exit code out of the `exit` file and never needed the status, so nothing
# ever did, and a long session accumulated one defunct process per agent. They
# also keep their pids allocated, which `ps -p` still answers for - so a zombie
# reads as a live process to anything that asks that way.
_OURS = set()


def reap():
    """Wait for any of OUR finished children, and return how many were still
    waiting to be waited for. Never blocks, never waits for a child we did not
    start - a bare waitpid(-1) would race subprocess.run's own wait in
    check_setup and steal its status."""
    reaped = 0
    for pid in list(_OURS):
        try:
            done, _status = os.waitpid(pid, os.WNOHANG)
        except OSError:
            # Already reaped - subprocess's own _active cleanup gets there
            # first whenever the server happens to start another process -
            # or never ours after an exec. Either way, stop tracking it.
            _OURS.discard(pid)
            continue
        if done:
            _OURS.discard(pid)
            reaped += 1
    return reaped


def _private_umask():
    os.umask(0o077)


def spawn(argv, job_dir, cwd):
    """Start one agent, detached enough to outlive this tool call.

    stdin is /dev/null and never anything else: codex exec reads stdin whenever
    it is not a TTY, even when the prompt came in as an argument, and waits for
    an EOF that a parent's pipe never sends. That is a hang with no output and
    no timeout, and it is the single worst way to drive this CLI.

    The exit code is recorded by a one-line sh wrapper because the child
    outlives the process that started it, so nobody is left to wait() for it.
    The wrapper passes argv through untouched - every element stays its own
    argv entry, so a prompt full of quotes is not a quoting problem.
    """
    check_flags(argv[1:])   # argv came off disk; trust it again, not still
    # Append, never truncate: if a second writer ever reaches this directory,
    # the first child's thread.started line must survive, because follow_up
    # needs it and a lost session cannot be recovered.
    # 0600 explicitly, and a 0077 umask on the child below: events.jsonl,
    # stderr.log and the wrapper's `exit` were created with ordinary modes, so
    # under the usual umask 022 they came out 0644 while the README promised
    # 0600. The 0700 parent hid that, which is not the same as it being true.
    events = os.fdopen(os.open(os.path.join(job_dir, "events.jsonl"),
                               os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600), "ab")
    errlog = os.fdopen(os.open(os.path.join(job_dir, "stderr.log"),
                               os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600), "ab")
    exit_path = os.path.join(job_dir, "exit")
    wrapper = 'st=0; "$@" || st=$?; printf %s "$st" > "$0"'
    try:
        proc = subprocess.Popen(
            ["/bin/sh", "-c", wrapper, exit_path] + argv,
            cwd=cwd, stdin=subprocess.DEVNULL, stdout=events, stderr=errlog,
            env=plan_env(), start_new_session=True,
            # Whatever codex and the wrapper create - the report, the exit
            # file - belongs to the user alone. preexec_fn rather than the
            # umask argument, which arrived in Python 3.9 and this supports 3.8.
            preexec_fn=_private_umask)
    finally:
        events.close()
        errlog.close()
    # Agents from earlier in this server's life may have finished by now.
    # Before adding this one, so a child that exits during this call is left
    # for the next reap() rather than looked for before it can have finished.
    reap()
    _OURS.add(proc.pid)
    return proc.pid


def _started_before(pid, when):
    """True when this pid's process began before `when`, i.e. it is not ours.

    Asked only of agents that have been running a while: a pid cannot have been
    recycled in the seconds after we spawned it, and the case this exists for -
    a reboot leaving a stale pid in an old meta.json - is always old.
    """
    try:
        out = subprocess.run(["ps", "-p", str(int(pid)), "-o", "lstart="],
                             stdin=subprocess.DEVNULL, capture_output=True,
                             text=True, timeout=10)
        stamp = (out.stdout or "").strip()
        if not stamp:
            return True            # no such process at all
        began = time.mktime(time.strptime(stamp))
        return began < when - 2
    except Exception:
        return False               # cannot tell: do not call a live agent dead


def alive(pid, started_at=None):
    if not pid:
        return False
    try:
        os.kill(int(pid), 0)
    except (OSError, ValueError):
        return False
    if started_at and (time.time() - started_at) > 60:
        if _started_before(pid, started_at):
            return False
    return True


def stop(pid):
    """SIGTERM the whole group, because codex spawns children of its own."""
    try:
        os.killpg(os.getpgid(int(pid)), signal.SIGTERM)
        return True
    except Exception:
        return False


def strict_schema(node):
    """Make a JSON Schema the shape codex's --output-schema will accept.

    Measured: the API rejects any object without additionalProperties set to
    false, at EVERY level including nested ones, and wants `required` to list
    every property. A schema that misses this fails the turn after the agent
    has already been dispatched - the error arrives from the API, so the
    allowance is spent on nothing. Normalising is not a liberty: there is no
    other valid form, so the alternative is only a worse way to find out.
    """
    if isinstance(node, list):
        return [strict_schema(n) for n in node]
    if not isinstance(node, dict):
        return node
    out = {k: strict_schema(v) for k, v in node.items()}
    if out.get("type") == "object" or "properties" in out:
        props = out.get("properties")
        if not isinstance(props, dict) or not props:
            # {"type": "object"} with nothing in it was the suite's own
            # example, and it came out of here unchanged: no
            # additionalProperties, no required, because there were no
            # properties to list. The API then rejects it AFTER the agent is
            # running, which is the one failure mode this whole function
            # exists to prevent. Refuse it here, where nothing has been spent.
            raise Invalid(
                "an object in the schema has no properties, so there is nothing for the agent "
                "to fill in and the API will reject it. Name the fields you want: "
                '{"type": "object", "properties": {"verdict": {"type": "string"}}}')
        out["additionalProperties"] = False
        out["required"] = list(props.keys())
    return out


def _reject_constant(name):
    raise ValueError("non-finite number %r in the event stream" % name)


def _describe(item, running):
    """One short line for what an item of work is.

    codex wraps every command in the user's login shell, so the raw string is
    `/bin/zsh -lc 'cat x.py'` - two thirds of the width spent saying "a
    command". Unwrap it to what was actually run.
    """
    kind = item.get("type") or "work"
    text = ""
    if kind == "command_execution":
        text = str(item.get("command") or "")
        m = re.match(r"^\S*(?:sh|zsh|bash)\s+-[a-z]*c\s+(.*)$", text)
        if m:
            text = m.group(1).strip()
            if len(text) > 1 and text[0] == text[-1] and text[0] in "\"'":
                text = text[1:-1]
    elif kind in ("agent_message", "reasoning", "assistant_message"):
        raw = item.get("text") or item.get("content") or ""
        for line in str(raw).splitlines():
            if line.strip():
                text = line.strip()
                break
    elif kind == "file_change":
        changes = item.get("changes")
        if isinstance(changes, list):
            text = ", ".join(str(c.get("path", "")) for c in changes if isinstance(c, dict))
        text = text or str(item.get("path") or "")
    elif kind == "mcp_tool_call":
        text = "%s %s" % (item.get("server") or "", item.get("tool") or "")
    elif kind == "web_search":
        text = str(item.get("query") or "")
    status = item.get("status")
    if running and status in (None, "in_progress"):
        kind = kind + "..."
    return {"kind": kind, "text": " ".join(text.split())[:300]}


def read_events(path):
    """thread_id and token usage, from the JSONL event stream.

    A partially written last line is expected while an agent is mid-turn and
    is skipped rather than raised on.
    """
    out = {"thread_id": None, "tokens": None, "turns": 0, "error": None,
           # What the agent is doing right now, for anything watching it live.
           # codex reports its own work as items in this stream and nowhere
           # else: a shell command it ran, a message it wrote, a file it
           # changed. The last one is the honest answer to "what is it doing",
           # and it is free - this function already reads every line.
           "activity": None,
           # Every step the agent has taken, in order, for a screen that shows
           # the work rather than a state word. Capped: a long turn is
           # hundreds of items and this travels into a page on every poll.
           "steps": []}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if len(line) > MAX_FILE_READ:
                    continue          # one line is one event; this is not one
                line = line.strip()
                if not line:
                    continue
                try:
                    # Strict: NaN and Infinity are valid to Python's parser and
                    # invalid JSON to everyone else, including the client we
                    # would then be writing them to.
                    ev = json.loads(line, parse_constant=_reject_constant)
                except ValueError:
                    continue
                kind = ev.get("type")
                if kind == "thread.started" and not out["thread_id"]:
                    out["thread_id"] = ev.get("thread_id")
                elif kind in ("error", "turn.failed"):
                    # The reason a turn died is in the stream and nowhere else.
                    # Reporting only "the output is not valid JSON" - which was
                    # true, the file being empty - sent the reader looking in
                    # the wrong place entirely.
                    msg = ev.get("message")
                    if not msg and isinstance(ev.get("error"), dict):
                        msg = ev["error"].get("message")
                    if msg:
                        try:
                            inner = json.loads(msg)
                            msg = (inner.get("error") or {}).get("message") or msg
                        except Exception:
                            pass
                        out["error"] = str(msg)[:600]
                elif kind in ("item.started", "item.completed"):
                    item = ev.get("item")
                    if isinstance(item, dict):
                        out["activity"] = _describe(item, kind == "item.started")
                        # One entry per piece of work, not per event: codex
                        # reports the same item started and then completed, and
                        # a list that showed both would read as the agent doing
                        # everything twice.
                        step = dict(out["activity"])
                        step["id"] = item.get("id")
                        step["done"] = (kind == "item.completed")
                        for seen in out["steps"]:
                            if seen.get("id") is not None and seen["id"] == step["id"]:
                                seen.update(step)
                                break
                        else:
                            out["steps"].append(step)
                        del out["steps"][:-MAX_STEPS]
                elif kind == "turn.completed":
                    out["turns"] += 1
                    if isinstance(ev.get("usage"), dict):
                        out["tokens"] = ev["usage"]
    except OSError:
        pass
    return out


def read_agent(job_dir):
    """Everything knowable about one agent from its directory alone.

    collect() is a pure function of this tree, which is what makes the whole
    thing testable without codex and recoverable after a restart.
    """
    def slurp(name, limit=None):
        """The file, or its last `limit` BYTES.

        It used to read the whole file and then slice characters off the end,
        which is two problems in one line: a 2 GB stderr log was read into
        memory to return 64 KB of it, and the limit was compared in bytes
        against a slice taken in characters, so the truncation flag and the
        cut disagreed on any non-ASCII report. Seek instead, and stay in bytes.
        """
        path = os.path.join(job_dir, name)
        try:
            with open(path, "rb") as fh:
                if limit:
                    try:
                        size = os.fstat(fh.fileno()).st_size
                        if size > limit:
                            fh.seek(size - limit)
                    except OSError:
                        pass
                    raw = fh.read(limit)
                else:
                    raw = fh.read(MAX_FILE_READ + 1)
                    if len(raw) > MAX_FILE_READ:
                        raw = raw[:MAX_FILE_READ]
            text = raw.decode("utf-8", "replace")
            if limit:
                # Seeking to size-limit can land inside a character. Dropping
                # the replacement marks it leaves keeps the returned text at
                # or under the limit in the unit the limit is written in.
                text = text.lstrip("\ufffd")
            return text
        except OSError:
            return None

    meta = {}
    try:
        with open(os.path.join(job_dir, "meta.json"), "r", encoding="utf-8") as fh:
            meta = json.load(fh)
    except Exception:
        pass

    exit_raw = slurp("exit")
    exit_code = None
    if exit_raw is not None and exit_raw.strip().isdigit():
        exit_code = int(exit_raw.strip())

    def size_of(name):
        try:
            return os.path.getsize(os.path.join(job_dir, name))
        except OSError:
            return 0

    pid = meta.get("pid")
    declared = meta.get("state")
    started_at = meta.get("started_at")
    # Did a child ever actually run here? An event line is written by codex
    # itself, so its presence is positive evidence of a launch - and its
    # absence, past the handover window, is evidence that nothing started.
    launched = size_of("events.jsonl") > 0 or size_of("stderr.log") > 0
    claim_at = None
    try:
        claim_at = os.path.getmtime(os.path.join(job_dir, "claim"))
    except OSError:
        pass
    if exit_code is not None:
        state = "done" if exit_code == 0 else "failed"
    elif declared == "failed":
        state = "failed"                 # a start that could not happen at all
    elif declared == "planned":
        state = "planned"                # a dry run: nothing was ever going to start
    elif declared in ("queued", None) and not pid:
        # A claim file means some process took this job and has not recorded
        # what came of it. Ignoring it was how a crash wedged a queue: the job
        # read as queued, every later drain lost the claim, and the lost claim
        # charged the only slot - so nothing else ever started either.
        if claim_at is None:
            state = "queued"
        elif time.time() - claim_at < HANDOVER:
            state = "starting"
        elif not launched:
            # Nobody is coming back and nothing ever ran: the claim is
            # abandoned and the job can be started again. Only with that
            # evidence - a second codex on a live thread is the worse outcome.
            state = "queued"
        else:
            state = "failed"
    elif declared == "starting" and not pid:
        # Claimed, recorded, then the recorder died before saving the pid.
        # If codex has written anything at all it IS running, and calling it
        # failed at the 120-second mark both lied and freed its slot.
        if launched:
            state = ("failed" if (started_at and time.time() - started_at > STALE_AFTER)
                     else "running")
        else:
            state = ("starting" if (started_at and time.time() - started_at < HANDOVER)
                     else "failed")
    elif alive(pid, started_at):
        # An agent cannot run forever. If it looks alive long past any plausible
        # turn, the pid has been recycled and nobody is coming back.
        state = ("failed" if (started_at and time.time() - started_at > STALE_AFTER)
                 else "running")
    else:
        # Started, no longer running, and no exit record: the machine or the
        # process died between the two. Reporting this as "running" forever is
        # the lie; reporting it as failed with an unknown code is the truth.
        #
        # Unless the wrapper finished between the two reads above - it writes
        # `exit` and disappears, in that order, so "no exit, then not alive"
        # is exactly what a successful finish looks like from here. Ask the
        # file again before calling a finished agent failed.
        again = slurp("exit")
        if again is not None and again.strip().isdigit():
            exit_code = int(again.strip())
            state = "done" if exit_code == 0 else "failed"
        else:
            state = "failed" if pid else "queued"

    ev = read_events(os.path.join(job_dir, "events.jsonl"))
    # An agent's report is whatever it decided to write. It goes into a tool
    # result, so it gets a ceiling; the whole thing stays on disk either way.
    report = slurp("final.txt", REPORT_LIMIT)
    truncated = False
    try:
        truncated = os.path.getsize(os.path.join(job_dir, "final.txt")) > REPORT_LIMIT
    except OSError:
        pass
    parsed, parse_error = report, None
    if report is not None and meta.get("schema"):
        try:
            parsed = json.loads(report)
        except ValueError as exc:
            parsed, parse_error = report, "the agent's output is not valid JSON: %s" % exc

    started, ended = meta.get("started_at"), None
    try:
        ended = os.path.getmtime(os.path.join(job_dir, "exit"))
    except OSError:
        pass

    return {
        # The directory's own name, never meta.json's. drain builds a path
        # from this, and meta.json is a file on disk: an agent that renamed
        # itself in it sent the next launch somewhere else entirely.
        "name": os.path.basename(job_dir.rstrip(os.sep)),
        "state": state,
        "mode": meta.get("mode"),
        "cwd": meta.get("cwd"),
        "sandbox": meta.get("sandbox"),
        "pid": pid,
        "exit_code": exit_code,
        "thread_id": ev["thread_id"],
        "error": ev["error"],
        "turns": ev["turns"],
        "tokens": ev["tokens"],
        "report": parsed,
        "report_parse_error": parse_error,
        # Recorded by whoever launched it, because the model is not in the
        # event stream: codex's thread.started carries a thread id and nothing
        # else. None means codex's own default was used.
        "model": meta.get("model"),
        "activity": ev["activity"],
        "steps": ev["steps"],
        "report_truncated": truncated,
        "report_path": os.path.join(job_dir, "final.txt") if report is not None else None,
        "start_error": meta.get("start_error"),
        "duration_s": round(ended - started, 1) if (started and ended) else None,
        # The two ends of the bar, for anything drawing a timeline: a duration
        # alone cannot say whether two agents ran at the same time, which is
        # the whole question max_parallel exists to answer.
        "started_at": started,
        "ended_at": ended,
        "queued_at": meta.get("queued_at"),
        "stderr_tail": slurp("stderr.log", 2000),
    }


RUN_ID_RE = re.compile(r"^\d{8}-\d{6}-[0-9a-f]{6}$")


def new_run_id(now=None):
    """Sortable by time, unique by chance.

    The first version used the server's own pid as the suffix, which is
    constant for its lifetime: two dispatches in the same second produced the
    same id, the second overwrote the first's run.json, and the first run's
    agents became invisible while still spending quota. Random bytes, and the
    caller creates the directory without exist_ok.
    """
    t = time.localtime(now if now is not None else time.time())
    return time.strftime("%Y%m%d-%H%M%S", t) + "-" + os.urandom(3).hex()
