/* Patreon login for anglefantasybbprojections.com.
   Everything that is a file in the repo is served as-is by Cloudflare; only paths that aren't files reach this script:
   /api/patreon/* (below) and the tab addresses (/points, /market, ...: TAB_PAGES).

   Settings (Cloudflare -> Workers -> anglefantasyprojections -> Settings -> Variables and Secrets):
     PATREON_CLIENT_SECRET  secret   from the Patreon client page (never in this repo)
     SESSION_SECRET         secret   any long random string; signs the 7-day login cookie
     ACCESS_CODE            secret   the site's access code, handed only to approved members
     ALLOWLIST              text     Patreon user IDs that always get in (owner, partners, comps), comma separated
     BETA_TESTERS           text     Patreon user IDs that get the beta features (My League) automatically on every device, comma separated; ALLOWLIST ids get them too
     FANTRAX_PROXY          text     off (or not set) / test / on: send Fantrax league imports through Angle's pass-through server (see "Fantrax pass-through" below)
     FANTRAX_PROXY_URL      text     the pass-through's address, https://fx.anglefantasybbprojections.com
     FANTRAX_PROXY_SECRET   secret   the shared secret from the pass-through server (sudo angle-fx-secret there; never in this repo)
   Who gets in: anyone on ALLOWLIST, or an active patron of this campaign entitled to MIN_CENTS or more ($3 All-Access).
   Saved settings: the D1 database bound as DB (wrangler.jsonc) keeps one row per member (their Patreon ID) with the
   settings the page syncs (saved leagues, custom scoring, watchlist, Matchup rosters). /api/patreon/session hands them
   back with the login; /api/patreon/prefs (PUT) saves them. */
import { yahooLoginUrl, yahooExchange, yahooLeagues, yahooLeague, yahooConnected, yahooDisconnect } from "./yahoo.js";
const CLIENT_ID = "il8brDLuyB0fmm67C1J1Y_sM59spTpUcsmVSi7GXjA5c0XX8hic9CMEE5NgnKyvZ";
const MIN_CENTS = 300;
/* Login length: the cookie lasts DAYS and is renewed by use (session() below), but never past MAX_DAYS after the Patreon
   login, so someone who stops paying loses access within MAX_DAYS even if they keep visiting. */
const DAYS = 30, MAX_DAYS = 90;
const SESSION = "angle_pt", STATE = "angle_pt_state";

/* Each tab has its own address. They aren't files, so they reach this script: it serves the same page (index.html) with
   that tab's title, description, official (canonical) address and link-preview text, so search engines and shared links
   see the right tab; the page opens that tab itself. A trailing slash (/market/) redirects to /market. */
const TAB_PAGES = {
  "/points": { title: "Points League Rankings 2026-27 · Angle Fantasy Basketball", desc: "Fantasy basketball points-league rankings for 2026-27 with Yahoo, ESPN, Sleeper or your own scoring, updated every week from real games." },
  "/market": { title: "Angle Market: Fantasy Basketball Player Prices · Angle Fantasy Basketball", desc: "Every NBA player priced like a stock by his fantasy value per game. Find buy-low and sell-high targets and keep a watchlist." },
  "/matchup": { title: "Fantasy Basketball Matchup Projector · Angle Fantasy Basketball", desc: "Project a head-to-head fantasy basketball week: both rosters, every category or fantasy points, from that week's games and injuries." },
  "/box-scores": { title: "Live Fantasy Basketball Box Scores · Angle Fantasy Basketball", desc: "Live NBA box scores with fantasy points for every player, updated every 30 seconds, plus play-by-play and past nights." },
  "/schedule": { title: "NBA Schedule for Fantasy Basketball 2026-27 · Angle Fantasy Basketball", desc: "Every NBA team's schedule by fantasy week: games in your fantasy playoffs, low-volume nights for streaming, and back-to-backs." },
  "/my-league": { title: "My League · Angle Fantasy Basketball", desc: "Import your Downtown, Fantrax, Sleeper or ESPN league: standings, matchups, trade ideas and a dynasty report, built on Angle's projections.", noindex: true }
};
async function tabPage(req, env, url) {
  const t = TAB_PAGES[url.pathname], home = await env.ASSETS.fetch(new Request(new URL("/", url), req));
  if (!home.ok) return home;
  const href = SITE + url.pathname, attr = (name, value) => ({ element: el => el.setAttribute(name, value) });
  const page = new HTMLRewriter()
    .on("title", { element: el => el.setInnerContent(t.title) })
    .on('meta[name="description"]', attr("content", t.desc))
    .on('link[rel="canonical"]', attr("href", href))
    .on('meta[property="og:url"]', attr("content", href))
    .on('meta[property="og:title"]', attr("content", t.title))
    .on('meta[name="twitter:title"]', attr("content", t.title))
    .on('meta[property="og:description"]', attr("content", t.desc))
    .on('meta[name="twitter:description"]', attr("content", t.desc))
    .on("head", { element: el => { if (t.noindex) el.append('<meta name="robots" content="noindex">', { html: true }); } })
    .transform(home);
  const headers = new Headers(page.headers); headers.set("content-type", "text/html; charset=utf-8");
  return new Response(page.body, { status: 200, headers });
}

