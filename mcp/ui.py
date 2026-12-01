"""The live screen: who is out, on what model, doing what, and a box to type in.

Three reasons this is not a dependency on curses, rich or textual:

  - field-agent has no dependencies, and a watch screen is not worth the first
    one. Everything here is ANSI escapes, termios and select, all stdlib.
  - curses takes over the terminal in a way that is awkward to test. The parts
    worth testing here - what a line of the table says, what a typed command
    means - are plain functions over plain data, and the suite calls them
    directly as well as driving the whole thing through a pty.
  - a redraw is cheap. Every number on screen comes from read_agent, which is
    disk reads of files the agents are appending to, so the screen is a view
    of the same state collect reports and cannot disagree with it.

What it does NOT do is poll a model or spend anything by refreshing. The one
thing on this screen that spends the allowance is a command you type, and the
two that spend it ask first.
"""

import json
import os
import select
import sys
import termios
import time
import tty

REFRESH = 0.5           # seconds between redraws while nothing is typed
LOG_LINES = 6           # how much of the message log stays on screen
MIN_COLS = 48


class Quit(Exception):
    pass


# ------------------------------------------------------------------ plain data

def fit(text, width):
    """Cut to width, with a marker, never wrapping.

    A table that wraps is a table that reflows every refresh, which makes a
    live screen unreadable. One row is one line, always.
    """
    text = "" if text is None else str(text)
    text = text.replace("\t", " ")
    text = "".join(ch if ch >= " " and ch != "\x7f" else " " for ch in text)
    if width <= 0:
        return ""
    if len(text) <= width:
        return text
    if width <= 1:
        return text[:width]
    return text[:width - 1] + "~"


def human_tokens(tokens):
    if not isinstance(tokens, dict):
        return "-/-"

    def short(n):
        try:
            n = int(n)
        except (TypeError, ValueError):
            return "?"
        if n < 1000:
            return str(n)
        if n < 1000000:
            return "%.1fk" % (n / 1000.0)
        return "%.1fM" % (n / 1000000.0)
    return "%s/%s" % (short(tokens.get("input_tokens")),
                      short(tokens.get("output_tokens")))


def doing(agent):
    """The "DOING" column: what this agent is actually up to.

    Prefers the live event stream over the state word, because "running" tells
    the watcher nothing they did not already know.
    """
    act = agent.get("activity")
    if agent["state"] in ("queued", "planned"):
        return "waiting for a free slot" if agent["state"] == "queued" else "planned, not started"
    if agent["state"] == "failed" and agent.get("error"):
        return "failed: %s" % agent["error"]
    if isinstance(act, dict) and (act.get("text") or act.get("kind")):
        kind = act.get("kind") or ""
        text = act.get("text") or ""
        if kind.startswith("command_execution"):
            return "$ %s" % text if text else "$ (a command)"
        if kind.startswith(("agent_message", "assistant_message")):
            return text or "writing"
        if kind.startswith("reasoning"):
            return "thinking: %s" % text if text else "thinking"
        if kind.startswith("file_change"):
            return "editing %s" % text if text else "editing files"
        if kind.startswith("web_search"):
            return "searching: %s" % text if text else "searching"
        return ("%s %s" % (kind.rstrip("."), text)).strip()
    if agent["state"] == "starting":
        return "starting up"
    if agent["state"] == "done":
        return "finished, report is in"
    return "no output yet"


def elapsed(agent, now=None):
    if agent.get("duration_s") is not None:
        return "%ss" % agent["duration_s"]
    started = agent.get("started_at")
    if not started:
        return "-"
    return "%ds" % max(0, int((now or time.time()) - started))


