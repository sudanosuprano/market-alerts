<#
  Fills in what each economic release actually said, for the dashboard countdown cards and a phone push.
  - FOMC: read straight from the Fed's statement (federalreserve.gov), exact and within minutes.
  - Everything else (CPI, NFP, PPI, ...): Claude (Haiku) reads the result out of the headlines the
    news watcher just fetched, and compares it with the ForexFactory forecast.
  Runs inside watch-loop.ps1 right after news-watch.ps1. Returns @{ changed; hot }:
    changed = a new result was saved (save state now), hot = a release is due or waiting for its result (poll faster).
#>
param([switch]$DryRun, [switch]$SkipFed)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. (Join-Path $root 'common.ps1')
$dataDir = Join-Path $root 'data'
$outFile = Join-Path $dataDir 'event-results.json'
$logFile = Join-Path $dataDir 'news-log.txt'
function Write-Log($m) { "$((Get-LocalNow).ToString('yyyy-MM-dd HH:mm:ss')) $m" | Out-File $logFile -Append -Encoding utf8 }

$results = [ordered]@{}
if (Test-Path $outFile) { (Get-Content $outFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $results[$_.Name] = $_.Value } }
$week = Get-Content (Join-Path $dataDir 'week-current-data.json') -Raw | ConvertFrom-Json
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

# Releases grouped like the dashboard: same time + same country = one release
$groups = @{}
foreach ($e in $week.events) {
  $k = "$($e.sort)|$($e.country)"
  if (-not $groups[$k]) { $groups[$k] = [pscustomobject]@{ key = $k; sort = [long]$e.sort; cc = $e.country; high = $false; items = @() } }
  $groups[$k].items += $e
  if ($e.impact -eq 'High') { $groups[$k].high = $true }
}
# Waiting for a result: released in the last 90 minutes, nothing found yet
$pending = @($groups.Values | Where-Object { $_.sort -le $now -and $_.sort -gt $now - 5400 -and -not $results[$_.key] } | Sort-Object sort)
$soon = @($groups.Values | Where-Object { $_.high -and $_.sort -gt $now -and $_.sort -le $now + 300 })
$changed = $false