export default {
  async fetch(req, env, ctx) {
    const url = new URL(req.url);
    if (url.pathname.startsWith("/api/fantrax/fx/")) { try { return await fantraxFeed(url, req, env, ctx); } catch (e) { console.log("fantrax feed error", e && e.stack || e); return json({ error: "Fantrax didn't answer" }, 502); } }
    if (url.pathname === "/api/fantrax/names") { try { return await fantraxNames(url, ctx); } catch (e) { console.log("fantrax names error", e && e.stack || e); return json({}, 502); } }
    if ((req.method === "GET" || req.method === "HEAD") && !url.pathname.startsWith("/api/")) {
      const bare = url.pathname.replace(/\/+$/, "");
      if (bare !== url.pathname && TAB_PAGES[bare]) return Response.redirect(SITE + bare + url.search, 301);
      if (TAB_PAGES[url.pathname]) return await tabPage(req, env, url);
    }
    if (url.pathname.startsWith("/api/yahoo/")) return await yahooRoute(url, req, env);
    if (!url.pathname.startsWith("/api/patreon/")) return env.ASSETS.fetch(req);
    try {
      switch (url.pathname) {
        case "/api/patreon/login": return login(url);
        case "/api/patreon/callback": return await callback(url, req, env);
        case "/api/patreon/session": return await session(req, env);
        case "/api/patreon/link/start": return await linkStart(env);
        case "/api/patreon/link/poll": return await linkPoll(url, env);
        case "/api/patreon/logout": return back(url, "/", [cookie(SESSION, "", 0)]);
        case "/api/patreon/status": return await status(env);
        case "/api/patreon/prefs": return await prefs(req, env);
      }
      return new Response("Not found", { status: 404 });
    } catch (e) {
      console.log("patreon login error", e && e.stack || e);
      return back(url, "/?patreon=error");
    }
  },
  // every 15 minutes (wrangler.jsonc "triggers"): start any GitHub job that's due now
  async scheduled(event, env, ctx) { ctx.waitUntil(runDueJobs(event.scheduledTime, env)); }
};

/* ---------- Starting the GitHub jobs on time (2026-11-17) ----------
   From Nov 11 GitHub's own schedule started these jobs 6-10 hours late (the 3 AM Pacific stats update ran around noon).
   Cloudflare's timer is on time, so at each job's time the Worker asks GitHub to run that workflow now: the same as
   pressing "Run workflow", which starts right away. GitHub's own schedule stays in the workflow files as a backup; the
   promo email workflows skip an automatic run when that email already went out (their "guard" job), so nothing is
   sent twice. Needs the Worker secret GH_DISPATCH_TOKEN: a fine-grained GitHub token for this repo only, with
   "Actions: Read and write". /api/patreon/status says whether it's set and works (never its value).
   Times are UTC, the same as the workflows' own cron lines. */
