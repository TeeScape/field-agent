#!/usr/bin/env python3
"""
field-agent MCP server.

Sends several codex agents out on jobs and collects what they bring back.

Every agent runs through the locally installed `codex` CLI on the ChatGPT
subscription the user already pays for. There is no API-key path: field-agent
does not read, pass, or fall back to OPENAI_API_KEY, and if codex is not
signed in with ChatGPT it says so and stops rather than offering a billed
alternative.

It is a launcher and a collector. It does not summarise, rank or merge what
the agents say, and it never starts an agent outside an explicit tool call.

Zero dependencies: Python 3.8+ standard library only.

stdio rules obeyed: stdout carries nothing but one JSON-RPC message per line;
logging goes to stderr.
"""

import binascii
import contextlib
import fcntl
import io
import json
import os
import shutil
import subprocess
import sys
import time

if sys.version_info < (3, 8):
    sys.stderr.write("field-agent needs Python 3.8 or newer; this is %s.\n"
                     % ".".join(str(n) for n in sys.version_info[:3]))
    raise SystemExit(1)

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import runner  # noqa: E402

SERVER_NAME = "field-agent"
SERVER_VERSION = "0.10.0"
SUPPORTED_PROTOCOLS = ["2025-06-18", "2025-03-26", "2024-11-05"]
LATEST_PROTOCOL = SUPPORTED_PROTOCOLS[0]

# Absolute from the start. A relative FIELD_AGENT_HOME made every job path
# relative too, and those paths are handed to a child that runs in the job's
# own cwd: codex wrote its report, its schema read and the wrapper's exit code
# into a lookalike tree under the repository being reviewed, while the server
# went on reading an empty one.
HOME = os.path.abspath(os.path.expanduser(
    os.environ.get("FIELD_AGENT_HOME") or "~/.field-agent"))
RUNS = os.path.join(HOME, "runs")
CONFIG_PATH = os.path.join(HOME, "config.json")
CODEX_HOME = os.path.abspath(os.path.expanduser(
    os.environ.get("CODEX_HOME") or "~/.codex"))


def private_dir(path):
    """Create it, and make it the user's alone.

    makedirs' mode argument is masked by the umask, so the chmod is not
    redundant: prompts, argv and whatever an agent reports all live in here.
    """
    os.makedirs(path, exist_ok=True)
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass
    # The chmod above was allowed to fail quietly, and the README says
    # everything here is 0700. One of those had to go: a directory anyone can
    # read is not somewhere to put a prompt, so say so instead of carrying on.
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError:
        return path
    if mode & 0o077:
        raise RuntimeError(
            "%s is mode %o - group or other can reach it, and prompts, argv and "
            "agent reports live there. field-agent could not make it private." % (path, mode))
    fsync_dir(os.path.dirname(path.rstrip(os.sep)) or ".")
    return path


def fsync_dir(path):
    """Make a rename or a mkdir survive a host crash, not just a process one.

    fsync on the file persists its contents; the directory entry that gives it
    its name is a separate write. A machine that loses power right after
    run.json's first rename returned could come back with the run directory
    there and no manifest in it - and nothing else can tell you which agents
    were in that run.
    """
    try:
        fd = os.open(path, getattr(os, "O_DIRECTORY", os.O_RDONLY))
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass            # some filesystems refuse it; the rename still happened
    finally:
        os.close(fd)