function Add-Result($g, $text, $verdict, $src) {
  $script:results[$g.key] = [pscustomobject]@{ text = $text; verdict = $verdict; src = $src; t = [DateTimeOffset]::UtcNow.ToString('o') }
  $script:changed = $true
  Write-Host "RESULT $($g.key): $text"
  if ($DryRun) { return }
  $titles = ($g.items | ForEach-Object title) -join ', '
  $isBig = $g.cc -eq 'USD' -and $titles -match 'FOMC|Federal Funds|Non-Farm|CPI'
  if ($g.cc -eq 'USD' -and $g.high) {
    try {
      $cfg = Get-NtfyConfig
      $title = -join ("Result: $text".ToCharArray() | Where-Object { [int]$_ -lt 128 })
      if ($title.Length -gt 120) { $title = $title.Substring(0, 120) }
      $msg = "$titles`n$($g.cc) release $((Get-LocalNow).ToString('h:mmtt ddd'))`n`nSource: $src. Information only, not a trade signal."
      Invoke-RestMethod -Method Post -Uri "$($cfg.server)/$($cfg.topic)" -Body ([Text.Encoding]::UTF8.GetBytes($msg)) -ContentType 'text/plain; charset=utf-8' `
        -Headers @{ Title = $title; Priority = $(if ($isBig) { 'high' } else { 'default' }); Tags = 'bar_chart'; Click = 'https://sudanosuprano.github.io/market-alerts/' } | Out-Null
    } catch { Write-Log "PUSH_ERROR: $($_.Exception.Message)" }
  }
}

# ---- FOMC: parse the statement itself
function ConvertFrom-FedNumber($s) {   # "3-3/4" -> 3.75, "4" -> 4
  if ($s -match '^\s*(\d+)(?:-(\d+)/(\d+))?\s*$') { $v = [double]$matches[1]; if ($matches[2]) { $v += [double]$matches[2] / [double]$matches[3] }; return $v }
  $null
}
foreach ($g in @($pending | Where-Object { -not $SkipFed -and $_.cc -eq 'USD' -and (($_.items | ForEach-Object title) -join ' ') -match 'FOMC Statement|Federal Funds Rate' })) {
  try {
    $raw = (Invoke-WebRequest 'https://www.federalreserve.gov/feeds/press_monetary.xml' -UseBasicParsing -TimeoutSec 20 -UserAgent 'Mozilla/5.0').Content.TrimStart([char]0xFEFF, [char]0xEF, [char]0xBB, [char]0xBF)
    $raw = $raw.Substring($raw.IndexOf('<'))
    $link = $null
    foreach ($it in ([xml]$raw).SelectNodes('//item')) {
      if ($it.SelectSingleNode('title').InnerText -notmatch 'FOMC statement') { continue }
      $p = [DateTimeOffset]::Parse($it.SelectSingleNode('pubDate').InnerText.Trim())
      if ([math]::Abs($p.ToUnixTimeSeconds() - $g.sort) -lt 3600) { $link = $it.SelectSingleNode('link').InnerText.Trim(); break }
    }
    if (-not $link) { continue }
    $page = (Invoke-WebRequest $link -UseBasicParsing -TimeoutSec 20 -UserAgent 'Mozilla/5.0').Content -replace '<[^>]+>', ' ' -replace '&nbsp;', ' ' -replace '\s+', ' '
    if ($page -match 'decided to (raise|lower|maintain)\w* the target range for the federal funds rate(?: by [^,]*?percentage points?)? (?:at|to) ([\d\-/]+) to ([\d\-/]+) percent') {
      $act = $matches[1]; $lo = ConvertFrom-FedNumber $matches[2]; $hi = ConvertFrom-FedNumber $matches[3]
      $range = '{0:0.00}-{1:0.00}%' -f $lo, $hi
      # Range before the decision: NY Fed feed (it only updates the next day)
      $prevUpper = $null; try { $prevUpper = [double]@((Get-Content (Join-Path $dataDir 'fed-cache.json') -Raw | ConvertFrom-Json).refRates)[0].targetRateTo } catch {}
      if ($prevUpper -eq $hi -and $act -ne 'maintain') { $prevUpper = $null }
      $bp = if ($prevUpper) { [math]::Round(($hi - $prevUpper) * 100) } else { $null }
      $verb = switch ($act) { 'raise' { 'HIKED' } 'lower' { 'CUT' } default { 'HELD' } }
      $size = if ($bp -and $act -ne 'maintain') { ' {0:0.00}' -f ([math]::Abs($bp) / 100) } else { '' }
      $dissent = if ($page -match 'Voting against [^.]*\.') { ' · dissents' } else { '' }
      Add-Result $g "Fed $verb$size to $range$dissent" $verb.ToLower() 'Fed statement'
    }
  } catch { Write-Host "fed parse failed: $($_.Exception.Message)" }
}

# ---- Everything else: Claude reads the result from the latest headlines
$pending = @($pending | Where-Object { -not $results[$_.key] })
$headFile = Join-Path $dataDir 'claude-work/last-headlines.json'
$heads = if (Test-Path $headFile) { @(Get-Content $headFile -Raw | ConvertFrom-Json | ForEach-Object { $_ }) } else { @() }
$claude = (Get-Command claude -ErrorAction SilentlyContinue).Source
if (-not $claude -and (Test-Path "$env:USERPROFILE\.local\bin\claude.exe")) { $claude = "$env:USERPROFILE\.local\bin\claude.exe" }
if ($pending.Count -and $heads.Count -and $claude) {
  $evList = ($pending | ForEach-Object {
    $g = $_; "[$($g.key)] $($g.cc) at $([DateTimeOffset]::FromUnixTimeSeconds($g.sort).ToString('yyyy-MM-dd HH:mm')) UTC: " +
      (($g.items | ForEach-Object { "$($_.title) (forecast $(if ($_.forecast) { $_.forecast } else { 'n/a' }), previous $(if ($_.previous) { $_.previous } else { 'n/a' }))" }) -join '; ')
  }) -join "`n"
  $headList = ($heads | Select-Object -First 120 | ForEach-Object { "- ($($_.source)) $($_.title) -- $($_.summary)" }) -join "`n"
  $prompt = @"
These economic releases just came out. Using ONLY the headlines below, report each release's actual result if a headline states it.
Releases:
$evList
Headlines:
$headList
Reply with ONLY a JSON array, no prose. One object per release whose actual numbers (or decision) appear in the headlines:
[{"key":"<the key in square brackets>","result":"<max 80 chars, actual vs forecast, e.g. 'CPI 0.4% m/m vs 0.3% expected; core 0.3% in line'>","verdict":"<one or two words: hotter, cooler, in line, beat, miss, hike, cut, hold, mixed>"}]
Never guess or use numbers that aren't in the headlines. If none are stated, reply [].
"@
  $work = Join-Path $dataDir 'claude-work'; Push-Location $work
  try {
    Remove-Item Env:CLAUDECODE -ErrorAction SilentlyContinue
    $raw = ($prompt | & $claude -p --model haiku --max-turns 1 2>&1 | Out-String)
    $json = [regex]::Match($raw, '\[[\s\S]*\]').Value
    foreach ($r in @(($json | ConvertFrom-Json) | ForEach-Object { $_ })) {
      $g = $pending | Where-Object { $_.key -eq $r.key } | Select-Object -First 1
      if ($g -and $r.result) { Add-Result $g ([string]$r.result) ([string]$r.verdict) 'headlines' }
    }
  } catch { Write-Host "result extraction failed: $($_.Exception.Message)" }
  finally { Pop-Location }
}

if ($changed -and -not $DryRun) {
  # Keep two weeks
  $cut = $now - 14 * 86400
  $keep = [ordered]@{}; foreach ($k in $results.Keys) { if ([long]($k -split '\|')[0] -gt $cut) { $keep[$k] = $results[$k] } }
  [IO.File]::WriteAllText($outFile, (ConvertTo-Json -InputObject ([pscustomobject]$keep) -Depth 3), (New-Object Text.UTF8Encoding $false))
}
$stillWaiting = @($pending | Where-Object { -not $results[$_.key] -and $_.high -and $_.sort -gt $now - 1800 })
@{ changed = $changed; hot = [bool]($soon.Count -or $stillWaiting.Count) }