const GH_REPO = "mitchellfruto1-gif/AngleFantasyProjections";
const hm = t => String(t.getUTCHours()).padStart(2, "0") + ":" + String(t.getUTCMinutes()).padStart(2, "0");
const GH_JOBS = [
  ["weekly-ranks.yml", t => hm(t) === "11:00"],                                        // daily stats update, 3 AM Pacific
  ["promo-emails.yml", t => hm(t) === "13:30", { mode: "daily", auto: "true" }],         // daily promo email
  ["promo-emails.yml", t => hm(t) === "13:45" && t.getUTCDay() === 1, { mode: "weekly", auto: "true" }],   // Monday update email
  ["promo-ranks.yml", t => hm(t) === "14:15", { auto: "true" }],                         // real-rank promo cards
  ["roster-watch.yml", t => hm(t) === "15:30" || hm(t) === "01:30"],                   // roster and injury watch
  ["promo-night.yml", t => t.getUTCHours() >= 22 || t.getUTCHours() <= 8]];            // night top 10s: checks every 15 min, sends once
const dueJobs = ms => { const t = new Date(Math.round(ms / 9e5) * 9e5); return GH_JOBS.filter(j => j[1](t)); };   // to the nearest quarter hour
async function runDueJobs(ms, env) {
  const due = dueJobs(ms); if (!due.length) return;
  if (!env.GH_DISPATCH_TOKEN) return console.log("GH_DISPATCH_TOKEN isn't set, so these jobs were left to GitHub's schedule:", due.map(j => j[0]).join(", "));
  for (const [wf, , inputs] of due) {
    const body = { ref: "main" }; if (inputs) body.inputs = inputs;
    try { const r = await fetch(`https://api.github.com/repos/${GH_REPO}/actions/workflows/${wf}/dispatches`, { method: "POST", headers: ghHeaders(env), body: JSON.stringify(body) });
      console.log("started", wf, r.status === 204 ? "ok" : r.status + " " + (await r.text()).slice(0, 300)); }
    catch (e) { console.log("couldn't start", wf, e && e.message); }
  }
}
const ghHeaders = env => ({ Authorization: "Bearer " + env.GH_DISPATCH_TOKEN, Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "angle-site-worker", "Content-Type": "application/json" });

// always the real domain, even when the request was forwarded from the old Vercel host or came in on workers.dev
const SITE = "https://anglefantasybbprojections.com";
const redirectUri = () => SITE + "/api/patreon/callback";

function login(url) {
  const state = hex(crypto.getRandomValues(new Uint8Array(16)));
  const to = new URL("https://www.patreon.com/oauth2/authorize");
  to.search = new URLSearchParams({ response_type: "code", client_id: CLIENT_ID, redirect_uri: redirectUri(url), scope: "identity", state });
  const link = /^[0-9a-f]{32}$/.test(url.searchParams.get("link") || "") ? url.searchParams.get("link") : "";   // set when the app (home-screen icon) started this login
  return back(url, to.href, [cookie(STATE, state, 600, "/api/patreon/"), ...(link ? [cookie(LINK, link, 600, "/api/patreon/")] : [])]);
}

/* A home-screen app (iPhone "Add to Home Screen") keeps its own cookies, separate from Safari, and a login that happens in
   Safari never reaches it. So the app asks for a one-time link code (linkStart), opens the normal login with ?link=CODE in
   Safari, and polls (linkPoll). When that login finishes, the callback files the new session under the code, and the
   next poll hands it to the app, which sets it as its own cookie. The code is random, expires in 15 minutes and works once. */
const LINK = "angle_pt_link", LINK_MIN = 15;
async function linkReady(env) {
  if (!linkReady.done) { await env.DB.prepare("CREATE TABLE IF NOT EXISTS plink (code TEXT PRIMARY KEY, token TEXT, exp INTEGER NOT NULL)").run(); linkReady.done = true; }
  await env.DB.prepare("DELETE FROM plink WHERE exp < ?").bind(Date.now()).run();
}
async function linkStart(env) {
  if (!env.DB) return json({ ok: false, error: "not set up" }, 503);
  await linkReady(env);
  const code = hex(crypto.getRandomValues(new Uint8Array(16)));
  await env.DB.prepare("INSERT INTO plink (code, token, exp) VALUES (?, NULL, ?)").bind(code, Date.now() + LINK_MIN * 60000).run();
  return json({ ok: true, code, minutes: LINK_MIN });
}
async function linkPoll(url, env) {
  const code = url.searchParams.get("code") || "";
  if (!env.DB || !/^[0-9a-f]{32}$/.test(code)) return json({ ok: false, gone: true });
  await linkReady(env);
  const row = await env.DB.prepare("SELECT token FROM plink WHERE code = ?").bind(code).first();
  if (!row) return json({ ok: false, gone: true });
  if (!row.token) return json({ ok: true, pending: true });
  await env.DB.prepare("DELETE FROM plink WHERE code = ?").bind(code).run();
  const res = json({ ok: true, done: true });
  res.headers.append("Set-Cookie", cookie(SESSION, row.token, DAYS * 86400));
  return res;
}

