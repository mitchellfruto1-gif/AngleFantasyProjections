# Fantrax pass-through (angle-fx)

Fantrax's league feed (`https://www.fantrax.com/fxea/general/...`) started requiring an API key between Dec 12 and 15, 2026.
Angle's key works for any league, but only from the server address registered with Fantrax: **3.147.156.205**, the
static IP of the AWS Lightsail server `angle-fantrax-proxy`. Cloudflare Workers have no fixed address, so:

```
visitor's browser --> Angle's Worker (/api/fantrax/fx/...) --> https://fx.anglefantasybbprojections.com (this program, on Lightsail) --> Fantrax
                      checks the Patreon login              checks the shared secret, adds apiKey, IPv4 only
```

This folder is not part of the website (`.assetsignore` lists it). **No key or secret is in this repo.**

## Files

- `angle_fx.py`: the pass-through. Python standard library only. It listens on 127.0.0.1:8787, behind Caddy.
  - It answers only `GET /fxea/general/<call>` for the calls Angle uses: getPlayerIds, getLeagueInfo, getTeamRosters, getStandings, getDraftPicks, getMatchupScores and getLeagueSeasons.
  - It accepts only these parameters: sport, leagueId, period and excludePlayerInfo.
  - Every request must carry the `X-Angle-Secret` header.
  - It forwards to Fantrax over IPv4. Fantrax also has IPv6 addresses, and the key isn't registered for this server's IPv6 address.
- `install.sh`: sets up the server. Run it with `sudo bash install.sh`, and run it again to update `angle_fx.py`. It sets up:
  - 1 GB of swap.
  - Caddy, for HTTPS. It uses port 443 only, and the certificate comes through TLS-ALPN, so port 80 stays closed.
  - The `anglefx` system user.
  - The settings file `/etc/angle-fx/settings.env`, mode 400, owned by `anglefx`.
  - The systemd service `angle-fx`. It starts at boot, restarts on failure, and is capped at 96 MB of memory.
  - Three helper commands, listed below.

## Commands on the server

| Command | What it does |
|---|---|
| `sudo angle-fx-setkey` | Asks for the Fantrax key without showing it, saves it in the settings file, then restarts the service |
| `sudo angle-fx-secret` | Prints the shared secret, which goes into Cloudflare as `FANTRAX_PROXY_SECRET` |
| `sudo angle-fx-test LEAGUE_ID` | Checks over HTTPS that the secret is required, that other calls are refused, that Fantrax accepts the key, and that a real league loads |
| `systemctl status angle-fx` / `journalctl -u angle-fx -n 50` | Shows whether the service is running and its recent log. The log has one line per request and never includes the key. |

## Worker settings (Cloudflare → Workers → anglefantasyprojections → Settings → Variables and Secrets)

| Name | Type | Value |
|---|---|---|
| `FANTRAX_PROXY` | text | `off` (the default when not set), `test` or `on` |
| `FANTRAX_PROXY_URL` | text | `https://fx.anglefantasybbprojections.com` |
| `FANTRAX_PROXY_SECRET` | secret | the output of `sudo angle-fx-secret` on the server |

What each setting does:
- **`off`:** the page calls Fantrax directly, the same as before.
- **`test`:** only pages opened with `?beta=league,fxproxy` use the pass-through.
- **`on`:** every logged-in member's Fantrax imports go through the pass-through.

`/api/patreon/status` shows the setting and `FANTRAX_PROXY_works`. That's true when the server answers with the right secret and has a key saved.

## DNS (Cloudflare)

`fx.anglefantasybbprojections.com` is an **A** record pointing to `3.147.156.205`, set to **DNS only** (grey cloud).
- **Why DNS only:** if it were proxied (orange cloud), the site's own Worker routes could catch the requests.
- **Why there's no AAAA record:** the Worker only needs IPv4.

## Lightsail firewall

Only two ports need to be open:
- **IPv4:** TCP 443 (HTTPS) from anywhere, and TCP 22 (SSH) for the browser Connect button.
- **IPv6:** nothing needs to be open, apart from 22 if you want it.

Port 80 isn't needed.
