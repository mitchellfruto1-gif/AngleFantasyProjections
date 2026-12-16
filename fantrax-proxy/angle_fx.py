#!/usr/bin/env python3
"""Angle's Fantrax pass-through (2026-12-15).

Fantrax's league feed (fxea) now needs Angle's API key, and the key only works from this server's fixed IPv4 address
(3.147.156.205). Cloudflare Workers have no fixed address, so Angle's Worker sends its Fantrax requests here. This program:

  * answers only GET /fxea/general/<one of the calls Angle uses>, with only the parameters Angle sends, so it can't be
    used as an open proxy to anywhere else;
  * answers only requests that carry the shared secret in the X-Angle-Secret header (Angle's Worker has the same secret);
  * adds the apiKey parameter and a User-Agent (Fantrax requires both), forwards the request to www.fantrax.com over IPv4
    (the key isn't registered for this server's IPv6 address), and returns Fantrax's answer unchanged.

It uses only Python's standard library, listens on 127.0.0.1 only (Caddy in front of it handles HTTPS), and reads the key
and secret from /etc/angle-fx/settings.env, which only this service's user can read. Nothing is stored and the key is never
logged. GET /health answers {"ok": true} (plus "key": true/false when the secret is sent) for checks.
"""
import hmac
import http.client
import http.server
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.parse

SETTINGS = os.environ.get("ANGLE_FX_SETTINGS", "/etc/angle-fx/settings.env")


def load_settings(path):
    out = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip().strip('"').strip("'")
    return out


try:
    CFG = load_settings(SETTINGS)
except OSError as e:
    sys.exit(f"Can't read the settings file {SETTINGS}: {e.strerror}")

KEY = CFG.get("FANTRAX_API_KEY", "")
SECRET = CFG.get("SHARED_SECRET", "")
if not KEY or KEY.startswith("PASTE"):
    sys.exit("FANTRAX_API_KEY is missing from the settings file. Run: sudo angle-fx-setkey")
if len(SECRET) < 32:
    sys.exit("SHARED_SECRET in the settings file is missing or too short (it needs 32+ characters).")

# Where requests go. Only tests change these; the service always uses Fantrax over HTTPS.
UP_HOST = CFG.get("FANTRAX_HOST", "www.fantrax.com")
UP_PORT = int(CFG.get("FANTRAX_PORT", "443"))
UP_TLS = CFG.get("FANTRAX_TLS", "1") != "0"
LISTEN_PORT = int(CFG.get("LISTEN_PORT", "8787"))
UA = "AngleFantasyProjections/1.0 (+https://anglefantasybbprojections.com)"

# The Fantrax calls Angle makes (getPlayerIds, league info, rosters, standings, draft picks, matchup scores, league seasons)
# and the only parameters they take. Anything else is refused.
METHODS = {"getPlayerIds", "getLeagueInfo", "getTeamRosters", "getStandings", "getDraftPicks", "getMatchupScores", "getLeagueSeasons"}
PARAMS = {
    "sport": re.compile(r"(NBA|NCAAB)"),
    "leagueId": re.compile(r"[A-Za-z0-9]{4,32}"),
    "period": re.compile(r"\d{1,3}"),
    "excludePlayerInfo": re.compile(r"(true|false)"),
}
PATH = re.compile(r"/fxea/general/([A-Za-z]{3,40})")
MAX_BYTES = 40 * 1024 * 1024      # the NBA player list and a full league info are a few MB
SLOTS = threading.BoundedSemaphore(6)   # at most 6 Fantrax requests at once keeps memory small on a 512 MB server
UP_TIMEOUT = 25


class _V4:
    """Connect to Fantrax over IPv4 only: the key is registered for 3.147.156.205, and Fantrax also has IPv6 addresses."""
    def _v4_sock(self):
        addr = socket.getaddrinfo(self.host, self.port, socket.AF_INET, socket.SOCK_STREAM)[0][4]
        return socket.create_connection(addr, self.timeout)


class V4HTTPS(_V4, http.client.HTTPSConnection):
    def connect(self):
        self.sock = self._context.wrap_socket(self._v4_sock(), server_hostname=self.host)