async function callback(url, req, env) {
  const q = url.searchParams, jar = cookies(req);
  if (q.get("error")) return back(url, "/?patreon=cancel", [cookie(STATE, "", 0, "/api/patreon/")]);
  if (!q.get("code") || !q.get("state") || q.get("state") !== jar[STATE]) return back(url, "/?patreon=error");

  const tok = await fetch("https://www.patreon.com/api/oauth2/token", {
    method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "authorization_code", code: q.get("code"), client_id: CLIENT_ID, client_secret: env.PATREON_CLIENT_SECRET, redirect_uri: redirectUri(url) })
  }).then(r => r.json());
  if (!tok.access_token) throw new Error("token exchange failed: " + JSON.stringify(tok).slice(0, 200));

  // With only the identity scope, Patreon lists just this campaign's membership (if any)
  const me = await fetch("https://www.patreon.com/api/oauth2/v2/identity?" + new URLSearchParams({
    include: "memberships,memberships.currently_entitled_tiers",
    "fields[user]": "first_name,full_name",
    "fields[member]": "patron_status,currently_entitled_amount_cents",
    "fields[tier]": "title,amount_cents"
  }), { headers: { Authorization: "Bearer " + tok.access_token, "User-Agent": "AngleFantasyProjections" } }).then(r => r.json());
  if (!me.data || !me.data.id) throw new Error("identity failed: " + JSON.stringify(me).slice(0, 200));

  const uid = String(me.data.id), name = (me.data.attributes.first_name || me.data.attributes.full_name || "").slice(0, 40);
  const verdict = decide(uid, me, env);
  const clear = cookie(STATE, "", 0, "/api/patreon/");
  if (!verdict) return back(url, "/?" + new URLSearchParams({ patreon: "nope", pid: uid, pn: name }), [clear, cookie(SESSION, "", 0)]);
  const now = Math.floor(Date.now() / 1000), exp = now + DAYS * 86400;
  const token = await sign(env, { u: uid, n: name, k: verdict, i: now, e: exp });
  // started from the home-screen app: file the session under its link code (the app picks it up), and tell this browser to go back
  const lk = jar[LINK];
  if (/^[0-9a-f]{32}$/.test(lk || "") && env.DB) {
    await linkReady(env);
    const r = await env.DB.prepare("UPDATE plink SET token = ? WHERE code = ? AND token IS NULL").bind(token, lk).run();
    if (r.meta && r.meta.changes) return back(url, "/?patreon=linked", [clear, cookie(LINK, "", 0, "/api/patreon/"), cookie(SESSION, token, DAYS * 86400)]);
  }
  return back(url, "/?patreon=ok", [clear, cookie(SESSION, token, DAYS * 86400)]);
}

function decide(uid, me, env) {
  const allow = String(env.ALLOWLIST || "").split(/[\s,]+/).filter(Boolean);
  if (allow.includes(uid)) return "allow";
  const inc = me.included || [];
  const tiers = new Map(inc.filter(x => x.type === "tier").map(t => [t.id, t.attributes || {}]));
  for (const m of inc.filter(x => x.type === "member")) {
    const a = m.attributes || {};
    if (a.patron_status !== "active_patron") continue;
    const tierCents = ((m.relationships && m.relationships.currently_entitled_tiers && m.relationships.currently_entitled_tiers.data) || [])
      .map(t => (tiers.get(t.id) || {}).amount_cents || 0);
    if (Math.max(a.currently_entitled_amount_cents || 0, ...tierCents) >= MIN_CENTS) return "patron";
  }
  return null;
}

