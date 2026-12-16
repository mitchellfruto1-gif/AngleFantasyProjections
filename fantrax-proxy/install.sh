#!/usr/bin/env bash
# Sets up Angle's Fantrax pass-through on this server (Ubuntu). Run it with:   sudo bash install.sh
# Safe to run again: it keeps the saved key and shared secret, and only asks for the key when none is saved yet.
# What it does is printed step by step. See README.md in this folder for the whole picture.
set -euo pipefail
HOST="${1:-fx.anglefantasybbprojections.com}"
HERE="$(cd "$(dirname "$0")" && pwd)"
SETTINGS=/etc/angle-fx/settings.env
STATIC_IP=3.147.156.205
[ "$(id -u)" = 0 ] || { echo "Please run this with sudo:  sudo bash install.sh"; exit 1; }
[ -f "$HERE/angle_fx.py" ] || { echo "angle_fx.py has to be in the same folder as install.sh"; exit 1; }
case "$HOST" in *[!a-z0-9.-]*|"") echo "That hostname doesn't look right: $HOST"; exit 1;; esac
say() { printf '\n== %s\n' "$*"; }

say "1/8 Checking which address this server uses to reach the internet"
IP4="$(curl -4 -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)"
echo "Outgoing IPv4 address: ${IP4:-unknown}   (your Fantrax key is registered for $STATIC_IP)"
[ "$IP4" = "$STATIC_IP" ] || echo "WARNING: these don't match, so Fantrax will refuse the key. Check that the static IP is attached to this server in Lightsail."

say "2/8 Adding 1 GB of swap (spare memory so installs don't run out on a 512 MB server)"
if swapon --show | grep -q .; then echo "Swap is already on."; else
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "Swap added."
fi

say "3/8 Installing Python and Caddy (Caddy handles HTTPS and gets the certificate by itself)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3 curl openssl >/dev/null
if ! command -v caddy >/dev/null; then
  if ! apt-get install -y -qq caddy >/dev/null 2>&1; then
    # older Ubuntu: Caddy's own package source (its official install steps)
    apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https gnupg >/dev/null
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -qq && apt-get install -y -qq caddy >/dev/null
  fi
fi
echo "Caddy $(caddy version | cut -d' ' -f1), $(python3 --version)"

say "4/8 Creating the service's own account and installing the program"
id anglefx >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin anglefx
install -d -m 755 -o root -g root /opt/angle-fx
install -m 644 -o root -g root "$HERE/angle_fx.py" /opt/angle-fx/angle_fx.py
install -d -m 750 -o root -g anglefx /etc/angle-fx

say "5/8 Settings file ($SETTINGS)"
if [ -f "$SETTINGS" ]; then echo "Keeping the saved settings."; else
  ( umask 077; printf '%s\n' \
    "# Angle Fantrax pass-through settings. Only the angle-fx service can read this file (and admins with sudo)." \
    "# Change the key:  sudo angle-fx-setkey     Show the shared secret:  sudo angle-fx-secret" \
    "FANTRAX_API_KEY=PASTE_KEY_HERE" \
    "SHARED_SECRET=$(openssl rand -hex 32)" > "$SETTINGS" )
  echo "Created, with a new random shared secret."
fi
chown anglefx:anglefx "$SETTINGS"; chmod 400 "$SETTINGS"