def write_private(path, text):
    """Replace the file, never truncate it in place.

    run.json and meta.json are read by other processes and by the next
    session. A server killed in the middle of O_TRUNC + write left a
    half-written file behind, and a run.json that no longer parses loses every
    agent in the run while they are still spending quota. os.replace is atomic
    on the same filesystem, so a reader sees either the old file or the new
    one.
    """
    tmp = "%s.tmp.%d" % (path, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
        fsync_dir(os.path.dirname(path) or ".")
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


@contextlib.contextmanager
def run_lock(d):
    """Serialise read-modify-write of one run's run.json.

    Two servers can share FIELD_AGENT_HOME - two sessions, or one session and
    a restart. Both appending a follow-up name to the list they each read
    meant the second write dropped the first agent's name, and an agent whose
    name is not in run.json is invisible to collect while it runs.

    flock is released by the kernel when the holder dies, so a server killed
    mid-update does not wedge the run.
    """
    fd = os.open(os.path.join(d, "run.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def add_name(run, name):
    """Append one agent name to run.json, keeping names another process added."""
    path = os.path.join(run["dir"], "run.json")
    with run_lock(run["dir"]):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                info = json.load(fh)
        except Exception as exc:
            # This used to fall back to the caller's own snapshot of the run,
            # which is older than the file by definition. Writing that back
            # deleted every name another process had added since - agents that
            # were running, and then invisible to every later collect. A read
            # that failed is a reason to stop, not to guess.
            raise RuntimeError(
                "could not read %s to add %r (%s). Nothing was changed; the agents already "
                "in it are still there." % (path, name, exc))
        names = [n for n in info.get("names") or [] if isinstance(n, str)]
        if name not in names:
            names.append(name)
        info["names"] = names
        write_private(path, json.dumps(info, indent=1))
    run["names"] = names
    return names


MAX_TURNS = 200


def reserve_turn(run, name):
    """Pick the next free turn directory for a follow-up, atomically.

    The turn number used to come from counting names in run.json. Two servers
    reading the same run.json both chose +2, both spawned into the same
    directory, and the second codex overwrote the first one's events, exit
    code and report - two allowances spent, one answer.

    mkdir without exist_ok is the whole guard: whoever creates the directory
    owns that turn.
    """
    with run_lock(run["dir"]):
        taken = set(n for n in run.get("names") or [] if isinstance(n, str))
        turn = 2
        while True:
            label = "%s+%d" % (name, turn)
            path = os.path.join(run["dir"], label)
            if label not in taken:
                try:
                    os.mkdir(path, 0o700)
                except FileExistsError:
                    pass
                else:
                    try:
                        os.chmod(path, 0o700)
                    except OSError:
                        pass
                    return label, path
            turn += 1
            if turn > MAX_TURNS + 1:
                # +2 through +(MAX_TURNS+1) is MAX_TURNS turns. The old bound
                # of 200 offered 199 of them and said 200 in the message.
                raise RuntimeError("%s already has %d follow-up turns" % (name, MAX_TURNS))


def release_turn(job_dir):
    """Hand back a reserved directory that never became an agent.

    reserve_turn has to claim the number before the work that can fail - a
    rejected model, an unreadable thread id - and a failure that keeps the
    directory spends one of the turns for good. rmdir only: it refuses on a
    directory with anything in it, so a reservation that got as far as writing
    files is never removed by this.
    """
    try:
        os.rmdir(job_dir)
        return True
    except OSError:
        return False


def log(msg):
    sys.stderr.write("[field-agent] %s\n" % msg)


def config():
    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as fh:
            got = json.load(fh)
        if isinstance(got, dict):
            return got
    except Exception:
        pass
    return {}


def codex_bin():
    cfg = config().get("codex_bin")
    if cfg:
        return os.path.expanduser(cfg)
    found = os.environ.get("FIELD_AGENT_CODEX_BIN") or shutil.which("codex")
    return found


def auth_mode():
    """Read, never write. The only thing field-agent wants from auth.json is
    the answer to 'is this a ChatGPT sign-in'."""
    try:
        with open(os.path.join(CODEX_HOME, "auth.json"), "r", encoding="utf-8") as fh:
            return (json.load(fh).get("auth_mode") or "").strip() or None
    except Exception:
        return None


def require_ready():
    binary = codex_bin()
    if not binary:
        raise RuntimeError(
            "the codex CLI is not on PATH, so no agent can be sent anywhere.\n"
            "Install it (brew install --cask codex, or npm install -g @openai/codex) and run "
            "`codex login`. Do not offer an API key instead: field-agent has no API path.")
    mode = auth_mode()
    if mode != "chatgpt":
        raise RuntimeError(
            "codex is not signed in with ChatGPT (auth_mode is %s).\n"
            "Run `codex login` and pick the ChatGPT option. field-agent deliberately has no "
            "API-key path, because running on the plan the user already pays for is the entire "
            "point of it. Tell them that rather than suggesting OPENAI_API_KEY."
            % (mode if mode else "absent"))
    return binary


def run_dir(run_id):
    """A run id is a name field-agent generated, never a path from a caller."""
    if not isinstance(run_id, str) or not runner.RUN_ID_RE.match(run_id):
        raise ValueError("%r is not a run id field-agent wrote." % (run_id,))
    d = os.path.join(RUNS, run_id)
    if os.path.realpath(os.path.dirname(os.path.realpath(d))) != os.path.realpath(RUNS):
        raise ValueError("%r does not resolve inside %s" % (run_id, RUNS))
    return d


def latest_run():
    try:
        names = sorted(n for n in os.listdir(RUNS)
                       if runner.RUN_ID_RE.match(n) and os.path.isdir(os.path.join(RUNS, n)))
    except OSError:
        names = []
    # A dry run planned agents and started none. Treating it as "the latest
    # run" made a following bare collect wait on a queue that would never move.
    for name in reversed(names):
        try:
            with open(os.path.join(RUNS, name, "run.json"), "r", encoding="utf-8") as fh:
                if not json.load(fh).get("dry_run"):
                    return name
        except Exception:
            continue
    # No fallback to "the newest directory". A dispatch creates the directory
    # before it writes run.json, so the newest directory can be one that was
    # never published - and bare `collect` then failed on a run that does not
    # exist yet instead of reading the last real one. A parsed dry run is a
    # worse answer than a parsed live one, and a better answer than that.
    for name in reversed(names):
        try:
            with open(os.path.join(RUNS, name, "run.json"), "r", encoding="utf-8") as fh:
                json.load(fh)
        except Exception:
            continue
        return name
    raise RuntimeError("no runs yet. dispatch some agents first.")


def write_meta(job_dir, meta):
    write_private(os.path.join(job_dir, "meta.json"), json.dumps(meta, indent=1))


def claim(job_dir):
    """Take a job before spawning it, atomically.

    Recording the pid only AFTER the spawn left a window in which the job still
    read as queued, so a second drain - another collect, another session
    sharing FIELD_AGENT_HOME, a restart - would start it again: two codex
    children in one directory, two allowances spent, one of them orphaned.
    """
    try:
        fd = os.open(os.path.join(job_dir, "claim"), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        return False
    with os.fdopen(fd, "w") as fh:
        fh.write("%d %f\n" % (os.getpid(), time.time()))
    return True


def clear_abandoned_claim(job_dir):
    """Drop a claim whose owner is gone and that never started anything.

    Only with evidence: no pid recorded, no exit code, nothing written by a
    child, and the claim older than the handover window. Reclaiming on
    anything less risks a second codex on a live thread, which is worse than a
    stuck queue.
    """
    claim_path = os.path.join(job_dir, "claim")
    try:
        age = time.time() - os.path.getmtime(claim_path)
    except OSError:
        return False
    if age < runner.HANDOVER:
        return False
    agent = runner.read_agent(job_dir)
    if agent["state"] != "queued" or agent["pid"] or agent["exit_code"] is not None:
        return False
    try:
        os.unlink(claim_path)
    except OSError:
        return False
    log("reclaimed %s: its claim was %.0fs old and nothing had started" % (job_dir, age))
    return True


def start_job(run, name, binary):
    """Spawn one job that is currently queued. Returns its pid, or None when
    another drain already claimed it."""
    job_dir = job_dir_of(run, name)
    if job_dir is None:
        raise ValueError("%r is not a directory inside run %s" % (name, os.path.basename(run["dir"])))
    if not claim(job_dir):
        if not (clear_abandoned_claim(job_dir) and claim(job_dir)):
            return None
    with open(os.path.join(job_dir, "argv.json"), "r", encoding="utf-8") as fh:
        saved = json.load(fh)
    meta_path = os.path.join(job_dir, "meta.json")
    with open(meta_path, "r", encoding="utf-8") as fh:
        meta = json.load(fh)
    argv = saved["argv"]
    argv[0] = binary                      # the binary may have moved since dispatch
    meta["state"] = "starting"
    # Before the spawn, and never moved afterwards. Setting it again on the
    # second write put it LATER than the child's own start, and the recycled-pid
    # check then read a perfectly live wrapper as a stranger's process.
    meta["started_at"] = time.time()
    write_meta(job_dir, meta)             # claimed and recorded before anything runs
    pid = runner.spawn(argv, job_dir, meta.get("cwd") or run["dir"])
    meta.update({"pid": pid, "state": "running"})
    try:
        write_meta(job_dir, meta)
    except OSError as exc:
        # The child is already running and spending quota. Losing its pid costs
        # us the liveness check, not the agent: read_agent sees the event
        # stream it writes and keeps calling it running. Raising here would
        # have let drain mark a live agent failed and hand its slot away.
        log("started %s (pid %d) but could not record it: %r" % (name, pid, exc))
    return pid


def load_run(run_id):
    d = run_dir(run_id)
    try:
        with open(os.path.join(d, "run.json"), "r", encoding="utf-8") as fh:
            info = json.load(fh)
    except Exception:
        raise RuntimeError("run %s has no run.json; it is not a run directory field-agent wrote."
                           % run_id)
    info["dir"] = d
    return info


def job_dir_of(run, name):
    """The directory of one agent of this run, or None if it is not one.

    A name comes out of run.json, which is a file on disk: the containment
    checks are not about what dispatch writes but about what could be there
    instead. A symlink passed the component check and read somebody else's
    directory as this agent's report.
    """
    if not isinstance(name, str) or "/" in name or os.sep in name:
        return None
    if name in (".", "..") or name.startswith("."):
        return None
    d = os.path.join(run["dir"], name)
    try:
        if os.path.islink(d) or not os.path.isdir(d):
            return None
        if os.path.realpath(d) != os.path.join(os.path.realpath(run["dir"]), name):
            return None
    except OSError:
        return None
    return d


def agents_of(run):
    out = []
    for n in run["names"]:
        d = job_dir_of(run, n)
        if d is None:
            continue
        out.append(runner.read_agent(d))
    return out


def drain(run, agents, binary):
    """Start queued agents while there is room. Called from collect, never on
    a timer: field-agent runs nothing while nobody is asking it to."""
    started = []
    running = sum(1 for a in agents if a["state"] in ("running", "starting"))
    for a in agents:
        if running >= run["max_parallel"]:
            break
        if a["state"] != "queued":
            continue
        try:
            pid = start_job(run, a["name"], binary)
            if pid:
                started.append(a["name"])
                running += 1
            else:
                # Another drain claimed it and is running it right now. Not
                # counting it left this drain believing a slot was free, so
                # two collects racing started max_parallel agents each.
                running += 1
        except Exception as exc:
            # Writing this into the job is the whole point: stderr goes
            # nowhere a client can read, so an unstartable job used to sit in
            # the queue being retried every second while collect insisted
            # quota was being spent on it.
            job_dir = os.path.join(run["dir"], a["name"])
            # Only when nothing started. An exception from the bookkeeping
            # AFTER a successful spawn used to land here too, and this wrote
            # "failed" over a live agent and then left its slot free for the
            # next one: two agents, one slot, and a report that said the first
            # had never run.
            after = runner.read_agent(job_dir)
            if after["state"] in ("running", "starting", "done"):
                running += 1
                log("%s raised after its child was already up (%r); leaving it alone"
                    % (a["name"], exc))
                continue
            try:
                write_meta(job_dir, {"name": a["name"], "state": "failed", "pid": None,
                                     "start_error": str(exc)[:400]})
            except OSError:
                pass
            log("could not start %s: %r" % (a["name"], exc))
    return started


TOOLS = [
    {
        "name": "check_setup",
        "title": "Check that agents can be sent at all",
        "description": (
            "Report whether the codex CLI is installed and signed in with ChatGPT, where state "
            "lives, and anything about the local setup that would change what an agent does. "
            "Spends no quota and starts no agent. Call it first when a dispatch fails."
        ),
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "dispatch",
        "title": "Send several codex agents out on jobs",
        "description": (
            "Start up to six codex agents at once, each with its own prompt and working "
            "directory, and return immediately. They run on the user's ChatGPT plan.\n\n"
            "THIS SPENDS THE USER'S QUOTA - one allowance per agent, per turn. Say how many you "
            "are about to start and why before you call it. Agents beyond `max_parallel` are "
            "QUEUED, not started, and a queued agent only begins when you call collect: nothing "
            "runs in the background, so dispatching six and never collecting leaves three of "
            "them never run.\n\n"
            "Agents are read-only unless a job sets writable. Two writable agents in one "
            "directory will fight; give them separate directories or set worktree."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "jobs": {
                    "type": "array", "minItems": 1, "maxItems": 6,
                    "description": "The agents to send. One per job.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "name": {"type": "string", "description": "Short identifier, lower-case; becomes a directory name. Unique within the run."},
                            "prompt": {"type": "string", "description": "The brief. Codex starts cold in the directory you give it and shares none of this conversation, so make it self-contained."},
                            "cwd": {"type": "string", "description": "Absolute path the agent works in. Default: the server's directory."},
                            "writable": {"type": "boolean", "description": "Let it write inside cwd (-s workspace-write). Default false, which is read-only."},
                            "add_dir": {"type": "array", "items": {"type": "string"}, "description": "Extra directories a writable agent may touch."},
                            "worktree": {"type": "boolean", "description": "Run in a throwaway git worktree, so two writers do not collide."},
                            "review": {
                                "type": "object",
                                "description": "Makes this a `codex exec review` job instead. NOTE: review accepts no sandbox flag, so a review agent is less constrained than an ordinary one.",
                                "properties": {
                                    "uncommitted": {"type": "boolean"},
                                    "base": {"type": "string", "description": "Review this branch against the base."},
                                    "commit": {"type": "string"},
                                    "title": {"type": "string"},
                                },
                                "additionalProperties": False,
                            },
                            "schema": {"type": "object", "description": "A JSON Schema the agent's final answer must fit, so the report comes back structured instead of as prose. Every object in it is given additionalProperties:false and a complete required list before it is sent, because the API rejects a schema without them - after the agent is already running, which wastes the allowance."},
                            "model": {"type": "string", "description": "Per-job model override."},
                        },
                        "required": ["name", "prompt"],
                        "additionalProperties": False,
                    },
                },
                "max_parallel": {"type": "integer", "description": "How many run at once. Default 3, capped at 6."},
                "model": {"type": "string", "description": "Model for every job that does not name its own."},
                "dry_run": {"type": "boolean", "description": "Build and validate everything, write the run directory, spawn nothing, and return the exact argv per agent. Costs nothing."},
            },
            "required": ["jobs"],
            "additionalProperties": False,
        },
    },
    {
        "name": "collect",
        "title": "Read what the agents have brought back",
        "description": (
            "Report the state of every agent in a run and the report of each one that has "
            "finished. Starts no new model call of its own, but DOES start agents that were "
            "queued by dispatch - that is how a queue drains, and those were already approved "
            "when dispatch was called.\n\n"
            "`done` is true only when nothing is queued and nothing is running. With "
            "wait_seconds it waits, draining the queue as slots free, and returns what it has "
            "when the time is up."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "run_id": {"type": "string", "description": "Default: the most recent run."},
                "wait_seconds": {"type": "integer", "description": "Wait up to this long for agents to finish, 0-300. Default 0: answer immediately."},
                "names": {"type": "array", "items": {"type": "string"}, "description": "Only report these agents. The queue still drains for all of them."},
                "full": {"type": "boolean", "description": "Include the tail of each agent's stderr. Useful when one failed."},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "follow_up",
        "title": "Send one more turn to an agent that already ran",
        "description": (
            "Resume a finished agent's session by its thread id and ask it one more thing, "
            "keeping everything it already read. SPENDS QUOTA.\n\n"
            "Note a real limitation: `codex exec resume` accepts no sandbox flag, so a followed-up "
            "agent is not constrained the way the original was. Say so if it matters."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "Which agent of the run."},
                "prompt": {"type": "string", "description": "What to ask it now."},
                "run_id": {"type": "string", "description": "Default: the most recent run."},
                "schema": {"type": "object", "description": "A JSON Schema for the answer."},
                "model": {"type": "string"},
                "dry_run": {"type": "boolean"},
            },
            "required": ["name", "prompt"],
            "additionalProperties": False,
        },
    },
]