async function session(req, env) {
  const s = await verify(env, cookies(req)[SESSION]);
  if (!s) return json({ ok: false });
  const body = { ok: true, uid: s.u, name: s.n, kind: s.k, code: env.ACCESS_CODE, beta: betaFor(env, s.u) };
  // saved settings ride along with the login (null = none saved yet); left out if the database isn't set up or fails,
  // so a storage problem never blocks a login
  if (env.DB) try { body.prefs = await prefsGet(env, s.u); } catch (e) { console.log("prefs read failed", e && e.message); }
  const res = json(body);
  // sliding login: once half of the window is used, renew it (to DAYS from now, but never past MAX_DAYS after the Patreon login)
  const now = Math.floor(Date.now() / 1000), issued = s.i || s.e - 7 * 86400, cap = issued + MAX_DAYS * 86400, e = Math.min(now + DAYS * 86400, cap);
  if (s.e - now < DAYS * 43200 && e > s.e + 3600) res.headers.append("Set-Cookie", cookie(SESSION, await sign(env, { u: s.u, n: s.n, k: s.k, i: issued, e }), e - now));
  return res;
}

/* ---------- saved settings (D1) ---------- */
const PREFS_MAX = 65536;   // bytes per member; leagues, scoring, watchlist and rosters are a few KB
async function dbReady(env) {
  if (!dbReady.done) { await env.DB.prepare("CREATE TABLE IF NOT EXISTS prefs (uid TEXT PRIMARY KEY, data TEXT NOT NULL, updated INTEGER NOT NULL)").run(); dbReady.done = true; }
}
async function prefsGet(env, uid) {
  await dbReady(env);
  const r = await env.DB.prepare("SELECT data, updated FROM prefs WHERE uid = ?").bind(uid).first();
  return r ? { data: JSON.parse(r.data), updated: r.updated } : null;
}
async function prefs(req, env) {
  const s = await verify(env, cookies(req)[SESSION]);
  if (!s) return json({ ok: false, error: "not logged in" }, 401);
  if (!env.DB) return json({ ok: false, error: "saved settings aren't set up" }, 503);
  try {
    if (req.method === "GET") return json({ ok: true, prefs: await prefsGet(env, s.u) });
    if (req.method !== "PUT") return json({ ok: false, error: "use GET or PUT" }, 405);
    // JSON only: a cross-site form can't send it, and a cross-site fetch can't without CORS, which this never grants
    if (!/^application\/json/i.test(req.headers.get("Content-Type") || "")) return json({ ok: false, error: "send JSON" }, 415);
    const text = await req.text();
    if (text.length > PREFS_MAX) return json({ ok: false, error: "too big" }, 413);
    let b; try { b = JSON.parse(text); } catch (e) { return json({ ok: false, error: "bad JSON" }, 400); }
    if (!b || !b.data || typeof b.data !== "object" || Array.isArray(b.data) || !Number.isFinite(b.updated)) return json({ ok: false, error: "expected { data, updated }" }, 400);
    const data = {}; for (const k in b.data) if (/^angle-[a-z-]{1,40}$/.test(k) && typeof b.data[k] === "string") data[k] = b.data[k];
    const updated = Math.min(Math.floor(b.updated), Date.now() + 60000);
    await dbReady(env);
    // newest change wins: an older save (a device that was offline) never overwrites a newer one
    await env.DB.prepare("INSERT INTO prefs (uid, data, updated) VALUES (?, ?, ?) ON CONFLICT(uid) DO UPDATE SET data = excluded.data, updated = excluded.updated WHERE excluded.updated >= prefs.updated")
      .bind(s.u, JSON.stringify(data), updated).run();
    return json({ ok: true, saved: updated });
  } catch (e) {
    console.log("prefs error", e && e.stack || e);
    return json({ ok: false, error: "storage error" }, 500);
  }
}

