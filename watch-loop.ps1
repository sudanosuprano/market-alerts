# Runs the news watcher every few minutes for most of a GitHub Actions job (max 6h),
# because GitHub's own "every 10 minutes" schedule can slip to every 2 hours.
# Saves state (commit + push) whenever an alert or note is logged, and at least every 30 min.
param(
  [int]$Minutes = 340,
  [int]$EverySeconds = 180
)
$root = $PSScriptRoot
$log = Join-Path $root 'data/news-log.txt'
$end = (Get-Date).AddMinutes($Minutes)
$lastSave = Get-Date

function Save-State {
  bash (Join-Path $root '.github/save-state.sh') 'news update'
  $script:lastSave = Get-Date
}

while ((Get-Date) -lt $end) {
  $started = Get-Date
  $before = if (Test-Path $log) { (Get-Item $log).Length } else { 0 }
  try { & (Join-Path $root 'news-watch.ps1') } catch { Write-Host "watch error: $($_.Exception.Message)" }
  try { & (Join-Path $root 'price-watch.ps1') } catch { Write-Host "price error: $($_.Exception.Message)" }
  $added = ''
  if ((Test-Path $log) -and (Get-Item $log).Length -gt $before) {
    $fs = [IO.File]::OpenRead($log); $fs.Position = $before
    $added = (New-Object IO.StreamReader($fs)).ReadToEnd(); $fs.Close()
    Write-Host $added.TrimEnd()
  }
  if ($added -match ' (ALERT|NOTE) ' -or ((Get-Date) - $lastSave).TotalMinutes -ge 30) { Save-State }
  $wait = $EverySeconds - ((Get-Date) - $started).TotalSeconds
  if ($wait -gt 0) { Start-Sleep -Seconds ([int]$wait) }
}
Save-State
# Tell the workflow to start the next loop straight away
New-Item -ItemType File -Force (Join-Path $root 'data/claude-work/relaunch') | Out-Null
