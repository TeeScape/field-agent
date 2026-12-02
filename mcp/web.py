"""The same screen, in a browser.

A local HTTP server over the same four functions behind the MCP tools, so a
page in a browser is a third front end and not a third implementation.

The whole of the security thinking, because this is the one part of field-agent
that opens a socket, and what is on the other side of it can spend money:

  - It binds 127.0.0.1. Not 0.0.0.0, not a configurable host. A machine on the
    same wifi has no business starting agents on this plan.
  - Loopback is not a boundary a browser respects. Any page the user happens
    to have open can POST to http://127.0.0.1:<port>/api/send, and the browser
    will send it. So every call needs a token, and it must arrive in a HEADER:
    a cross-site form POST cannot set one, and the preflight that would ask to
    is refused because this server answers no CORS at all.
  - The token is generated per run of the server, lives in memory, and is
    never written to disk. It reaches the page once, in the URL, and the page
    takes it out of the address bar immediately so it is not in history, in a
    referrer, or on screen over someone's shoulder.
  - An Origin header, if the browser sent one, has to be this server's own.
  - Nothing here takes a path from the request. Three files are served, by
    name, from a dict. There is no traversal to get wrong.

What it does NOT do is hold any state of its own. Every answer is read off
disk through read_agent at the moment it is asked for, the same as collect, so
the browser cannot disagree with the terminal about what is happening.
"""

import binascii
import json
import os
import socket
import sys
import threading
import time

try:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
except ImportError:                                  # pragma: no cover - 3.6
    from http.server import BaseHTTPRequestHandler, HTTPServer as ThreadingHTTPServer
try:
    from urllib.parse import urlparse, parse_qs
except ImportError:                                  # pragma: no cover
    from urlparse import urlparse, parse_qs

HERE = os.path.dirname(os.path.abspath(__file__))
WEB = os.path.join(os.path.dirname(HERE), "web")
MAX_BODY = 1 * 1024 * 1024
TOKEN_HEADER = "X-Field-Agent-Token"

FILES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/app.css": ("app.css", "text/css; charset=utf-8"),
    "/app.js": ("app.js", "application/javascript; charset=utf-8"),
}


def new_token():
    return binascii.hexlify(os.urandom(24)).decode("ascii")


class Service(object):
    """Everything the page can ask for, with no HTTP in it.

    Separated so the suite can call the whole API without a socket, and so the
    handler below has nothing in it but the request-shaped worries.
    """

    def __init__(self, fa, token):
        self.fa = fa
        self.token = token
        self.started = time.time()

    def state(self, run_id=None):
        try:
            runs = sorted(n for n in os.listdir(self.fa.RUNS)
                          if self.fa.runner.RUN_ID_RE.match(n))
        except OSError:
            runs = []
        runs = list(reversed(runs))[:50]
        if not run_id:
            try:
                run_id = self.fa.latest_run()
            except Exception:
                run_id = None
        out = {"run_id": run_id, "runs": runs, "agents": [], "counts": {},
               "done": True, "home": self.fa.HOME, "version": self.fa.SERVER_VERSION}
        if not run_id:
            return out
        # Reading the run drains its queue, exactly as collect does. The page
        # says so on screen; see the note in the ui module about why a screen
        # that quietly starts agents would be the worst kind of surprise.
        res = self.fa.tool_collect({"run_id": run_id})["structuredContent"]
        out.update({"run_id": res["run_id"], "agents": res["agents"],
                    "counts": res["counts"], "done": res["done"]})
        return out

    def setup(self):
        return self.fa.tool_check_setup({})["structuredContent"]

    def send(self, body):
        jobs = body.get("jobs")
        if not isinstance(jobs, list) or not jobs:
            raise ValueError("give at least one job")
        call = {"jobs": jobs}
        for key in ("max_parallel", "model", "dry_run"):
            if body.get(key) not in (None, ""):
                call[key] = body[key]
        return self.fa.tool_dispatch(call)["structuredContent"]

    def followup(self, body):
        call = {"name": body.get("name"), "prompt": body.get("prompt")}
        for key in ("run_id", "model", "dry_run"):
            if body.get(key) not in (None, ""):
                call[key] = body[key]
        return self.fa.tool_follow_up(call)["structuredContent"]

    def stop(self, body):
        run_id = body.get("run_id") or self.fa.latest_run()
        run = self.fa.load_run(run_id)
        name = body.get("name")
        if name and name not in run["names"]:
            raise ValueError("run %s has no agent called %r" % (run_id, name))
        stopped, left = [], []
        for a in self.fa.agents_of(run):
            if name and a["name"] != name:
                continue
            if a["state"] in ("running", "starting") and a.get("pid"):
                if self.fa.runner.stop(a["pid"]):
                    stopped.append(a["name"])
                else:
                    left.append({"name": a["name"], "why": "could not signal pid %s" % a["pid"]})
            elif name:
                left.append({"name": a["name"], "why": a["state"]})
        self.fa.runner.reap()
        return {"run_id": run_id, "stopped": stopped, "left": left}

    def report(self, run_id, name):
        run = self.fa.load_run(run_id or self.fa.latest_run())
        job_dir = self.fa.job_dir_of(run, name)
        if job_dir is None:
            raise ValueError("no agent called %r in that run" % name)
        try:
            with open(os.path.join(job_dir, "final.txt"), "rb") as fh:
                return fh.read()
        except OSError:
            raise ValueError("%s has written no report yet" % name)


