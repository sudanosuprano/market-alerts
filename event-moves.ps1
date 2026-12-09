<#
  Historical NQ reaction to FOMC and NFP: the high-low range in the release window on past
  release days, from Yahoo's hourly NQ futures bars (about 2 years). Ranges are measured in %
  and turned into points at today's NQ price, so old moves scale to today's level.
  Writes data/event-moves.json for the dashboard countdown. Recomputed at most once a day.
  History, not a forecast.
#>
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. (Join-Path $root 'common.ps1')
$out = Join-Path $root 'data/event-moves.json'
if (-not $Force -and (Test-Fresh $out 720)) { return }

# Past decision days (2pm ET statement, 2:30pm press conference)
$fomcPast = '2024-12-18','2025-01-29','2025-03-19','2025-05-07','2025-06-18','2025-07-30','2025-09-17','2025-10-29','2025-12-10',
            '2026-01-28','2026-03-18','2026-04-29','2026-06-17','2026-07-29','2026-09-16','2026-10-28','2026-12-09'
# Past jobs-report days (8:30am ET). Oct 2025 was cancelled by the shutdown; later reports moved.
$nfpPast  = '2025-01-10','2025-02-07','2025-03-07','2025-04-04','2025-05-02','2025-06-06','2025-07-03','2025-08-01','2025-09-05',
            '2025-11-20','2025-12-16','2026-01-09','2026-02-11','2026-03-06','2026-04-03','2026-05-08','2026-06-05','2026-07-02',
            '2026-08-07','2026-09-04','2026-10-02','2026-11-06','2026-12-04'

$r = Invoke-RestMethod 'https://query1.finance.yahoo.com/v8/finance/chart/NQ=F?interval=1h&range=2y' -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' -TimeoutSec 30
$res = $r.chart.result[0]
$q = $res.indicators.quote[0]
$price = [double]$res.meta.regularMarketPrice
$bars = for ($i = 0; $i -lt $res.timestamp.Count; $i++) {
  if ($null -eq $q.high[$i] -or $null -eq $q.low[$i]) { continue }
  $ny = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::FromUnixTimeSeconds($res.timestamp[$i]), $tzNY)
  [pscustomobject]@{ day = $ny.ToString('yyyy-MM-dd'); hour = $ny.Hour; h = [double]$q.high[$i]; l = [double]$q.low[$i]; o = [double]$q.open[$i] }
}

function Get-Stats($days, $fromHour, $toHour, $label) {
  $moves = foreach ($d in $days) {
    $w = @($bars | Where-Object { $_.day -eq $d -and $_.hour -ge $fromHour -and $_.hour -lt $toHour })
    if ($w.Count -lt ($toHour - $fromHour)) { continue }   # missing bars: skip that day
    $hi = ($w | Measure-Object h -Maximum).Maximum; $lo = ($w | Measure-Object l -Minimum).Minimum
    [pscustomobject]@{ day = $d; pct = ($hi - $lo) / $w[0].o * 100 }
  }
  $p = @($moves | Sort-Object pct | ForEach-Object pct)
  if ($p.Count -lt 4) { return $null }
  $pick = { param($f) $p[[math]::Min($p.Count - 1, [math]::Floor($f * ($p.Count - 1) + 0.5))] }
  $pts = { param($pc) [int]([math]::Round($pc / 100 * $price / 5) * 5) }
  $last = $moves | Select-Object -Last 1
  [ordered]@{
    window = $label; n = $p.Count
    medianPts = & $pts (& $pick 0.5); lowPts = & $pts (& $pick 0.25); highPts = & $pts (& $pick 0.75); maxPts = & $pts $p[-1]
    lastDay = $last.day; lastPts = & $pts $last.pct
  }
}

$data = [ordered]@{
  updated = (Get-Date).ToUniversalTime().ToString('o')
  price = $price
  fomc = Get-Stats $fomcPast 14 16 '2pm-4pm ET (statement + press conference)'
  nfp  = Get-Stats $nfpPast 8 10 '8am-10am ET (release + NY open)'
  note = 'High-low range of NQ futures in that window on past release days, scaled to today''s price. History, not a forecast.'
}
[IO.File]::WriteAllText($out, ($data | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
Set-Stamp $out
$data | ConvertTo-Json -Depth 4
