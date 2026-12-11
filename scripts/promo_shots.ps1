# Promo images for the promo emails (run by .github/workflows/promo-emails.yml and promo-night.yml).
# Opens the site in headless Chrome with the access code from the ANGLE_CODE secret, renders each promo card
# (index.html?promo=...), saves it as a 2160x2700 PNG and writes the email body with ready-to-post text.
# Night (-Night YYYY-MM-DD, US Eastern game date): top 10 of the night (9-cat, points) from ESPN's box scores, sent once
# the night's last game is final. Daily (morning): the Angle Market's buy lows and sell highs (with each player's Market card),
# on Wed/Thu that day's Monday-changelog post, and with -Top10 last night's top 10s too (only when the night email didn't go out).
# Weekly (Monday): saves the encrypted Monday snapshot
# (data/monday/YYYY-MM-DD.json, committed by the workflow), then the Monday thread and images, plus the weekly top 25 and Market movers.
# Snapshot: only saves the snapshot (run once to start the week-to-week diff). Nothing is posted anywhere.
# Preview (run by the daily data job, weekly-ranks.yml): saves data/preview.json, the free preview's players with the UPDATED projections. No email.
param(
  [ValidateSet("daily", "night", "weekly", "snapshot", "board", "preview", "trade")][string]$Mode = "daily",
  [string]$Trade = "",     # trade mode: the date the roster watch saw the trade (YYYY-MM-DD); one Trade Impact card per deal that day (up to 3)
  [string]$Only = "",     # board mode: comma list of real-rank cards (default: all of them); also works to pick one card, e.g. -Only rookies
  [string]$Night = "",     # night mode: the US Eastern game date
  [string]$Top10 = "",     # daily mode: add the top 10s for this game date (YYYY-MM-DD) because the night email didn't go out
  [string]$Base = "http://127.0.0.1:8000",
  [string]$OutDir = "promo-out",
  [string]$Site = "",
  [string]$Browser = "",
  [int]$Port = 9333
)
$ErrorActionPreference = "Stop"
$code = $env:ANGLE_CODE
if (-not $code) { throw "The ANGLE_CODE secret is not set." }
$pt = $null; foreach ($tz in "America/Los_Angeles", "Pacific Standard Time") { if (-not $pt) { try { $pt = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([datetime]::UtcNow, $tz) } catch {} } }
$midweek = @{ Wednesday = "monday-wed"; Thursday = "monday-thu" }[$pt.DayOfWeek.ToString()]
if ($Mode -eq "night" -and $Night -notmatch '^\d{4}-\d{2}-\d{2}$') { throw "Night mode needs -Night YYYY-MM-DD." }
if ($Mode -eq "trade" -and $Trade -notmatch '^\d{4}-\d{2}-\d{2}$') { throw "Trade mode needs -Trade YYYY-MM-DD." }
$boardAll = @("rookies", "movers-cat", "movers-pts", "leaders", "sched-week", "sched-playoffs", "sectors")   # (injury report and dynasty movers cards dropped 2026-12-06)
$nightAll = @("day-pod", "day-cat", "day-pts", "day-rookie")   # Player of the Night, the top 10s, Rookie of the Night
$kinds = switch ($Mode) { "board" { if ($Only) { @($Only -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { $boardAll } } "weekly" { @("monday-snap", "monday", "week-cat", "week-pts", "week-mkt") } "snapshot" { @("monday-snap") } "preview" { @("preview-data") } "trade" { @("trade", "trade-1", "trade-2") } "night" { $nightAll } default { @($(if ($Top10) { $nightAll }) + @("streams", "mkt-picks") + @($midweek | Where-Object { $_ })) } }
$extra = $(if ($env:MONDAY_SAFE -eq "true") { "&safe=1" } else { "" }) + $(if ($Mode -eq "night") { "&night=$Night" } else { "" })
if (-not $Browser) { foreach ($c in "/usr/bin/google-chrome", "/usr/bin/chromium-browser", "/usr/bin/chromium", "C:\Program Files\Google\Chrome\Application\chrome.exe", "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe") { if (Test-Path $c) { $Browser = $c; break } } }
if (-not $Browser) { throw "No Chrome or Edge found." }
New-Item -ItemType Directory -Force $OutDir | Out-Null
# Start the browser and find its DevTools page. A cold GitHub runner can be slow or short of shared memory, and one morning Chrome never offered a page
# (the Risers and Fallers run failed at exactly this step), so: more patience (about 40 s per try), no /dev/shm (tiny on runners), a page created by hand
# if Chrome starts without one, up to 3 tries on fresh ports, and Chrome's own error output in the log when a try fails.
function Start-Chrome([int]$port) {
  $prof = Join-Path ([IO.Path]::GetTempPath()) "angle-promo-$port"; Remove-Item -Recurse -Force $prof -ErrorAction SilentlyContinue
  $errf = Join-Path ([IO.Path]::GetTempPath()) "angle-chrome-$port.err"
  $p = Start-Process $Browser -ArgumentList "--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--disable-extensions", "--hide-scrollbars", "--no-first-run", "--no-default-browser-check", "--user-data-dir=$prof", "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=$port", "--window-size=1080,1350", "about:blank" -PassThru -RedirectStandardError $errf
  $tgt = $null
  for ($i = 0; $i -lt 100 -and -not $tgt; $i++) {
    Start-Sleep -Milliseconds 400; if ($p.HasExited -and $i -ge 12) { break }   # (a launcher stub may exit while the browser carries on, so only give up on a dead process after a few seconds)
    try { $list = Invoke-RestMethod "http://127.0.0.1:$port/json" -TimeoutSec 3; $tgt = $list | Where-Object { $_.type -eq "page" } | Select-Object -First 1
      if (-not $tgt -and $i -ge 8 -and ($i % 8) -eq 0) { try { $tgt = Invoke-RestMethod "http://127.0.0.1:$port/json/new?about:blank" -Method Put -TimeoutSec 3 } catch {} } } catch {}
  }
  if ($tgt) { return [pscustomobject]@{ proc = $p; tgt = $tgt } }
  Write-Host "Chrome on port $port gave no DevTools page (exited: $($p.HasExited)). Its last messages:"
  if (Test-Path $errf) { Get-Content $errf -Tail 15 | ForEach-Object { Write-Host "  $_" } }
  Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; return $null
}
$chrome = $null; foreach ($try in 0..2) { $chrome = Start-Chrome ($Port + $try); if ($chrome) { break }; if ($try -lt 2) { Write-Host "Trying the browser again ($($try + 2) of 3)"; Start-Sleep 3 } }
if (-not $chrome) { throw "The browser never offered a DevTools page after 3 tries (Chrome's messages are above)." }
$proc = $chrome.proc; $tgt = $chrome.tgt
$ws = New-Object Net.WebSockets.ClientWebSocket; $ct = [Threading.CancellationToken]::None; $ws.ConnectAsync([Uri]$tgt.webSocketDebuggerUrl, $ct).Wait()
$script:id = 0
# returns the raw JSON reply (screenshots are too big for ConvertFrom-Json in Windows PowerShell)
function SendRaw($method, $params) {
  $script:id++; $msg = @{ id = $script:id; method = $method; params = $params } | ConvertTo-Json -Depth 6 -Compress
  $b = [Text.Encoding]::UTF8.GetBytes($msg); $ws.SendAsync([ArraySegment[byte]]$b, "Text", $true, $ct).Wait()
  $buf = New-Object byte[] 1048576
  while ($true) { $sb = New-Object Text.StringBuilder; do { $r = $ws.ReceiveAsync([ArraySegment[byte]]$buf, $ct).Result; [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count)) } while (-not $r.EndOfMessage)
    $s = $sb.ToString(); if ($s.StartsWith("{`"id`":$($script:id),")) { return $s } }
}
function Eval($js) { ((SendRaw "Runtime.evaluate" @{ expression = $js; returnByValue = $true }) | ConvertFrom-Json).result.result.value }
[void](SendRaw "Emulation.setDeviceMetricsOverride" @{ width = 1080; height = 1350; deviceScaleFactor = 2; mobile = $false })
[void](SendRaw "Emulation.setTimezoneOverride" @{ timezoneId = "America/Los_Angeles" })
# store the access code the same way the site's unlock form does
[void](SendRaw "Page.navigate" @{ url = "$Base/index.html" }); Start-Sleep 3
$codeJs = ($code.Trim().ToUpper() | ConvertTo-Json)
[void](Eval "localStorage.setItem('angle-access-code', $codeJs); localStorage.setItem('angle-a2hs-dismissed', '1'); 1")
$results = @()
foreach ($k in $kinds) {
  $pk = if ($k -match '^trade(-(\d))?$') { "trade&trade=$Trade&ti=$(if ($Matches[2]) { $Matches[2] } else { 0 })" } else { $k }   # trade-1, trade-2: the day's second and third deals
  $url = "$Base/index.html?promo=$pk$extra" + $(if ($Site) { "&site=" + [Uri]::EscapeDataString($Site) } else { "" })
  # a card that isn't ready (stats still loading, a slow page) is tried again on a fresh page load, up to 3 times; a real error (no data, locked) is not
  $txt = ""; $r = $null
  foreach ($attempt in 1..3) {
    [void](SendRaw "Page.navigate" @{ url = $url })
    $txt = ""; for ($i = 0; $i -lt 120 -and -not $txt; $i++) { Start-Sleep -Milliseconds 500; $txt = Eval "(document.getElementById('promo-ready')||{}).textContent||''" }
    $r = if ($txt) { $txt | ConvertFrom-Json } else { $null }
    $notReady = (-not $txt) -or ($r.error -match "aren't loaded|hasn't loaded|hasn't finished|timed out")
    if (-not $notReady) { break }
    Write-Host "$($k): attempt $attempt not ready ($(if ($r) { $r.error } else { 'timed out' }))$(if ($attempt -lt 3) { ', trying again' })"; Start-Sleep 4
  }
  if (-not $txt) { $results += [pscustomobject]@{ kind = $k; error = "timed out" }; continue }
  if ($r.error -match '^no deal') { Write-Host "$($k): $($r.error)"; continue }   # fewer deals that day than cards tried: nothing to report
  if ($r.error) { $results += $r; Write-Host "$($k): $($r.error)"; continue }
  # the morning fallback only sends the night it was asked for (a night with no games doesn't repeat an older one)
  if ($Mode -eq "daily" -and $k -like "day-*" -and $r.last -ne $Top10) { Write-Host "$($k): no games on $Top10 (latest is $($r.last)), skipped"; continue }
  # the Monday snapshot: saved into the checkout (the workflow commits it); the Monday thread right after reads it from the local server
  if ($r.snapshot) {
    $dir = "data/monday"; New-Item -ItemType Directory -Force $dir | Out-Null
    [IO.File]::WriteAllText((Join-Path (Resolve-Path $dir) "$($r.last).json"), ($r.snapshot | ConvertTo-Json -Compress -Depth 4), (New-Object Text.UTF8Encoding $false))
    $idx = Join-Path (Resolve-Path $dir) "index.json"; $dates = @(); if (Test-Path $idx) { $dates = @((Get-Content $idx -Raw | ConvertFrom-Json).dates) }
    $dates = @($dates + $r.last | Where-Object { $_ } | Sort-Object -Unique)
    [IO.File]::WriteAllText($idx, (@{ dates = $dates } | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
    $r | Add-Member file "data/monday/$($r.last).json"; $results += $r; Write-Host "$($k): snapshot $($r.last) ($($r.players) players)"; continue
  }
  # the free preview's updated players: saved into the checkout (the daily data job commits it)
  if ($r.preview) {
    $dir = "data"; New-Item -ItemType Directory -Force $dir | Out-Null
    [IO.File]::WriteAllText((Join-Path (Resolve-Path $dir) "preview.json"), ($r.preview | ConvertTo-Json -Compress -Depth 6), (New-Object Text.UTF8Encoding $false))
    $results += $r; Write-Host "$($k): data/preview.json, $(@($r.preview.players).Count) players, week $($r.preview.week) (through $($r.preview.through))"; continue
  }
  # kinds that draw their own PNGs (Monday images, Market cards): read them one at a time
  if ($r.files) {
    $fl = @($r.files); for ($i = 0; $i -lt $fl.Count; $i++) {
      $raw = SendRaw "Runtime.evaluate" @{ expression = "window.__promoImgs[$i].data"; returnByValue = $true }
      $i0 = $raw.IndexOf('"value":"') + 9; $data = $raw.Substring($i0, $raw.IndexOf('"', $i0) - $i0)
      [IO.File]::WriteAllBytes((Join-Path (Resolve-Path $OutDir) $fl[$i]), [Convert]::FromBase64String($data))
    }
    $results += $r; Write-Host "$($k): $($fl -join ', ')"; continue
  }
  Start-Sleep -Milliseconds 600
  $s = SendRaw "Page.captureScreenshot" @{ format = "png"; clip = @{ x = 0; y = 0; width = 1080; height = 1350; scale = 1 } }
  $i0 = $s.IndexOf('"data":"') + 8; $data = $s.Substring($i0, $s.IndexOf('"', $i0) - $i0)
  $file = "angle-$k-$($r.last).png"
  [IO.File]::WriteAllBytes((Join-Path (Resolve-Path $OutDir) $file), [Convert]::FromBase64String($data))
  $r | Add-Member file $file; $results += $r; Write-Host "$($k): $file"
}
$ws.Dispose(); Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue

$ok = @($results | Where-Object { -not $_.error })
$enc = { param($s) [Net.WebUtility]::HtmlEncode($s) }
$label = @{ "monday-snap" = "Monday snapshot saved"; "monday" = "ANGLE MONDAY UPDATE - one post, attach the 3 images"; "monday-wed" = "Wednesday post - punt impact (injured players left out)"; "monday-thu" = "Thursday post - what didn't change"; "mkt-picks" = "Angle Market picks - one post per tier (attach the 4 cards named under each post; all the pick cards are attached to this email)"; "day-cat" = "Top 10 of the night - 9-Cat"; "day-pts" = "Top 10 of the night - Points"; "trade" = "Trade Impact - one post, attach the image"; "day-pod" = "Player of the Night"; "day-rookie" = "Rookie of the Night"; "streams" = "Streamers for today (Light Night Alert on nights with 5 or fewer games)"; "week-cat" = "Top 25 of the week - 9-Cat"; "week-pts" = "Top 25 of the week - Points"; "week-mkt" = "Angle Market - the week's gainers and losers"; "rookies" = "Rookie check-in - real ranks"; "movers-cat" = "Risers and fallers - real 9-cat rank"; "movers-pts" = "Risers and fallers - real points rank"; "leaders" = "Category leaders - all nine categories"; "sched-week" = "Schedule - games per team this week (Schedule tab)"; "sched-playoffs" = "Schedule - fantasy playoff weeks (Schedule tab)"; "sectors" = "Angle Market sector report - who's hot, who's not" }
$range = @($ok | Where-Object { $_.range } | Select-Object -First 1 | ForEach-Object { $_.range })[0]
$subject = switch ($Mode) { "weekly" { "ANGLE MONDAY UPDATE post + weekly promo ($range)" } "snapshot" { "Angle Monday snapshot saved" } "trade" { "Angle Trade Impact: $((@($ok | ForEach-Object { $_.teams -join ' / ' }) -join ', ')) ($range)" } "night" { "Angle tonight: Player of the Night, top 10s, Rookie of the Night ($range)" } "board" { "Angle promo: $((@($ok | ForEach-Object { $_.title }) -join ' + ')) ($range)" } default { "Angle daily promo: $(if (@($ok | Where-Object { $_.kind -like 'day-*' }).Count) { 'last night''s cards, ' })streamers, Market buy lows / sell highs$(if ($midweek) { ' + changelog post' }) ($range)" } }
$html = New-Object Text.StringBuilder
[void]$html.Append("<div style=`"font-family:Arial,sans-serif;max-width:640px;color:#1E0F24`"><h2 style=`"color:#7D1D98;margin:0 0 6px`">$(& $enc $subject)</h2><p style=`"color:#6E5A72;margin:0 0 18px`">The images are attached. Each one has suggested post text below; swap in your links before posting.</p><p style=`"color:#6E5A72;margin:0 0 18px;font-size:13px`"><b>Posting tip:</b> space posts 2+ hours apart. When someone's feed loads, X counts each extra post of yours in it for less (62%, then 44%, down to 25%), so posts sent back to back compete with each other. Never add 'reply', 'share' or 'RT' asks: X strips those engagement points from posts it labels as bait.</p>")
foreach ($r in $results) {
  [void]$html.Append("<h3 style=`"margin:22px 0 6px`">$(& $enc $label[$r.kind])</h3>")
  if ($r.error) { [void]$html.Append("<p style=`"color:#C41E3A`">Not made: $(& $enc $r.error)</p>"); continue }
  if ($r.snapshot) { [void]$html.Append("<p style=`"margin:0;color:#6E5A72;font-size:13px`">$(& $enc $r.file): $($r.players) players, encrypted with the access code.</p>"); continue }
  if ($r.posts) {
    if ($r.range) { [void]$html.Append("<p style=`"margin:0 0 8px;color:#6E5A72;font-size:13px`">$(& $enc $r.range)</p>") }
    foreach ($p in $r.posts) { $note = "$($p.len) characters - first $([Math]::Min([int]$p.hook, 280)) show before 'Show more'" + $(if ([int]$p.hook -gt 280) { " (hook too long)" } else { "" }) + $(if ($p.img) { " - attach $($p.img)" } else { "" })
      [void]$html.Append("<pre style=`"white-space:pre-wrap;font-family:Arial,sans-serif;font-size:15px;background:#F7EEE3;border:1px solid #E3D3C2;border-radius:8px;padding:12px;margin:0 0 4px`">$(& $enc $p.text)</pre><p style=`"margin:0 0 12px;color:$(if ([int]$p.hook -gt 280 -or [int]$p.len -gt 25000) { '#C41E3A' } else { '#6E5A72' });font-size:12px`">$(& $enc $note)</p>") }
    if ($r.files) { [void]$html.Append("<p style=`"margin:0 0 6px;color:#6E5A72;font-size:13px`">Images: $(& $enc ($r.files -join ', '))</p>") }
    continue
  }
  [void]$html.Append("<p style=`"margin:0 0 6px;color:#6E5A72;font-size:13px`">Image: $(& $enc $r.file)</p><pre style=`"white-space:pre-wrap;font-family:Arial,sans-serif;font-size:15px;background:#F7EEE3;border:1px solid #E3D3C2;border-radius:8px;padding:12px;margin:0 0 4px`">$(& $enc $r.caption)</pre><p style=`"margin:0 0 12px;color:$(if ([int]$r.capHook -gt 280) { '#C41E3A' } else { '#6E5A72' });font-size:12px`">$(& $enc "$($r.capLen) characters - first $([Math]::Min([int]$r.capHook, 280)) show before 'Show more'")</p>")
}
[void]$html.Append("<p style=`"color:#6E5A72;font-size:12px;margin-top:24px`">$(if ($Mode -eq 'night') { "Sent by the Night promo workflow once the night's last game went final. Box scores straight from ESPN." } elseif ($Mode -eq 'trade') { "Sent by the Roster and injury watch when ESPN's rosters showed a trade. Projections as the site shows them after the trade." } elseif ($Mode -eq 'board') { "Sent by the Promo ranks workflow. Real ranks from the site's morning update." } else { "Sent by the Promo emails workflow. Real game data from the site's morning update." })</p></div>")
[IO.File]::WriteAllText((Join-Path (Resolve-Path $OutDir) "email.html"), $html.ToString(), (New-Object Text.UTF8Encoding $false))
# a day with no new games (or a missed data update) sends nothing rather than repeating yesterday
$last = if ($ok.Count) { $ok[0].last } else { "" }
$fresh = $last -and ([datetime]::ParseExact($last, "yyyy-MM-dd", $null) -ge [datetime]::UtcNow.Date.AddDays(-2))
$send = $ok.Count -gt 0 -and $Mode -ne "snapshot" -and $Mode -ne "preview" -and ($Mode -eq "weekly" -or $Mode -eq "night" -or $Mode -eq "trade" -or $fresh)   # board cards use the latest game day too, so $fresh guards them
Write-Host "subject: $subject | images: $($ok.Count) | latest game day: $last | send: $send"
if ($env:GITHUB_OUTPUT) { Add-Content $env:GITHUB_OUTPUT "subject=$subject"; Add-Content $env:GITHUB_OUTPUT "send=$($send.ToString().ToLower())" }
if (-not $ok.Count) { exit 1 }