def make_handler(service, origin):
    class Handler(BaseHTTPRequestHandler):
        server_version = "field-agent"
        sys_version = ""
        protocol_version = "HTTP/1.1"

        # -- plumbing

        def log_message(self, fmt, *args):
            # stderr, and only the line, because stdout is where the URL went.
            sys.stderr.write("[field-agent web] %s\n" % (fmt % args))

        def send_json(self, obj, status=200):
            raw = json.dumps(obj).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            # No CORS header, ever: that is what keeps another site's script
            # from reading an answer even if it manages to make the request.
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(raw)

        def fail(self, status, msg):
            self.send_json({"error": msg}, status)

        def authorised(self):
            if self.headers.get(TOKEN_HEADER) != service.token:
                return False
            sent = self.headers.get("Origin")
            if sent and sent != origin:
                return False
            return True

        def body(self):
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                raise ValueError("no Content-Length")
            if length > MAX_BODY:
                raise ValueError("that body is too big")
            raw = self.rfile.read(length) if length else b"{}"
            try:
                data = json.loads(raw.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                raise ValueError("the body is not JSON")
            if not isinstance(data, dict):
                raise ValueError("the body must be a JSON object")
            return data

        # -- routes

        def do_GET(self):
            url = urlparse(self.path)
            if url.path in FILES:
                return self.serve_file(url.path)
            if not url.path.startswith("/api/"):
                return self.fail(404, "no such page")
            if not self.authorised():
                return self.fail(403, "this needs the token the server printed")
            query = parse_qs(url.query)
            run_id = (query.get("run") or [None])[0]
            try:
                if url.path == "/api/state":
                    return self.send_json(service.state(run_id))
                if url.path == "/api/setup":
                    return self.send_json(service.setup())
                if url.path == "/api/report":
                    name = (query.get("name") or [""])[0]
                    raw = service.report(run_id, name)
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(raw)))
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.end_headers()
                    return self.wfile.write(raw)
            except Exception as exc:
                return self.fail(400, str(exc) or exc.__class__.__name__)
            return self.fail(404, "no such endpoint")

        def do_POST(self):
            url = urlparse(self.path)
            if not self.authorised():
                return self.fail(403, "this needs the token the server printed")
            try:
                data = self.body()
            except ValueError as exc:
                return self.fail(400, str(exc))
            try:
                if url.path == "/api/send":
                    return self.send_json(service.send(data))
                if url.path == "/api/followup":
                    return self.send_json(service.followup(data))
                if url.path == "/api/stop":
                    return self.send_json(service.stop(data))
            except Exception as exc:
                return self.fail(400, str(exc) or exc.__class__.__name__)
            return self.fail(404, "no such endpoint")

        def do_OPTIONS(self):
            # Answering a preflight is how a cross-site POST with a custom
            # header gets permission. It does not get permission.
            self.fail(403, "no")

        def serve_file(self, path):
            name, ctype = FILES[path]
            try:
                with open(os.path.join(WEB, name), "rb") as fh:
                    raw = fh.read()
            except OSError:
                return self.fail(500, "the page is missing from the install: %s" % name)
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            # The page loads nothing from anywhere else and never will.
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; style-src 'self'; script-src 'self'; "
                             "connect-src 'self'; img-src 'self' data:; "
                             "base-uri 'none'; form-action 'none'")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            self.wfile.write(raw)

    return Handler


def build(fa, port=0, token=None):
    """The server, bound and ready, without serving yet.

    Returns (httpd, url, token). port 0 asks the kernel for a free one, which
    is what the suite uses and what makes a second server possible at all.
    """
    token = token or new_token()
    service = Service(fa, token)
    host = "127.0.0.1"
    probe = ThreadingHTTPServer((host, port), BaseHTTPRequestHandler)
    bound = probe.server_address[1]
    probe.server_close()
    origin = "http://%s:%d" % (host, bound)
    httpd = ThreadingHTTPServer((host, bound), make_handler(service, origin))
    httpd.daemon_threads = True
    return httpd, "%s/?t=%s" % (origin, token), token


def serve(fa, port=8787, open_browser=False):
    try:
        httpd, url, _token = build(fa, port)
    except socket.error as exc:
        sys.stderr.write("field-agent: cannot listen on 127.0.0.1:%d (%s)\n" % (port, exc))
        return 1
    print("field-agent web on %s" % url)
    print("  127.0.0.1 only, and every call needs the token in that link.")
    print("  Opening the page drains the run's queue, exactly as collect does.")
    print("  Ctrl-C to stop serving. The agents keep running either way.")
    # Flushed, because the URL carries the token and is the one thing needed
    # immediately: redirected to a file or a pipe, stdout is block-buffered
    # and the link would not appear until the server exited.
    sys.stdout.flush()
    if open_browser:
        import webbrowser
        threading.Timer(0.3, webbrowser.open, (url,)).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("")
    finally:
        httpd.shutdown()
        httpd.server_close()
    return 0