/* ---------- Yahoo Fantasy (yahoo.js): members connect their Yahoo account; the page reads their leagues through here ---------- */
const YSTATE = "angle_yh_state", yRedirect = () => SITE + "/api/yahoo/callback";
async function yahooRoute(url, req, env) {
  const s = await verify(env, cookies(req)[SESSION]);
  if (!s) return url.pathname === "/api/yahoo/login" ? back(url, "/my-league?beta=league,yahoo&yahoo=login") : json({ ok: false, error: "Log in with Patreon first." }, 401);
  if (!env.DB || !env.YAHOO_CLIENT_SECRET) return url.pathname === "/api/yahoo/login" ? back(url, "/my-league?beta=league,yahoo&yahoo=error") : json({ ok: false, error: "Yahoo isn't set up yet." }, 503);
  const clear = cookie(YSTATE, "", 0, "/api/yahoo/");
  try {
    switch (url.pathname) {
      case "/api/yahoo/login": { const state = hex(crypto.getRandomValues(new Uint8Array(16))); return back(url, yahooLoginUrl(yRedirect(), state), [cookie(YSTATE, state, 600, "/api/yahoo/")]); }
      case "/api/yahoo/callback": {
        const q = url.searchParams;
        if (q.get("error")) return back(url, "/my-league?beta=league,yahoo&yahoo=cancel", [clear]);
        if (!q.get("code") || !q.get("state") || q.get("state") !== cookies(req)[YSTATE]) return back(url, "/my-league?beta=league,yahoo&yahoo=error", [clear]);
        await yahooExchange(env, s.u, q.get("code"), yRedirect()); return back(url, "/my-league?beta=league,yahoo&yahoo=ok", [clear]);
      }
      case "/api/yahoo/status": return json({ ok: true, connected: await yahooConnected(env, s.u) });
      case "/api/yahoo/leagues": return json({ ok: true, leagues: await yahooLeagues(env, s.u) });
      case "/api/yahoo/league": return json({ ok: true, league: await yahooLeague(env, s.u, url.searchParams.get("key") || "") });
      case "/api/yahoo/disconnect":
        if (req.method !== "POST") return json({ ok: false, error: "use POST" }, 405);
        await yahooDisconnect(env, s.u); return json({ ok: true });
    }
    return json({ ok: false, error: "not found" }, 404);
  } catch (e) {
    console.log("yahoo error", e && e.stack || e);
    if (url.pathname === "/api/yahoo/callback") return back(url, "/my-league?beta=league,yahoo&yahoo=error", [clear]);
    return json({ ok: false, error: e.code === 401 ? "Yahoo needs to be connected again." : (e.message || "Yahoo error"), reconnect: e.code === 401 }, e.code || 500);
  }
}

// setup check: says which settings the live site can see (never their values)
async function status(env) {
  // the GitHub token: set, and accepted by GitHub for this repo's workflows (a read-only check; nothing is started)
  let gh = false; if (env.GH_DISPATCH_TOKEN) try { gh = (await fetch(`https://api.github.com/repos/${GH_REPO}/actions/workflows?per_page=1`, { headers: ghHeaders(env) })).status === 200; } catch (e) {}
  return json({ PATREON_CLIENT_SECRET: !!env.PATREON_CLIENT_SECRET, SESSION_SECRET: !!env.SESSION_SECRET, ACCESS_CODE: !!env.ACCESS_CODE, YAHOO_CLIENT_SECRET: !!env.YAHOO_CLIENT_SECRET,
    ...await fxStatus(env), ALLOWLIST_ids: String(env.ALLOWLIST || "").split(/[\s,]+/).filter(Boolean).length, DB: !!env.DB, GH_DISPATCH_TOKEN: !!env.GH_DISPATCH_TOKEN, GH_DISPATCH_TOKEN_works: gh });
}

/* ---------- helpers ---------- */
/* ---------- Fantrax prospect names (2026-12-08) ----------
   Devy leagues roster college, high-school and overseas prospects. Fantrax's public player lists (fxea getPlayerIds, NBA and
   NCAAB) leave many of them out, so the page would show a bare Fantrax ID. Fantrax's own site API (fxpa) has the names but
   doesn't answer other websites, so this reads each team's public roster on the page's behalf: read-only, public leagues,
   no login, nothing stored but Cloudflare's 6-hour cache.
   GET /api/fantrax/names?leagueId=L&teams=T1,T2 -> { "<fantrax id>": { name: "First Last", team: "UNC" or "", pos: "G" } } */