class V4HTTP(_V4, http.client.HTTPConnection):
    def connect(self):
        self.sock = self._v4_sock()


def fantrax_get(path_qs):
    """GET from Fantrax. Returns (status, content_type, body). Follows one redirect if it stays on Fantrax's feed."""
    for _ in range(2):
        conn = (V4HTTPS if UP_TLS else V4HTTP)(UP_HOST, UP_PORT, timeout=UP_TIMEOUT)
        try:
            conn.request("GET", path_qs, headers={"User-Agent": UA, "Accept": "application/json", "Accept-Encoding": "identity"})
            r = conn.getresponse()
            if r.status in (301, 302, 303, 307, 308):
                loc = urllib.parse.urlsplit(r.getheader("Location") or "")
                if loc.netloc in ("", UP_HOST) and loc.path.startswith("/fxea/general/"):
                    path_qs = loc.path + ("?" + loc.query if loc.query else "")
                    continue
                return 502, "application/json", b'{"error":"Fantrax redirected somewhere unexpected"}'
            body = r.read(MAX_BYTES + 1)
            if len(body) > MAX_BYTES:
                return 502, "application/json", b'{"error":"Fantrax answer too large"}'
            return r.status, r.getheader("Content-Type") or "application/json", body
        finally:
            conn.close()
    return 502, "application/json", b'{"error":"too many redirects"}'


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "angle-fx"
    sys_version = ""
    timeout = 30                      # drop clients that stall
    protocol_version = "HTTP/1.1"

    def send(self, status, body, ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def secret_ok(self):
        got = self.headers.get("X-Angle-Secret", "")
        return hmac.compare_digest(got.encode(), SECRET.encode())

    def do_GET(self):
        t0 = time.monotonic()
        self._note = ""
        u = urllib.parse.urlsplit(self.path)
        if u.path == "/health":
            return self.send(200, {"ok": True, "key": bool(KEY)} if self.secret_ok() else {"ok": True})
        if not self.secret_ok():
            return self.send(403, {"error": "forbidden"})
        m = PATH.fullmatch(u.path)
        if not m or m.group(1) not in METHODS:
            return self.send(404, {"error": "not found"})
        try:
            pairs = urllib.parse.parse_qsl(u.query, keep_blank_values=True, strict_parsing=bool(u.query))
        except ValueError:
            return self.send(400, {"error": "bad query"})
        names = [k for k, _ in pairs]
        if len(names) != len(set(names)) or any(k not in PARAMS or not PARAMS[k].fullmatch(v) for k, v in pairs):
            return self.send(400, {"error": "bad parameters"})
        self._note = m.group(1) + " " + dict(pairs).get("leagueId", dict(pairs).get("sport", ""))
        qs = urllib.parse.urlencode(pairs + [("apiKey", KEY)])
        if not SLOTS.acquire(timeout=20):
            return self.send(503, {"error": "busy, try again"})
        try:
            status, ctype, body = fantrax_get(f"/fxea/general/{m.group(1)}?{qs}")
        except (OSError, http.client.HTTPException) as e:
            self._note += f" ({type(e).__name__})"
            return self.send(502, {"error": "Fantrax didn't answer"})
        finally:
            SLOTS.release()
        self._note += f" {int((time.monotonic() - t0) * 1000)}ms"
        return self.send(status, body, ctype)

    def do_HEAD(self):
        return self.send(405, {"error": "method not allowed"})

    do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_HEAD

    def log_message(self, fmt, *args):
        pass                          # the default log line is replaced by log_request below

    def log_request(self, code="-", size="-"):
        # one short line per request in the system journal; never the key, the secret or the full address
        print(f"{self.command} {getattr(self, '_note', '') or urllib.parse.urlsplit(self.path).path} -> {code}", flush=True)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 32


if __name__ == "__main__":
    srv = Server(("127.0.0.1", LISTEN_PORT), Handler)
    print(f"angle-fx listening on 127.0.0.1:{LISTEN_PORT}, forwarding to {UP_HOST}", flush=True)
    srv.serve_forever()