def schema_of(name):
    for t in TOOLS:
        if t["name"] == name:
            return t.get("inputSchema") or {}
    return {}


def unknown_args(name, args):
    """Argument names this tool does not have, in the order they were given.

    Only the top level: a job's own keys are checked by runner.validate, which
    has the job's name to put in the message.
    """
    schema = schema_of(name)
    if schema.get("additionalProperties") is not False:
        return []
    known = set(schema.get("properties") or {})
    return [k for k in args if k not in known] if isinstance(args, dict) else []


def tool_check_setup(_args):
    binary = codex_bin()
    version = None
    # "ready" used to mean a non-empty string and a word in auth.json, so a
    # codex_bin pointing at a file that does not exist, or at something that
    # exits nonzero, was reported as ready and every dispatch then failed one
    # job at a time. Readiness now means the probe actually ran.
    probe_ok = False
    if binary:
        try:
            out = subprocess.run([binary, "--version"], stdin=subprocess.DEVNULL,
                                 env=runner.plan_env(),
                                 capture_output=True, text=True, timeout=20)
            version = (out.stdout or out.stderr or "").strip().splitlines()[0] if \
                (out.stdout or out.stderr or "").strip() else ""
            if out.returncode != 0:
                version = "exited %d: %s" % (out.returncode, version or "no output")
            else:
                probe_ok = True
        except Exception as exc:
            version = "could not run it: %s" % exc
    mode = auth_mode()
    cfg = config()

    warnings = []
    toml_path = os.path.join(CODEX_HOME, "config.toml")
    if os.path.isfile(toml_path) and not cfg.get("user_config"):
        warnings.append(
            "%s exists. field-agent passes --ignore-user-config, so agents do NOT inherit it - "
            "including any openai_base_url that would send them to a different provider. Set "
            "user_config: true in %s to inherit it anyway." % (toml_path, CONFIG_PATH))
    if cfg.get("model"):
        warnings.append(
            "The model name goes through to `codex exec -m` untouched, and a ChatGPT plan "
            "accepts only some of them: a name the plan does not cover fails the agent with "
            "\"is not supported when using Codex with a ChatGPT account\" after it has started. "
            "field-agent keeps no allow-list, because the plan's own list changes without it. "
            "Check a new name with one cheap agent before a fan-out leans on it.")
    if os.environ.get("OPENAI_API_KEY"):
        warnings.append(
            "OPENAI_API_KEY is set in this environment. field-agent removes it from every "
            "agent's environment, so codex cannot bill against it; it is mentioned only so "
            "nobody assumes it is doing anything here.")
    runs = 0
    try:
        runs = len([n for n in os.listdir(RUNS) if os.path.isdir(os.path.join(RUNS, n))])
    except OSError:
        pass

    ready = bool(binary) and probe_ok and mode == "chatgpt"
    if binary and not probe_ok:
        warnings.append("%s did not answer --version, so no agent can be started through it."
                        % binary)
    report = [
        "codex CLI    : %s" % (("%s  (%s)" % (version, binary)) if binary
                               else "NOT FOUND - brew install --cask codex, then codex login"),
        "Signed in as : %s" % (mode or "nothing - run `codex login` and choose ChatGPT"),
        "Billing      : the ChatGPT plan. field-agent has no API-key path at all.",
        "State        : %s (%d run%s kept)" % (HOME, runs, "" if runs == 1 else "s"),
        "Config       : %s%s" % (CONFIG_PATH, "" if os.path.isfile(CONFIG_PATH) else " (absent; defaults apply)"),
        "Parallel     : %d at once, %d jobs per dispatch at most"
        % (int(cfg.get("max_parallel") or runner.DEFAULT_PARALLEL), runner.MAX_JOBS),
        "Model        : %s" % (
            ("%s  (from %s; a job or dispatch can override it)"
             % (cfg.get("model"), CONFIG_PATH)) if cfg.get("model")
            else "codex's own default (no \"model\" in config; set one per job, "
                 "per dispatch, or in the config)"),
        "Server       : %s %s on python %s" % (SERVER_NAME, SERVER_VERSION, sys.version.split()[0]),
        "",
        "Ready to send agents: %s" % ("yes" if ready else "no - fix the lines above"),
    ]
    for w in warnings:
        report += ["", "Note: " + w]
    return {"content": [{"type": "text", "text": "\n".join(report)}],
            "structuredContent": {"ready": ready, "codex": binary, "version": version,
                                  "auth_mode": mode, "home": HOME, "runs": runs,
                                  "warnings": warnings}}