async function fantraxNames(url, ctx) {
  const ok = s => /^[a-z0-9]{4,32}$/i.test(s), lid = url.searchParams.get("leagueId") || "", teams = [...new Set((url.searchParams.get("teams") || "").split(",").filter(Boolean))].sort();
  if (!ok(lid) || !teams.length || teams.length > 40 || !teams.every(ok)) return json({ error: "bad request" }, 400);
  const cache = caches.default, key = new Request(`${SITE}/api/fantrax/names?leagueId=${lid}&teams=${teams.join(",")}`);
  const hit = await cache.match(key); if (hit) return hit;
  const out = {}, walk = o => { if (!o || typeof o !== "object") return; if (Array.isArray(o)) return o.forEach(walk);
    if (typeof o.scorerId === "string" && typeof o.name === "string" && o.name && !out[o.scorerId]) {
      const t = String(o.teamShortName || ""); out[o.scorerId] = { name: o.name, team: /^\(?n\/a\)?$/i.test(t) ? "" : t, pos: String(o.posShortNames || "") }; }
    for (const k in o) walk(o[k]); };
  await Promise.all(teams.map(async tid => {
    const r = await fetch(`https://www.fantrax.com/fxpa/req?leagueId=${lid}`, { method: "POST", headers: { "Content-Type": "application/json", "User-Agent": "Mozilla/5.0 (compatible; angle-fantasy/1.0)" },
      body: JSON.stringify({ msgs: [{ method: "getTeamRosterInfo", data: { leagueId: lid, teamId: tid } }] }) });
    if (r.ok) walk(await r.json().catch(() => null));
  }));
  const res = new Response(JSON.stringify(out), { headers: { "Content-Type": "application/json", "Cache-Control": "public, max-age=21600" } });
  if (Object.keys(out).length && ctx) ctx.waitUntil(cache.put(key, res.clone()));
  return res;
}

/* ---------- Fantrax pass-through (2026-12-15) ----------
   Between Dec 12 and 15 Fantrax's league feed (fxea) started requiring an API key, so imports that called it straight from
   the browser stopped working. Angle's key only works from the pass-through server's fixed address (3.147.156.205; a
   Worker has no fixed address), so this route takes the page's Fantrax requests and sends them on to that server
   (fantrax-proxy/ in this repo), which adds the key and calls Fantrax. The key never reaches the Worker or the browser;
   the Worker proves itself to the server with the shared secret FANTRAX_PROXY_SECRET.
   GET /api/fantrax/fx/<call>?<params>  ->  Fantrax's answer for that call, unchanged.
   The setting FANTRAX_PROXY decides who it's for:
     off (or not set)  answers 404 {off: true}, and the page calls Fantrax directly, the same as before this change
     test              only for requests marked X-Angle-Fx: test (the page sends that with ?beta=league,fxproxy in its address)
     on                for everyone who's logged in with Patreon
   Only logged-in members can use it, so nobody else can spend Angle's key. The player lists (the same for everyone) are
   kept in Cloudflare's cache for 6 hours; league data is never cached. */
