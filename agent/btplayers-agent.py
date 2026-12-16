#!/usr/bin/env python3
"""
btplayers-agent - remote Bluetooth player host for the LMS "Bluetooth Players" plugin.

Runs on a small Linux box (e.g. ODROID XU4) next to the speakers. The LMS plugin
talks to it over HTTP to scan/pair/connect devices and tells it which squeezelite
players to run; the agent keeps those players running (also across LMS restarts).

Python 3 standard library only.
"""
import hmac
import json
import os
import platform
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

VERSION = "1.1.0"
BASE = os.path.dirname(os.path.abspath(__file__))
CONF = os.environ.get("BTPLAYERS_CONF", "/etc/btplayers-agent.json")
STATE = os.environ.get("BTPLAYERS_STATE", "/var/lib/btplayers/players.json")
LOGDIR = os.environ.get("BTPLAYERS_LOGDIR", "/var/log/btplayers")
HELPER = os.environ.get("BTPLAYERS_HELPER", os.path.join(BASE, "bt-helper.sh"))
SQUEEZELITE = os.environ.get("BTPLAYERS_SQUEEZELITE", os.path.join(BASE, "squeezelite"))

# helper actions the plugin may run, with time limits (seconds)
ACTIONS = {"status": 20, "scan": 90, "pair": 90, "connect": 30, "disconnect": 20, "remove": 20, "power": 15}
SAFE_ARG = re.compile(r"^[0-9A-Za-z:._-]{1,64}$")
MAC = re.compile(r"^([0-9A-F]{2}:){5}[0-9A-F]{2}$")


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def load_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


class Supervisor:
    """Keeps one squeezelite per desired player id running with the desired arguments."""

    def __init__(self):
        self.lock = threading.Lock()
        self.desired = load_json(STATE, {})
        self.procs = {}  # id -> dict(proc, args, started, failures, next, restarts)
        os.makedirs(LOGDIR, exist_ok=True)

    @staticmethod
    def logfile(pid):
        return os.path.join(LOGDIR, "btplayer-%s.log" % pid.replace(":", "").lower())

    def clean_args(self, pid, args):
        if not isinstance(args, list) or not all(isinstance(a, str) for a in args):
            raise ValueError("arguments must be a list of strings")
        out, skip = [], False
        for a in args:
            if skip:
                skip = False
                continue
            if a == "-f":  # the agent decides where logs go
                skip = True
                continue
            out.append(a)
        return out + ["-f", self.logfile(pid)]

    def set(self, players):
        if not isinstance(players, dict):
            raise ValueError("players must be an object")
        desired = {}
        for pid, args in players.items():
            if not MAC.match(pid):
                raise ValueError("bad player id %r" % pid)
            desired[pid] = self.clean_args(pid, args)
        with self.lock:
            if desired != self.desired:
                self.desired = desired
                try:
                    os.makedirs(os.path.dirname(STATE), exist_ok=True)
                    with open(STATE + ".tmp", "w") as f:
                        json.dump(desired, f)
                    os.replace(STATE + ".tmp", STATE)
                except OSError as e:
                    log("cannot save state: %s" % e)
        self.tick()

    def _stop(self, pid):
        p = self.procs.pop(pid, None)
        if p and p["proc"] and p["proc"].poll() is None:
            log("stopping player %s" % pid)
            p["proc"].terminate()
            try:
                p["proc"].wait(3)
            except subprocess.TimeoutExpired:
                p["proc"].kill()

    def tick(self):
        now = time.time()
        with self.lock:
            for pid in list(self.procs):
                p = self.procs[pid]
                if pid not in self.desired or p["args"] != self.desired[pid]:
                    self._stop(pid)
            for pid, args in self.desired.items():
                p = self.procs.get(pid)
                if p and p["proc"] and p["proc"].poll() is None:
                    continue
                if p and p["proc"]:  # it exited
                    ran = now - p["started"]
                    p["failures"] = p["failures"] + 1 if ran < 15 else 0
                    p["next"] = now + (60 if p["failures"] > 2 else 3)
                    p["proc"] = None
                    log("player %s exited after %ds (code %s)" % (pid, ran, p.get("code")))
                if p and now < p["next"]:
                    continue
                log("starting player %s: %s" % (pid, " ".join(args)))
                try:
                    proc = subprocess.Popen([SQUEEZELITE] + args, stdin=subprocess.DEVNULL,
                                            stdout=subprocess.DEVNULL, stderr=open(self.logfile(pid), "ab"),
                                            start_new_session=True)
                except OSError as e:
                    log("cannot start squeezelite: %s" % e)
                    proc = None
                p = self.procs.setdefault(pid, {"failures": 0, "next": 0, "restarts": -1})
                p.update(proc=proc, args=args, started=now)
                p["restarts"] += 1

    def status(self):
        now = time.time()
        with self.lock:
            out = {}
            for pid in self.desired:
                p = self.procs.get(pid) or {}
                proc = p.get("proc")
                running = bool(proc and proc.poll() is None)
                out[pid] = {"running": running, "pid": proc.pid if running else None,
                            "uptime": int(now - p["started"]) if running else 0,
                            "restarts": max(p.get("restarts", 0), 0)}
            return out

    def stop_all(self):
        with self.lock:
            for pid in list(self.procs):
                self._stop(pid)

    def loop(self):
        while True:
            try:
                self.tick()
            except Exception as e:  # keep supervising whatever happens
                log("supervisor: %s" % e)
            time.sleep(2)