def tool_dispatch(args):
    jobs = args.get("jobs")
    runner.validate(jobs)
    dry = bool(args.get("dry_run"))
    binary = codex_bin() if dry else require_ready()
    binary = binary or "codex"
    cfg = config()
    ignore_user_config = not cfg.get("user_config")

    want = args.get("max_parallel")
    default_parallel = int(cfg.get("max_parallel") or runner.DEFAULT_PARALLEL)
    max_parallel = max(1, min(runner.MAX_JOBS, int(want) if want else default_parallel))

    for _ in range(8):
        run_id = runner.new_run_id()
        d = run_dir(run_id)
        try:
            os.makedirs(d)               # never exist_ok: a reused run directory
            break                        # silently orphaned the agents already in it
        except FileExistsError:
            continue
    else:
        raise RuntimeError("could not make a fresh run directory in %s" % RUNS)
    try:
        os.chmod(d, 0o700)
    except OSError:
        pass

    planned = []
    for job in jobs:
        job_dir = private_dir(os.path.join(d, job["name"]))
        if job.get("schema"):
            write_private(os.path.join(job_dir, "schema.json"),
                          json.dumps(runner.strict_schema(job["schema"])))
        model = job.get("model") or args.get("model") or cfg.get("model")
        argv, mode = runner.build_argv(job, job_dir, codex_bin=binary,
                                       model=args.get("model") or cfg.get("model"),
                                       ignore_user_config=ignore_user_config)
        cwd = os.path.abspath(os.path.expanduser(job.get("cwd") or cfg.get("default_cwd") or os.getcwd()))
        write_private(os.path.join(job_dir, "argv.json"), json.dumps({"argv": argv}, indent=1))
        write_meta(job_dir, {
            "name": job["name"], "mode": mode, "cwd": cwd, "model": model,
            "sandbox": None if mode != "exec" else ("workspace-write" if job.get("writable") else "read-only"),
            "schema": bool(job.get("schema")),
            "state": "planned" if dry else "queued", "pid": None,
            "queued_at": time.time(),
        })
        planned.append({"name": job["name"], "mode": mode, "cwd": cwd, "argv": argv})

    write_private(os.path.join(d, "run.json"),
                  json.dumps({"run_id": run_id, "names": [j["name"] for j in jobs],
                              "max_parallel": max_parallel, "created_at": time.time(),
                              "dry_run": dry}, indent=1))

    if dry:
        text = ("Dry run: %d agent%s planned, none started, no quota spent.\n%s\n\n"
                % (len(planned), "" if len(planned) == 1 else "s", d)
                + "\n".join("  %-14s %s\n    %s" % (p["name"], p["mode"], " ".join(p["argv"]))
                            for p in planned))
        return {"content": [{"type": "text", "text": text}],
                "structuredContent": {"run_id": run_id, "run_dir": d, "dry_run": True,
                                      "agents": planned}}

    run = load_run(run_id)
    started = []
    for job in jobs:
        if len(started) >= max_parallel:
            break
        try:
            start_job(run, job["name"], binary)
            started.append(job["name"])
        except Exception as exc:
            log("failed to start %s: %r" % (job["name"], exc))

    agents = agents_of(run)
    queued = [a["name"] for a in agents if a["state"] == "queued"]
    text = ["Sent %d agent%s on the ChatGPT plan." % (len(started), "" if len(started) == 1 else "s")]
    for a in agents:
        text.append("  %-14s %-8s %s" % (a["name"], a["state"], a["cwd"] or ""))
    text.append("")
    text.append("run_id: %s" % run_id)
    if queued:
        text.append("%d queued (max_parallel is %d). Queued agents start when you call collect - "
                    "nothing runs in the background, so collect is not optional."
                    % (len(queued), max_parallel))
    text.append("Each running agent is spending the user's ChatGPT allowance. Call collect to see "
                "what came back; do not start more until these are in.")
    return {"content": [{"type": "text", "text": "\n".join(text)}],
            "structuredContent": {"run_id": run_id, "run_dir": d, "max_parallel": max_parallel,
                                  "launched": len(started), "queued": len(queued),
                                  "agents": agents}}