const FX_CALLS = new Set(["getPlayerIds", "getLeagueInfo", "getTeamRosters", "getStandings", "getDraftPicks", "getMatchupScores", "getLeagueSeasons"]);
const FX_PARAMS = { sport: /^(NBA|NCAAB)$/, leagueId: /^[a-z0-9]{4,32}$/i, period: /^\d{1,3}$/, excludePlayerInfo: /^(true|false)$/ };
const fxMode = env => { const m = String(env.FANTRAX_PROXY || "off").trim().toLowerCase(); return m === "on" || m === "test" ? m : "off"; };
async function fantraxFeed(url, req, env, ctx) {
  const mode = fxMode(env), call = url.pathname.slice("/api/fantrax/fx/".length);
  if (mode === "off" || (mode === "test" && req.headers.get("X-Angle-Fx") !== "test")) return json({ off: true }, 404);
  if (req.method !== "GET") return json({ error: "GET only" }, 405);
  if (!env.FANTRAX_PROXY_URL || !env.FANTRAX_PROXY_SECRET) return json({ error: "The Fantrax pass-through isn't set up yet." }, 503);
  if (!await verify(env, cookies(req)[SESSION])) return json({ error: "Log in with Patreon to load Fantrax leagues." }, 401);
  const q = [...url.searchParams];
  if (!FX_CALLS.has(call) || new Set(q.map(([k]) => k)).size !== q.length || !q.every(([k, v]) => FX_PARAMS[k] && FX_PARAMS[k].test(v)))
    return json({ error: "bad request" }, 400);
  const qs = new URLSearchParams(q).toString(), shared = call === "getPlayerIds";
  const key = new Request(`${SITE}/api/fantrax/fx/${call}?${qs}`), cache = caches.default;
  if (shared) { const hit = await cache.match(key); if (hit) return hit; }
  const r = await fetch(`${String(env.FANTRAX_PROXY_URL).replace(/\/+$/, "")}/fxea/general/${call}?${qs}`,
    { headers: { "X-Angle-Secret": env.FANTRAX_PROXY_SECRET, "User-Agent": "angle-site-worker" }, signal: AbortSignal.timeout(30000) });
  if (r.status === 403 || r.status === 404) console.log("fantrax pass-through refused the Worker:", r.status, "(check FANTRAX_PROXY_URL and FANTRAX_PROXY_SECRET)");
  const body = await r.arrayBuffer();
  const res = new Response(body, { status: r.ok ? 200 : 502, headers: { "Content-Type": "application/json", "Cache-Control": shared ? "public, max-age=21600" : "no-store" } });
  // only keep a player list that really is one (Fantrax answers errors with status 200 and a small {error: ...})
  if (shared && r.ok && body.byteLength > 20000 && ctx) ctx.waitUntil(cache.put(key, res.clone()));
  return res;
}
// for /api/patreon/status: the setting, whether the secret is set, and whether the pass-through answers with that secret (never the secret itself)
async function fxStatus(env) {
  const out = { FANTRAX_PROXY: fxMode(env), FANTRAX_PROXY_URL: env.FANTRAX_PROXY_URL || "", FANTRAX_PROXY_SECRET: !!env.FANTRAX_PROXY_SECRET, FANTRAX_PROXY_works: false };
  if (env.FANTRAX_PROXY_URL && env.FANTRAX_PROXY_SECRET) try {
    const r = await fetch(String(env.FANTRAX_PROXY_URL).replace(/\/+$/, "") + "/health", { headers: { "X-Angle-Secret": env.FANTRAX_PROXY_SECRET }, signal: AbortSignal.timeout(8000) });
    out.FANTRAX_PROXY_works = r.ok && (await r.json()).key === true;
  } catch (e) {}
  return out;
}
const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
function back(url, to, setCookies = []) {
  const h = new Headers({ Location: new URL(to, SITE).href, "Cache-Control": "no-store" });
  setCookies.forEach(c => h.append("Set-Cookie", c));
  return new Response(null, { status: 302, headers: h });
}
const cookie = (k, v, maxAge, path = "/") => `${k}=${v}; Max-Age=${maxAge}; Path=${path}; HttpOnly; Secure; SameSite=Lax`;
function cookies(req) {
  const out = {};
  (req.headers.get("Cookie") || "").split(/;\s*/).forEach(p => { const i = p.indexOf("="); if (i > 0) out[p.slice(0, i)] = p.slice(i + 1); });
  return out;
}
const hex = b => [...b].map(x => x.toString(16).padStart(2, "0")).join("");
const b64u = bytes => btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64u = s => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
const hmacKey = env => crypto.subtle.importKey("raw", new TextEncoder().encode(env.SESSION_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
async function sign(env, obj) {
  if (!env.SESSION_SECRET) throw new Error("SESSION_SECRET is not set");
  const body = b64u(new TextEncoder().encode(JSON.stringify(obj)));
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", await hmacKey(env), new TextEncoder().encode(body)));
  return body + "." + b64u(sig);
}
async function verify(env, token) {
  if (!token || !env.SESSION_SECRET || !/^[\w-]+\.[\w-]+$/.test(token)) return null;
  const [body, sig] = token.split(".");
  try {
    if (!await crypto.subtle.verify("HMAC", await hmacKey(env), unb64u(sig), new TextEncoder().encode(body))) return null;
    const s = JSON.parse(new TextDecoder().decode(unb64u(body)));
    return s.e > Date.now() / 1000 ? s : null;
  } catch (e) { return null; }
}

// beta features switched on for a member's account (so the home-screen app has them without ?beta= in the address)
function betaFor(env, uid) {
  const ids = String(env.BETA_TESTERS || "").split(/[\s,]+/).concat(String(env.ALLOWLIST || "").split(/[\s,]+/)).filter(Boolean);
  return ids.includes(String(uid)) ? ["league"] : [];
}