def tail(path, lines):
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - 64 * 1024))
            data = f.read().decode("utf-8", "replace").splitlines()
        return "\n".join(data[-lines:])
    except OSError:
        return ""


def squeezelite_version():
    try:
        out = subprocess.run([SQUEEZELITE, "-?"], capture_output=True, text=True, timeout=10).stdout
        m = re.search(r"Squeezelite\s+([\w.-]+)", out)
        opts = re.search(r"Build options:\s*(.*)", out)
        return "%s (%s)" % (m.group(1), opts.group(1).strip() if opts else "") if m else "not working"
    except (OSError, subprocess.TimeoutExpired) as e:
        return "not working: %s" % e


class Handler(BaseHTTPRequestHandler):
    server_version = "btplayers-agent/" + VERSION

    def log_message(self, fmt, *args):  # quiet: only errors are logged
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _auth(self):
        token = self.server.config.get("token", "")
        given = self.headers.get("X-BTPlayers-Token", "")
        if not token or not hmac.compare_digest(token.encode(), given.encode()):
            self._send(401, {"error": "bad token"})
            return False
        return True

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 256 * 1024:
            raise ValueError("request too large")
        return json.loads(self.rfile.read(n) or b"{}")

    def _common(self):
        return {"client_ip": self.client_address[0], "agent": VERSION}

    def do_GET(self):
        if not self._auth():
            return
        url = urlparse(self.path)
        if url.path == "/info":
            self._send(200, dict(self._common(), hostname=socket.gethostname(), arch=platform.machine(),
                                 squeezelite=squeezelite_version()))
        elif url.path == "/players":
            self._send(200, dict(self._common(), players=self.server.sup.status()))
        elif url.path == "/log":
            q = parse_qs(url.query)
            pid = (q.get("id") or [""])[0].upper()
            if not MAC.match(pid):
                return self._send(400, {"error": "bad id"})
            lines = min(int((q.get("lines") or ["60"])[0]), 500)
            self._send(200, dict(self._common(), log=tail(Supervisor.logfile(pid), lines)))
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._auth():
            return
        try:
            body = self._body()
            if self.path == "/helper":
                args = body.get("args") or []
                if not args or args[0] not in ACTIONS or not all(isinstance(a, str) and SAFE_ARG.match(a) for a in args):
                    return self._send(400, {"error": "action not allowed"})
                try:
                    r = subprocess.run([HELPER] + args, capture_output=True, text=True, timeout=ACTIONS[args[0]])
                    out, rc = r.stdout + r.stderr, r.returncode
                except subprocess.TimeoutExpired as e:
                    out, rc = (e.stdout or b"").decode("utf-8", "replace") if isinstance(e.stdout, bytes) else (e.stdout or ""), -1
                    out += "\n(timed out)"
                self._send(200, dict(self._common(), output=out, rc=rc))
            elif self.path == "/players":
                self.server.sup.set(body.get("players") or {})
                self._send(200, dict(self._common(), players=self.server.sup.status()))
            else:
                self._send(404, {"error": "not found"})
        except ValueError as e:
            self._send(400, {"error": str(e)})


def main():
    config = load_json(CONF, None)
    if not config or not config.get("token"):
        sys.exit("missing %s with a token (run install-agent.sh)" % CONF)
    for f in (HELPER, SQUEEZELITE):
        if not os.access(f, os.X_OK):
            sys.exit("%s is missing or not executable" % f)

    sup = Supervisor()
    server = ThreadingHTTPServer((config.get("bind", "0.0.0.0"), int(config.get("port", 9876))), Handler)
    server.daemon_threads = True
    server.config = config
    server.sup = sup

    def shutdown(*_):
        log("shutting down")
        sup.stop_all()
        os._exit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    threading.Thread(target=sup.loop, daemon=True).start()
    log("btplayers-agent %s listening on %s:%s, squeezelite %s" % (VERSION, config.get("bind", "0.0.0.0"),
                                                                     config.get("port", 9876), squeezelite_version()))
    server.serve_forever()


if __name__ == "__main__":
    main()