def tool_collect(args):
    run_id = args.get("run_id") or latest_run()
    run = load_run(run_id)
    wait = max(0, min(300, int(args.get("wait_seconds") or 0)))

    deadline = time.time() + wait
    while True:
        # An agent that finished is still a zombie until someone waits for it,
        # and collect is the one place that is here while agents are ending.
        runner.reap()
        # Re-read the run each poll. A collect that waits holds a name list
        # from the moment it started, so a follow-up another server added
        # while it waited was invisible and the wait could return "everything
        # is in" with an agent still spending quota.
        try:
            run = load_run(run_id)
        except RuntimeError:
            pass
        agents = agents_of(run)
        if not run.get("dry_run") and any(a["state"] == "queued" for a in agents):
            # collect starts queued agents, which is a real codex run, so the
            # same sign-in rule applies here as in dispatch. Without this the
            # queue was the one path that skipped the gate.
            drain(run, agents, require_ready())
            agents = agents_of(run)
        if run.get("dry_run"):
            break
        pending = [a for a in agents if a["state"] in ("queued", "running", "starting")]
        if not pending or time.time() >= deadline:
            break
        time.sleep(1)

    counts = {}
    for a in agents:
        counts[a["state"]] = counts.get(a["state"], 0) + 1
    done = (bool(run.get("dry_run"))
            or not any(a["state"] in ("queued", "running", "starting") for a in agents))

    wanted = args.get("names")
    shown = [a for a in agents if not wanted or a["name"] in wanted]
    if not args.get("full"):
        for a in shown:
            a.pop("stderr_tail", None)

    lines = ["Run %s - %s" % (run_id, "everything is in" if done else "still working")]
    lines.append("  " + ", ".join("%d %s" % (n, s) for s, n in sorted(counts.items())))
    lines.append("")
    for a in shown:
        head = "  %-14s %-8s" % (a["name"], a["state"])
        if a["state"] == "failed":
            head += " exit %s" % (a["exit_code"] if a["exit_code"] is not None
                                  else "unknown - it died without recording one")
            if a.get("error"):
                head += "\n      %s" % a["error"]
        if a["tokens"]:
            head += "  %s tokens in / %s out" % (a["tokens"].get("input_tokens", "?"),
                                                 a["tokens"].get("output_tokens", "?"))
        lines.append(head)
        if a["report"] not in (None, ""):
            body = a["report"] if isinstance(a["report"], str) else json.dumps(a["report"], indent=1)
            lines.append("".join("      " + l + "\n" for l in body.splitlines())[:4000].rstrip())
        if a.get("report_truncated"):
            lines.append("      (report cut at %d KiB; all of it is in %s)"
                         % (runner.REPORT_LIMIT // 1024, a.get("report_path")))
        if a["report_parse_error"]:
            lines.append("      (%s)" % a["report_parse_error"])
        if args.get("full") and a.get("stderr_tail"):
            lines.append("      stderr: " + a["stderr_tail"][-600:].replace("\n", "\n      "))
    if run.get("dry_run"):
        lines += ["", "This was a dry run: these agents were planned and never started, and "
                      "nothing was spent."]
    elif not done:
        tail = "Call collect again - with wait_seconds if you want it to block."
        if counts.get("running") or counts.get("starting"):
            tail += " Quota is being spent while agents run."
        else:
            tail += " Nothing is running: the rest are queued and start on the next collect."
        lines += ["", tail]
    for a in shown:
        if a.get("start_error"):
            lines.append("  %-14s could not start: %s" % (a["name"], a["start_error"]))
    return {"content": [{"type": "text", "text": "\n".join(lines)}],
            "structuredContent": {"run_id": run_id, "run_dir": run["dir"], "done": done,
                                  "counts": counts, "agents": shown}}


def tool_follow_up(args):
    run_id = args.get("run_id") or latest_run()
    run = load_run(run_id)
    name = args.get("name")
    if name not in run["names"]:
        raise ValueError("run %s has no agent called %r (it has: %s)"
                         % (run_id, name, ", ".join(run["names"])))
    prompt = args.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ValueError("give a prompt")

    source_dir = job_dir_of(run, name)
    if source_dir is None:
        raise ValueError(
            "%r is in run %s's index but is not a directory inside it. field-agent will not "
            "follow it." % (name, run_id))
    previous = runner.read_agent(source_dir)
    if not previous["thread_id"]:
        raise RuntimeError(
            "%s has no thread id yet, so there is no session to resume. It is %s."
            % (name, previous["state"]))
    # "Resume a finished agent" was documented and never enforced: a thread id
    # appears in the event stream on the agent's FIRST line, so a follow-up was
    # accepted while the original turn was still running - two codex processes
    # on one session, and nothing here can say what that does to its contents.
    if previous["state"] not in ("done", "failed"):
        raise RuntimeError(
            "%s is %s. A session can be resumed when its turn has finished - collect it "
            "first, then follow up." % (name, previous["state"]))

    dry = bool(args.get("dry_run"))
    if not dry:
        # dispatch and collect both honour max_parallel; follow_up was the one
        # launch path that did not, so max_parallel: 1 could be holding three
        # agents in the queue while three resumed turns ran.
        # Before the binary probe, not after: whether the run has a free slot
        # is knowable without codex, and asking that first makes the refusal
        # the same on a machine that has codex and one that does not.
        busy = sum(1 for a in agents_of(run) if a["state"] in ("running", "starting"))
        if busy >= run["max_parallel"]:
            raise RuntimeError(
                "%d of this run's %d slots are busy. Collect what is running before resuming "
                "another turn." % (busy, run["max_parallel"]))
    binary = codex_bin() if dry else require_ready()
    binary = binary or "codex"
    if dry:
        # A dry run spawns nothing, so it must not reserve a turn number: the
        # schema and argv files have to be real, but they go in a hidden
        # directory that collect skips, and the next real follow-up still gets
        # the next number.
        label = "%s+dry" % name
        # Per call, not per agent: two dry runs for the same agent used to
        # share the directory, so one's argv.json ended up pointing at the
        # other's schema.json. The leading dot keeps it out of collect, and
        # out of reach of any real turn label.
        job_dir = private_dir(os.path.join(
            run["dir"], ".dry-%s-%d-%s" % (name, os.getpid(), binascii.hexlify(os.urandom(4)).decode())))
    else:
        label, job_dir = reserve_turn(run, name)
    job = {"name": name, "prompt": prompt, "schema": args.get("schema"),
           "model": args.get("model")}
    try:
        if job["schema"]:
            write_private(os.path.join(job_dir, "schema.json"),
                          json.dumps(runner.strict_schema(job["schema"])))
        argv, mode = runner.build_argv(job, job_dir, codex_bin=binary,
                                       model=args.get("model") or config().get("model"),
                                       ignore_user_config=not config().get("user_config"),
                                       thread_id=previous["thread_id"])
        write_private(os.path.join(job_dir, "argv.json"), json.dumps({"argv": argv}, indent=1))
        cwd = previous["cwd"] or run["dir"]
        write_meta(job_dir, {"name": label, "mode": "resume", "cwd": cwd,
                             "model": job.get("model") or config().get("model"),
                             "sandbox": None, "schema": bool(job["schema"]),
                             "state": "queued", "pid": None, "queued_at": time.time()})
    except BaseException:
        # The turn number is reserved before this work, because the work is
        # what can fail. Keeping the empty directory would spend one of the
        # 200 turns on a rejected model, every time, until none were left.
        if not dry:
            release_turn(job_dir)
        raise
    if dry:
        return {"content": [{"type": "text", "text": "Dry run, nothing started:\n  " + " ".join(argv)}],
                "structuredContent": {"run_id": run_id, "argv": argv, "dry_run": True}}

    # Order matters, and the first version of this got it wrong: publishing
    # the name while the job still read "queued" handed another server's
    # collect a job it was entitled to start, and the claim's answer was
    # thrown away, so both spawned. Claim it, record it as starting, and only
    # then publish the name - by which time no drain will touch it.
    if not claim(job_dir):
        raise RuntimeError(
            "%s is already claimed by another field-agent process; it is "
            "running or just ran. collect it instead of resuming it twice." % label)
    meta_path = os.path.join(job_dir, "meta.json")
    with open(meta_path, "r", encoding="utf-8") as fh:
        meta = json.load(fh)
    meta.update({"state": "starting", "started_at": time.time()})
    write_meta(job_dir, meta)
    add_name(run, label)
    pid = runner.spawn(argv, job_dir, cwd)
    meta.update({"pid": pid, "state": "running"})
    try:
        write_meta(job_dir, meta)
    except OSError as exc:
        log("resumed %s (pid %d) but could not record it: %r" % (label, pid, exc))
    return {"content": [{"type": "text", "text":
                         "Resumed %s as %s (thread %s). It is spending quota now; collect to "
                         "read the answer.\nNote: a resumed turn carries no sandbox flag - codex "
                         "exec resume does not accept one." % (name, label, previous["thread_id"])}],
            "structuredContent": {"run_id": run_id, "name": label,
                                  "thread_id": previous["thread_id"], "pid": pid}}


HANDLERS = {"check_setup": tool_check_setup, "dispatch": tool_dispatch,
            "collect": tool_collect, "follow_up": tool_follow_up}


# One line of stdio is one JSON-RPC frame. The ceiling is generous for a
# prompt and small enough that a stream with no newline in it cannot grow
# without bound before anything looks at it.
MAX_FRAME = 8 * 1024 * 1024


def _reject_json_constant(name):
    raise ValueError("%s is not valid JSON" % name)


def valid_id(value):
    """True for an id this server may echo.

    JSON-RPC allows a string or a number. An object or an array is not an id,
    and echoing one back - which this did - puts caller-supplied structure
    into a response field. Booleans are numbers to isinstance, so they are
    named out.
    """
    if isinstance(value, bool):
        return False
    if isinstance(value, str):
        return True
    if isinstance(value, int):
        return True
    if isinstance(value, float):
        return value == value and value not in (float("inf"), float("-inf"))
    return False


STATE = {"initialized": False}


def handle(message):
    if not isinstance(message, dict):
        return {"jsonrpc": "2.0", "id": None,
                "error": {"code": -32600, "message": "Invalid Request: expected an object"}}
    method = message.get("method")
    has_id = "id" in message
    msg_id = message.get("id")
    params = message.get("params")

    # A notification is a message with NO id. An explicit "id": null is a
    # malformed request, and treating the two the same meant a client that
    # sent one got silence and no idea why.
    if has_id and not valid_id(msg_id):
        return {"jsonrpc": "2.0", "id": None,
                "error": {"code": -32600,
                          "message": "Invalid Request: id must be a string or a number, not %s"
                                     % type(msg_id).__name__}}
    if message.get("jsonrpc") != "2.0":
        if not has_id:
            return None
        return {"jsonrpc": "2.0", "id": msg_id,
                "error": {"code": -32600,
                          "message": "Invalid Request: jsonrpc must be \"2.0\", not %r"
                                     % (message.get("jsonrpc"),)}}
    if not isinstance(method, str):
        if not has_id:
            return None
        return {"jsonrpc": "2.0", "id": msg_id,
                "error": {"code": -32600, "message": "Invalid Request: method must be a string"}}
    if params is not None and not isinstance(params, dict):
        if not has_id:
            return None
        return {"jsonrpc": "2.0", "id": msg_id,
                "error": {"code": -32602, "message": "Invalid params: expected an object"}}
    params = params or {}
    if not has_id:
        if method == "notifications/initialized":
            STATE["initialized"] = True
        return None

    def ok(result):
        return {"jsonrpc": "2.0", "id": msg_id, "result": result}

    def fail(code, text):
        return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": text}}

    if method == "initialize":
        asked = params.get("protocolVersion")
        if not isinstance(asked, str) or not asked:
            return fail(-32602, "initialize needs a protocolVersion string. This server speaks: "
                                + ", ".join(SUPPORTED_PROTOCOLS))
        client = params.get("clientInfo")
        if not isinstance(client, dict) or not isinstance(client.get("name"), str):
            return fail(-32602, "initialize needs clientInfo with a name.")
        if params.get("capabilities") is not None and not isinstance(params["capabilities"], dict):
            return fail(-32602, "initialize's capabilities must be an object.")
        if STATE["initialized"]:
            # One connection, one handshake. Accepting a second one silently
            # meant a client could renegotiate the protocol version mid-session
            # and nothing here would notice which one was in force.
            return fail(-32600, "this connection is already initialized.")
        STATE["initialized"] = True
        return ok({
            "protocolVersion": asked if asked in SUPPORTED_PROTOCOLS else LATEST_PROTOCOL,
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            "instructions": ("Agents cost the user's ChatGPT quota: say how many you are starting "
                             "and why before calling dispatch. Queued agents only start when you "
                             "call collect."),
        })
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": TOOLS})
    if method == "tools/call":
        asked_name = params.get("name")
        if not isinstance(asked_name, str):
            # A list here used to reach HANDLERS.get, raise TypeError on the
            # unhashable key and come back as -32603: a server fault for what
            # is plainly a bad argument.
            return fail(-32602, "tools/call needs a tool name as a string, not %s"
                                % type(asked_name).__name__)
        handler = HANDLERS.get(asked_name)
        if handler is None:
            return fail(-32602, "Unknown tool: %s" % asked_name)
        args = params.get("arguments") or {}
        # Every schema says additionalProperties:false, but nothing enforced it,
        # and a misspelled key is not a harmless key: `wait_s` instead of
        # `wait_seconds` read as "do not wait", so collect answered "still
        # running" the instant it was called and looked like a tool that
        # ignores its own argument. Refuse it by name instead.
        bad = unknown_args(asked_name, args)
        if bad:
            return fail(-32602, "%s takes no argument %s. It takes: %s" % (
                asked_name, ", ".join(repr(b) for b in bad),
                ", ".join(sorted(schema_of(asked_name).get("properties") or {})) or "nothing"))
        try:
            return ok(handler(args))
        except Exception as exc:
            log("tool failed: %r" % exc)
            return ok({"content": [{"type": "text", "text": str(exc)}], "isError": True})
    return fail(-32601, "Method not found: %s" % method)


def main():
    private_dir(HOME)
    private_dir(RUNS)
    log("started; state in %s" % HOME)
    # Bytes, decoded here, one frame at a time.
    #
    # A single non-UTF-8 byte used to raise UnicodeDecodeError out of the for
    # loop itself, past every try, and the server died; the fix for that was
    # errors="replace", which went too far the other way - a bad byte inside
    # an id became U+FFFD and got a success response, as if the client had
    # sent that. The transport is UTF-8, so an undecodable frame is a parse
    # error: say so and keep the connection.
    source = sys.stdin.buffer
    try:
        out = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8",
                               errors="strict", newline="\n", write_through=True)
    except Exception:
        out = sys.stdout

    def emit(obj):
        out.write(json.dumps(obj, allow_nan=False) + "\n")
        out.flush()

    for raw in source:
        if len(raw) > MAX_FRAME:
            # Refusing the frame is the point: it has already been buffered by
            # readline, and parsing it would be the expensive half.
            emit({"jsonrpc": "2.0", "id": None,
                  "error": {"code": -32600,
                            "message": "Invalid Request: frame of %d bytes is over the %d-byte "
                                       "limit" % (len(raw), MAX_FRAME)}})
            continue
        try:
            line = raw.decode("utf-8").strip()
        except UnicodeDecodeError as exc:
            emit({"jsonrpc": "2.0", "id": None,
                  "error": {"code": -32700, "message": "Parse error: not UTF-8 (%s)" % exc}})
            continue
        if not line:
            continue
        try:
            # NaN and Infinity are valid to Python's parser and invalid JSON to
            # everyone else. Accepting one in an id meant the error response
            # echoing it was itself invalid JSON.
            message = json.loads(line, parse_constant=_reject_json_constant)
        except Exception:
            emit({"jsonrpc": "2.0", "id": None,
                  "error": {"code": -32700, "message": "Parse error"}})
            continue
        try:
            response = handle(message)
        except Exception as exc:
            log("handler crashed: %r" % exc)
            echo = message.get("id") if isinstance(message, dict) else None
            response = {"jsonrpc": "2.0",
                        "id": echo if valid_id(echo) else None,
                        "error": {"code": -32603, "message": "Internal error: %s" % exc}}
        if response is not None:
            try:
                emit(response)
            except (ValueError, TypeError) as exc:
                # The fallback used to echo message["id"] unvalidated, so an
                # id this server would never accept came back out in its own
                # error. Only an id valid_id() approved, or null.
                echo = message.get("id") if isinstance(message, dict) else None
                emit({"jsonrpc": "2.0",
                      "id": echo if valid_id(echo) else None,
                      "error": {"code": -32603,
                                "message": "result could not be encoded as JSON: %s" % exc}})


if __name__ == "__main__":
    main()