def layout(rows, cols, run_id, agents, log, buffer, confirm=None, version="?", now=None):
    """The whole screen as a list of lines, each already cut to `cols`.

    A pure function of what is on disk and what has been typed, so the suite
    can assert on a screen without a terminal anywhere near it.
    """
    cols = max(MIN_COLS, int(cols))
    rows = max(10, int(rows))
    rule = "-" * cols
    counts = {}
    for a in agents:
        counts[a["state"]] = counts.get(a["state"], 0) + 1
    tally = ", ".join("%d %s" % (n, s) for s, n in sorted(counts.items())) or "none yet"

    head = "field-agent %s" % version
    right = "run %s" % (run_id or "(no run yet)")
    gap = cols - len(head) - len(right)
    out = [fit(head + " " * max(1, gap) + right, cols)]
    left = "%d agent%s: %s" % (len(agents), "" if len(agents) == 1 else "s", tally)
    hint = "queue drains here - type help"
    gap = cols - len(left) - len(hint)
    out.append(fit(left + " " * max(1, gap) + hint, cols))
    out.append(rule)

    # Columns are fixed so the eye can follow a row between refreshes; DOING
    # takes whatever is left, because it is the one that says anything.
    widths = [14, 9, 16, 12, 7]
    doing_w = cols - sum(widths) - len(widths)
    if doing_w < 12:                       # a narrow terminal drops the model
        widths[2] = 0
        doing_w = cols - sum(widths) - len(widths)

    # The agents are the point and the log is the footnote, so a short
    # terminal shrinks the log rather than the table. Fixed at six, a
    # fourteen-line window showed one agent of six and said "and 5 more"
    # under a log nobody had asked to see.
    log_rows = max(2, min(LOG_LINES, (rows - 8) // 2))

    def row(cells):
        parts = []
        for cell, w in zip(cells, widths):
            if w:
                parts.append(fit(cell, w).ljust(w))
        parts.append(fit(cells[-1], max(1, doing_w)))
        return fit(" ".join(parts), cols)

    out.append(row(["NAME", "STATE", "MODEL", "TOKENS", "TIME", "DOING"]))
    body = rows - len(out) - log_rows - 4
    shown = agents[:max(1, body)]
    for a in shown:
        out.append(row([a["name"], a["state"], a.get("model") or "default",
                        human_tokens(a.get("tokens")), elapsed(a, now), doing(a)]))
    if len(agents) > len(shown):
        out.append(fit("  ... and %d more" % (len(agents) - len(shown)), cols))
    while len(out) < rows - log_rows - 3:
        out.append("")

    out.append(rule)
    tail = list(log)[-log_rows:]
    for line in tail:
        out.append(fit(line, cols))
    while len(out) < rows - 2:
        out.append("")
    out.append(rule)
    if confirm:
        out.append(fit("%s  [y/N] %s" % (confirm["question"], buffer), cols))
    else:
        out.append(fit("> " + buffer, cols))
    return out[:rows]


HELP = [
    "send NAME PROMPT      start one agent (asks first: it spends your allowance)",
    "followup NAME PROMPT  one more turn on an agent that finished (asks first)",
    "collect               refresh now, and start anything queued",
    "stop [NAME]           signal the agents still running",
    "report NAME           the agent's whole report, into the log below",
    "runs                  the runs on this machine",
    "use RUN_ID            watch a different run",
    "model NAME|default    the model the next send will ask for",
    "help, quit            this, and leave (the agents keep running)",
]


def parse_command(line):
    """A typed line to (verb, arguments). Raises ValueError with what to say.

    Deliberately not a shell: a prompt is the rest of the line, verbatim, with
    no quoting rules to get wrong. The cost of the alternative is a prompt
    silently cut in half at the first space the user did not escape.
    """
    line = (line or "").strip()
    if not line:
        return None, {}
    if line.startswith("/"):
        line = line[1:]
    parts = line.split(None, 1)
    verb = parts[0].lower()
    rest = parts[1].strip() if len(parts) > 1 else ""
    alias = {"follow-up": "followup", "follow_up": "followup", "q": "quit",
             "exit": "quit", "h": "help", "?": "help", "ls": "runs",
             "refresh": "collect", "r": "collect"}
    verb = alias.get(verb, verb)

    if verb in ("help", "quit", "collect", "runs"):
        return verb, {}
    if verb in ("send", "followup"):
        bits = rest.split(None, 1)
        if len(bits) < 2 or not bits[1].strip():
            raise ValueError("%s needs a name and then the prompt: %s reviewer read src/ and report"
                             % (verb, verb))
        return verb, {"name": bits[0], "prompt": bits[1].strip()}
    if verb == "stop":
        return verb, {"name": rest or None}
    if verb == "report":
        if not rest:
            raise ValueError("report needs an agent name")
        return verb, {"name": rest.split()[0]}
    if verb == "use":
        if not rest:
            raise ValueError("use needs a run id")
        return verb, {"run_id": rest.split()[0]}
    if verb == "model":
        if not rest:
            raise ValueError("model needs a name, or the word default")
        value = rest.split()[0]
        return verb, {"model": None if value == "default" else value}
    raise ValueError("no command called %r. Type help." % verb)


# ------------------------------------------------------------------ the screen

class Screen(object):
    """The loop, and the only part that touches the terminal."""

    def __init__(self, fa, run_id=None, out=None, inp=None):
        self.fa = fa
        self.run_id = run_id
        self.out = out or sys.stdout
        self.inp = inp or sys.stdin
        self.log = []
        self.buffer = ""
        self.confirm = None
        self.model = None
        self.agents = []
        self.stop_after = None

    # -- state

    def say(self, msg):
        for line in str(msg).splitlines() or [""]:
            self.log.append("%s  %s" % (time.strftime("%H:%M:%S"), line))
        del self.log[:-200]

    def refresh(self):
        """Re-read the run, and start anything queued.

        Draining here is the same contract collect has: a queued agent only
        ever starts when something looks at the run, and the allowance for it
        was approved when it was sent. The header says so, because a screen
        that quietly starts agents would be the worst kind of surprise.
        """
        if not self.run_id:
            try:
                self.run_id = self.fa.latest_run()
            except Exception:
                self.agents = []
                return
        try:
            res = self.fa.tool_collect({"run_id": self.run_id})
            self.agents = res["structuredContent"]["agents"]
        except Exception as exc:
            self.agents = []
            self.say("cannot read run %s: %s" % (self.run_id, exc))
            self.run_id = None

    # -- commands

    def do(self, verb, args):
        if verb == "quit":
            raise Quit()
        if verb == "help":
            for line in HELP:
                self.say(line)
            return
        if verb == "collect":
            self.refresh()
            self.say("refreshed; anything queued has been started")
            return
        if verb == "runs":
            try:
                ids = sorted(n for n in os.listdir(self.fa.RUNS)
                             if self.fa.runner.RUN_ID_RE.match(n))
            except OSError:
                ids = []
            if not ids:
                self.say("no runs yet")
            for rid in ids[-5:]:
                self.say("%s%s" % (rid, "  <- watching" if rid == self.run_id else ""))
            return
        if verb == "use":
            self.run_id = args["run_id"]
            self.refresh()
            self.say("watching %s" % self.run_id)
            return
        if verb == "model":
            self.model = args["model"]
            self.say("the next send will ask for %s" % (self.model or "codex's own default"))
            return
        if verb == "report":
            self.show_report(args["name"])
            return
        if verb == "stop":
            self.do_stop(args.get("name"))
            return
        if verb in ("send", "followup"):
            # The two that cost money, so neither runs on one keystroke.
            what = ("send %s on %s" % (args["name"], self.model or "codex's default")
                    if verb == "send" else "resume %s for one more turn" % args["name"])
            self.confirm = {"verb": verb, "args": args,
                            "question": "%s? That spends one turn of your ChatGPT allowance." % what}
            return
        self.say("not implemented: %s" % verb)

    def spend(self, verb, args):
        if verb == "send":
            job = {"name": args["name"], "prompt": args["prompt"]}
            if self.model:
                job["model"] = self.model
            res = self.fa.tool_dispatch({"jobs": [job], "model": self.model})
            s = res["structuredContent"]
            self.run_id = s["run_id"]
            self.say("sent %s on run %s (%d started, %d queued)"
                     % (args["name"], s["run_id"], s["launched"], s["queued"]))
            if not s["launched"]:
                self.say("nothing started - see the run directory %s" % s["run_dir"])
        else:
            res = self.fa.tool_follow_up({"run_id": self.run_id, "name": args["name"],
                                          "prompt": args["prompt"], "model": self.model})
            s = res["structuredContent"]
            self.say("resumed %s as %s on thread %s" % (args["name"], s["name"], s["thread_id"]))
            self.say("a resumed turn carries no sandbox flag")
        self.refresh()

    def show_report(self, name):
        try:
            run = self.fa.load_run(self.run_id)
            job_dir = self.fa.job_dir_of(run, name)
        except Exception as exc:
            self.say(str(exc))
            return
        if job_dir is None:
            self.say("run %s has no agent called %r" % (self.run_id, name))
            return
        path = os.path.join(job_dir, "final.txt")
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            self.say("%s has written no report yet" % name)
            return
        lines = text.splitlines()
        for line in lines[:LOG_LINES * 2]:
            self.say(line)
        if len(lines) > LOG_LINES * 2:
            self.say("... %d more lines; all of it: field-agent report %s" % (len(lines) - LOG_LINES * 2, name))

    def do_stop(self, name):
        try:
            run = self.fa.load_run(self.run_id)
        except Exception as exc:
            self.say(str(exc))
            return
        wanted = [name] if name else None
        if wanted and name not in run["names"]:
            self.say("run %s has no agent called %r" % (self.run_id, name))
            return
        hit = 0
        for a in self.fa.agents_of(run):
            if wanted and a["name"] not in wanted:
                continue
            if a["state"] in ("running", "starting") and a.get("pid"):
                if self.fa.runner.stop(a["pid"]):
                    hit += 1
                    self.say("signalled %s (pid %s)" % (a["name"], a["pid"]))
                else:
                    self.say("could not signal %s (pid %s)" % (a["name"], a["pid"]))
            elif wanted:
                self.say("%s is %s; left alone" % (a["name"], a["state"]))
        if not hit:
            self.say("nothing was running")
        else:
            self.say("what they spent is not refunded")
        self.fa.runner.reap()
        self.refresh()

    # -- keys

    def key(self, ch):
        if ch in ("\r", "\n"):
            line, self.buffer = self.buffer, ""
            if self.confirm:
                pending, self.confirm = self.confirm, None
                if line.strip().lower() in ("y", "yes"):
                    try:
                        self.spend(pending["verb"], pending["args"])
                    except Exception as exc:
                        self.say("refused: %s" % exc)
                else:
                    self.say("not sent")
                return
            try:
                verb, args = parse_command(line)
            except ValueError as exc:
                self.say(str(exc))
                return
            if verb:
                try:
                    self.do(verb, args)
                except Quit:
                    raise
                except Exception as exc:
                    self.say("refused: %s" % exc)
            return
        if ch in ("\x7f", "\b"):
            self.buffer = self.buffer[:-1]
            return
        if ch == "\x15":                       # ctrl-u
            self.buffer = ""
            return
        if ch in ("\x03", "\x04"):             # ctrl-c, ctrl-d
            raise Quit()
        if ch >= " " and ch != "\x7f":
            self.buffer = (self.buffer + ch)[:400]

    # -- the loop

    def read_key(self):
        """One keystroke, off the file descriptor itself.

        Not sys.stdin.read(1): a TextIOWrapper over a terminal does its own
        buffering, and a keypress that select had already announced could sit
        in it unread - the screen simply ignored what was typed. os.read on
        the fd is what the terminal is actually offering.
        """
        try:
            raw = os.read(self.fileno(), 1)
        except OSError:
            return ""
        if not raw:
            return ""
        # A multi-byte character arrives a byte at a time; gather the rest of
        # it rather than handing half a character to the buffer.
        while True:
            try:
                return raw.decode("utf-8")
            except UnicodeDecodeError:
                if len(raw) >= 4:
                    return ""
                ready, _, _ = select.select([self.fileno()], [], [], 0.05)
                if not ready:
                    return ""
                try:
                    more = os.read(self.fileno(), 1)
                except OSError:
                    return ""
                if not more:
                    return ""
                raw += more

    def fileno(self):
        return self.inp.fileno()

    def draw(self):
        rows, cols = terminal_size()
        lines = layout(rows, cols, self.run_id, self.agents, self.log, self.buffer,
                       self.confirm, self.fa.SERVER_VERSION)
        # Home, then clear each line as it is written: clearing the whole
        # screen first is what makes a refreshing table flicker.
        buf = ["\x1b[H"]
        for line in lines:
            buf.append(line + "\x1b[K\r\n")
        buf.append("\x1b[J")
        self.out.write("".join(buf))
        self.out.flush()

    def loop(self, deadline=None):
        last = 0.0
        while True:
            if deadline and time.time() > deadline:
                return 0
            now = time.time()
            if now - last >= REFRESH:
                self.refresh()
                last = now
            self.draw()
            try:
                ready, _, _ = select.select([self.fileno()], [], [], REFRESH)
            except (OSError, ValueError):
                return 0
            if not ready:
                continue
            data = self.read_key()
            if not data:
                return 0
            if data == "\x1b":                 # an arrow key or similar
                drain_escape(self.fileno())
                continue
            try:
                self.key(data)
            except Quit:
                return 0


def drain_escape(fd):
    """Swallow the rest of an escape sequence so arrow keys do not type."""
    for _ in range(8):
        ready, _, _ = select.select([fd], [], [], 0.01)
        if not ready:
            return
        try:
            ch = os.read(fd, 1)
        except OSError:
            return
        if not ch or ch.decode("latin-1").isalpha() or ch == b"~":
            return


def terminal_size():
    """Rows and columns, or something usable.

    A pty with no window size set answers 0x0 rather than raising, which is
    not an exception and is not a size either: the first version took it and
    drew a ten-line screen into a full terminal.
    """
    for stream in (sys.stdout, sys.stdin):
        try:
            size = os.get_terminal_size(stream.fileno())
        except Exception:
            continue
        if size.columns and size.lines:
            return size.lines, size.columns
    try:
        return (int(os.environ.get("LINES") or 0) or 24,
                int(os.environ.get("COLUMNS") or 0) or 80)
    except ValueError:
        return 24, 80


def start(fa, run_id=None, seconds=None):
    """Take over the terminal, run the loop, give it back whatever happens."""
    if not sys.stdin.isatty():
        sys.stderr.write("field-agent: the ui needs a terminal. "
                         "Use collect and runs in a script instead.\n")
        return 2
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    screen = Screen(fa, run_id)
    screen.say("watching. Type help for what you can do here.")
    sys.stdout.write("\x1b[?1049h\x1b[2J")     # alternate screen, so the
    sys.stdout.flush()                         # scrollback survives this
    try:
        tty.setcbreak(fd)
        return screen.loop(deadline=(time.time() + seconds) if seconds else None)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
        sys.stdout.write("\x1b[?1049l")
        sys.stdout.flush()
        # Leaving the screen is not stopping anything, and saying so is the
        # whole point: the agents are separate processes on a paid plan.
        if screen.run_id:
            live = [a["name"] for a in screen.agents
                    if a["state"] in ("running", "starting", "queued")]
            if live:
                print("field-agent: %s %s still out on run %s."
                      % (", ".join(live), "is" if len(live) == 1 else "are", screen.run_id))
                print("  field-agent collect %s --wait 120" % screen.run_id)
                print("  field-agent stop %s" % screen.run_id)
            else:
                print("field-agent: run %s is all in." % screen.run_id)