# helper commands: angle-fx-setkey, angle-fx-secret, angle-fx-test
cat > /usr/local/sbin/angle-fx-setkey <<'EOS'
#!/usr/bin/env bash
# Saves the Fantrax API key in /etc/angle-fx/settings.env (asks for it; nothing shows on screen) and restarts the service.
set -euo pipefail
[ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
S=/etc/angle-fx/settings.env
printf 'Paste the Fantrax API key, then press Enter (nothing shows while you paste): '
IFS= read -rs KEY </dev/tty; echo
KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"
[ "${#KEY}" -ge 8 ] || { echo "That looks too short, so nothing was changed. Run sudo angle-fx-setkey to try again."; exit 1; }
case "$KEY" in *[\"\'\\]*) echo "The key has a quote or backslash in it, which isn't expected. Nothing was changed."; exit 1;; esac
KEY="$KEY" python3 - "$S" <<'PY'
import os, sys
p, k = sys.argv[1], os.environ["KEY"]
lines = open(p, encoding="utf-8").read().splitlines()
out = ["FANTRAX_API_KEY=" + k if l.startswith("FANTRAX_API_KEY=") else l for l in lines]
if not any(l.startswith("FANTRAX_API_KEY=") for l in lines): out.append("FANTRAX_API_KEY=" + k)
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
chown anglefx:anglefx "$S"; chmod 400 "$S"
echo "Key saved (${#KEY} characters, ending in ...${KEY: -4})."
systemctl is-enabled --quiet angle-fx 2>/dev/null && systemctl restart angle-fx && echo "Service restarted with the new key." || true
EOS
cat > /usr/local/sbin/angle-fx-secret <<'EOS'
#!/usr/bin/env bash
# Prints the shared secret, to copy into Cloudflare as the Worker secret FANTRAX_PROXY_SECRET.
[ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
grep '^SHARED_SECRET=' /etc/angle-fx/settings.env | cut -d= -f2-
EOS
cat > /usr/local/sbin/angle-fx-test <<'EOS'
#!/usr/bin/env bash
# Checks the pass-through end to end, over the internet through HTTPS:  sudo angle-fx-test FANTRAX_LEAGUE_ID
[ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
SEC="$(grep '^SHARED_SECRET=' /etc/angle-fx/settings.env | cut -d= -f2-)" HOST="__HOST__" LID="${1:-}" python3 - <<'PY'
import json, os, urllib.request, urllib.error
H, S, L = os.environ["HOST"], os.environ["SEC"], os.environ["LID"]
ok_all = True
def get(path, secret=True):
    req = urllib.request.Request(f"https://{H}{path}", headers={"User-Agent": "angle-fx-test", **({"X-Angle-Secret": S} if secret else {})})
    try:
        with urllib.request.urlopen(req, timeout=40) as r: return r.status, r.read()
    except urllib.error.HTTPError as e: return e.code, e.read()
    except Exception as e: return 0, str(e).encode()
def check(label, good, detail=""):
    global ok_all
    ok_all &= good
    print(("PASS  " if good else "FAIL  ") + label + (f"  ({detail})" if detail else ""))
s, b = get("/health"); check("HTTPS works and the service answers", s == 200, f"status {s}" if s != 200 else "")
s, b = get("/health"); check("The service has a Fantrax key saved", s == 200 and json.loads(b or b"{}").get("key") is True)
s, _ = get("/fxea/general/getPlayerIds?sport=NBA", secret=False); check("Requests without the shared secret are refused", s == 403, f"status {s}")
s, _ = get("/fxea/general/getLeagues?userSecretId=abcd1234"); check("Fantrax calls Angle doesn't use are refused", s == 404, f"status {s}")
s, _ = get("/somewhere-else"); check("Anything that isn't Fantrax's feed is refused", s == 404, f"status {s}")
def fx(path):
    s, b = get(path)
    try: j = json.loads(b)
    except Exception: return s, None, (b[:200].decode(errors="replace") or "no answer")
    err = j.get("error") if isinstance(j, dict) else None
    return s, j, (err.get("message") if isinstance(err, dict) else err) if err else ""
s, j, err = fx("/fxea/general/getPlayerIds?sport=NBA")
check("Fantrax accepts the key (NBA player list)", s == 200 and not err and isinstance(j, dict) and len(j) > 300, err or f"{len(j or {})} players")
if L:
    s, j, err = fx(f"/fxea/general/getLeagueInfo?leagueId={L}&excludePlayerInfo=true")
    check(f"League {L}: league info", s == 200 and not err and bool((j or {}).get("teamInfo")), err or f"{j.get('leagueName', '?')}, {len(j.get('teamInfo') or {})} teams")
    s, j, err = fx(f"/fxea/general/getTeamRosters?leagueId={L}")
    check(f"League {L}: rosters", s == 200 and not err and bool((j or {}).get("rosters")), err or f"{len((j or {}).get('rosters') or {})} rosters")
else:
    print("(Add a Fantrax league ID to also test a real league:  sudo angle-fx-test LEAGUE_ID)")
print("\nAll checks passed." if ok_all else "\nSome checks failed. Send the FAIL lines to Claude.")
PY
EOS
sed -i "s/__HOST__/$HOST/" /usr/local/sbin/angle-fx-test
chmod 750 /usr/local/sbin/angle-fx-setkey /usr/local/sbin/angle-fx-secret /usr/local/sbin/angle-fx-test

if grep -q '^FANTRAX_API_KEY=PASTE_KEY_HERE' "$SETTINGS"; then
  echo; echo "Now paste your Fantrax API key. It goes straight into the settings file and never shows on screen."
  /usr/local/sbin/angle-fx-setkey
fi

say "6/8 Making it a service that starts on its own (also after a reboot) and restarts if it stops"
cat > /etc/systemd/system/angle-fx.service <<'EOS'
[Unit]
Description=Angle Fantrax pass-through
After=network-online.target
Wants=network-online.target

[Service]
User=anglefx
Group=anglefx
ExecStart=/usr/bin/python3 /opt/angle-fx/angle_fx.py
Restart=always
RestartSec=3
# keep it small on a 512 MB server, and locked down
MemoryMax=96M
TasksMax=64
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
ReadOnlyPaths=/etc/angle-fx

[Install]
WantedBy=multi-user.target
EOS
systemctl daemon-reload
systemctl enable --quiet angle-fx
systemctl restart angle-fx

say "7/8 HTTPS for $HOST (Caddy)"
[ -f /etc/caddy/Caddyfile ] && [ ! -f /etc/caddy/Caddyfile.before-angle ] && cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.before-angle
cat > /etc/caddy/Caddyfile <<EOS
# Angle Fantrax pass-through. Only port 443 (HTTPS) is used; the certificate is fetched and renewed by Caddy over 443.
{
	auto_https disable_redirects
}

$HOST {
	tls {
		issuer acme {
			disable_http_challenge
		}
	}
	@feed path /fxea/general/* /health
	handle @feed {
		reverse_proxy 127.0.0.1:8787
	}
	handle {
		respond "not found" 404
	}
}
EOS
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 || { echo "Caddy didn't accept its settings:"; caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile; exit 1; }
systemctl enable --quiet caddy
systemctl restart caddy

say "8/8 Checking"
sleep 2
systemctl is-active --quiet angle-fx && echo "PASS  angle-fx service is running" || { echo "FAIL  angle-fx isn't running. Its last messages:"; journalctl -u angle-fx -n 15 --no-pager; }
systemctl is-active --quiet caddy && echo "PASS  Caddy is running" || { echo "FAIL  Caddy isn't running. Its last messages:"; journalctl -u caddy -n 15 --no-pager; }
curl -fsS --max-time 5 http://127.0.0.1:8787/health >/dev/null && echo "PASS  the service answers on this server" || echo "FAIL  the service doesn't answer on this server"
echo "Memory: $(free -m | awk '/Mem:/ {print $3 " MB used of " $2 " MB"}')"
echo
echo "Done. Next: sudo angle-fx-test YOUR_LEAGUE_ID   (the HTTPS certificate can take a minute the first time)"
