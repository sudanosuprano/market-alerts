<#
  Price-move alerts: pushes to the phone when NQ or ES moves sharply in a short window,
  with the news headlines flagged in the last 2 hours as the likely cause.

  Sources (Yahoo Finance, free):
    - NQ=F / ES=F futures, about 10 minutes delayed (CME rule for free data). Covers Asia and overnight.
    - QQQ / SPY, real time during US pre-market, regular and after hours (4am-8pm New York).
  Whichever spots the move first alerts; the other is held back by the cooldown.
  Information only, not a trade signal.
#>
param(
  [double]$Pct15 = 0.75,   # NQ/QQQ move in 15 min that triggers an alert (ES/SPY use 2/3 of this)
  [double]$Pct60 = 1.5,    # NQ/QQQ move in 60 min
  [int]$CooldownMin = 60,  # no repeat in the same direction for this long, unless the move doubles
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. (Join-Path $root 'common.ps1')
$dataDir = Join-Path $root 'data'
$logFile = Join-Path $dataDir 'news-log.txt'
$stateFile = Join-Path $dataDir 'price-state.json'
function Write-Log($m) { "$((Get-LocalNow).ToString('yyyy-MM-dd HH:mm:ss')) $m" | Out-File $logFile -Append -Encoding utf8 }

$state = @{}
if (Test-Path $stateFile) { (Get-Content $stateFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value } }

function Get-Bars($sym, [switch]$PrePost) {
  $u = "https://query1.finance.yahoo.com/v8/finance/chart/$([uri]::EscapeDataString($sym))?interval=1m&range=1d"
  if ($PrePost) { $u += '&includePrePost=true' }
  $r = Invoke-RestMethod $u -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' -TimeoutSec 20
  $res = $r.chart.result[0]
  $ts = @($res.timestamp); $cl = @($res.indicators.quote[0].close)
  $bars = for ($i = 0; $i -lt $ts.Count; $i++) { if ($null -ne $cl[$i]) { [pscustomobject]@{ t = [long]$ts[$i]; c = [double]$cl[$i] } } }
  @($bars)
}
# % change from the last bar at or before (last - minutes) to the last bar
function Get-Move($bars, $minutes) {
  $last = $bars[-1]
  $ref = $bars | Where-Object { $_.t -le $last.t - $minutes * 60 } | Select-Object -Last 1
  if (-not $ref) { return $null }
  [math]::Round(($last.c - $ref.c) / $ref.c * 100, 2)
}

$nowUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
# Pairs: the NQ-side instrument decides; the ES-side one is shown alongside
$sets = @(
  @{ name = 'NQ'; main = 'NQ=F'; peer = 'ES=F'; peerName = 'ES'; label = 'NQ'; peerLabel = 'ES'; maxAgeMin = 20; note = 'futures data ~10 min delayed'; prePost = $false },
  @{ name = 'NQ'; main = 'QQQ'; peer = 'SPY'; peerName = 'ES'; label = 'QQQ (NQ proxy)'; peerLabel = 'SPY'; maxAgeMin = 4; note = 'real-time QQQ'; prePost = $true },
  @{ name = 'ES'; main = 'ES=F'; peer = 'NQ=F'; peerName = 'NQ'; label = 'ES'; peerLabel = 'NQ'; maxAgeMin = 20; note = 'futures data ~10 min delayed'; prePost = $false; esOnly = $true }
)

foreach ($s in $sets) {
  try { $bars = Get-Bars $s.main -PrePost:$s.prePost } catch { Write-Host "price fetch failed $($s.main): $($_.Exception.Message)"; continue }
  if ($bars.Count -lt 20) { continue }
  if (($nowUnix - $bars[-1].t) / 60 -gt $s.maxAgeMin) { continue }   # market closed or feed stale
  $scale = if ($s.name -eq 'ES') { 2 / 3 } else { 1 }
  $m15 = Get-Move $bars 15; $m60 = Get-Move $bars 60
  $hit = $null
  if ($null -ne $m15 -and [math]::Abs($m15) -ge $Pct15 * $scale) { $hit = @{ pct = $m15; win = '15 min' } }
  elseif ($null -ne $m60 -and [math]::Abs($m60) -ge $Pct60 * $scale) { $hit = @{ pct = $m60; win = '60 min' } }
  if (-not $hit) { continue }
  # ES only alerts on its own when NQ isn't already moving (e.g. a rates or macro shock)
  if ($s.esOnly) { $nq = $state['NQ' + $(if ($hit.pct -lt 0) { 'down' } else { 'up' })]; if ($nq -and ($nowUnix - [long]$nq.t) -lt $CooldownMin * 60) { continue } }

  $dir = if ($hit.pct -lt 0) { 'down' } else { 'up' }
  $key = $s.name + $dir
  $prev = $state[$key]
  if ($prev -and ($nowUnix - [long]$prev.t) -lt $CooldownMin * 60 -and [math]::Abs($hit.pct) -lt 2 * [math]::Abs([double]$prev.pct)) { continue }

  $peerTxt = ''
  try { $pb = Get-Bars $s.peer -PrePost:$s.prePost; $pm = Get-Move $pb ($(if ($hit.win -eq '15 min') { 15 } else { 60 })); if ($null -ne $pm) { $peerTxt = "$($s.peerLabel) {0:+0.00;-0.00}% over the same window. " -f $pm } } catch {}
  $price = '{0:N2}' -f $bars[-1].c
  $word = if ($dir -eq 'down') { 'dropping' } else { 'ripping' }
  $title = "$($s.label) {0:+0.00;-0.00}% in $($hit.win) ($price)" -f $hit.pct

  # Likely cause: news flagged in the last 2 hours
  $ln = Get-LocalNow; if ($ln -is [DateTimeOffset]) { $ln = $ln.DateTime }
  $cut = $ln.AddHours(-2)
  $heads = @()
  if (Test-Path $logFile) {
    foreach ($l in (Get-Content $logFile -Tail 300 -Encoding utf8)) {
      if ($l -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (ALERT|NOTE) \[(\d+)\] (?!PRICE)(.*?)(?: \| |$)') {
        if ([datetime]::ParseExact($matches[1], 'yyyy-MM-dd HH:mm:ss', $null) -ge $cut) { $heads += "- [$($matches[3])] $($matches[4])" }
      }
    }
  }
  $headTxt = if ($heads) { "Flagged news, last 2h:`n" + (($heads | Select-Object -Last 4) -join "`n") } else { 'No big headline flagged in the last 2h. Check X / news for the cause.' }
  $msg = "NQ is $word. $peerTxt($($s.note))`n`n$headTxt`n`nInformation only, not a trade signal."
  if ($s.name -eq 'ES') { $msg = $msg.Replace('NQ is', 'ES is') }

  if (-not $DryRun) { Write-Log "ALERT [9] PRICE: $title" }
  Write-Host "PRICE ALERT: $title`n$msg"
  if (-not $DryRun) {
    try {
      $cfg = Get-NtfyConfig
      $h = @{ Title = -join ($title.ToCharArray() | Where-Object { [int]$_ -lt 128 }); Priority = 'high'; Tags = $(if ($dir -eq 'down') { 'chart_with_downwards_trend' } else { 'chart_with_upwards_trend' }); Click = 'https://www.tradingview.com/chart/?symbol=CME_MINI%3ANQ1%21' }
      Invoke-RestMethod -Method Post -Uri "$($cfg.server)/$($cfg.topic)" -Body ([Text.Encoding]::UTF8.GetBytes($msg)) -Headers $h -ContentType 'text/plain; charset=utf-8' | Out-Null
    } catch { Write-Log "PUSH_ERROR: $($_.Exception.Message)" }
  }
  $state[$key] = [pscustomobject]@{ t = $nowUnix; pct = $hit.pct }
}
if (-not $DryRun) { ConvertTo-Json -InputObject ([pscustomobject]$state) | Out-File $stateFile -Encoding utf8 }
