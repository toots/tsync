# cloud-files §14: stops every tsync process of the programs folder. The installer
# runs it before replacing the programs and uninstall.ps1 before removing them.
param([Parameter(Mandatory)] [string] $ProgramDir)

Stop-Process -Name 'tsync-tray', 'tsync-panel' -Force -ErrorAction SilentlyContinue
$cli = Join-Path $ProgramDir 'tsync.exe'
if (Test-Path $cli) { & $cli stop 2>$null }

# tsync stop returns once the service stops answering, before its processes exit.
$programs = @('tsyncd.exe', 'tsync.exe') | ForEach-Object { Join-Path $ProgramDir $_ }
$running = @(Get-Process tsyncd, tsync -ErrorAction SilentlyContinue | Where-Object { $programs -contains $_.Path })
$running | Wait-Process -Timeout 30 -ErrorAction SilentlyContinue
$left = @($running | Where-Object { -not $_.HasExited })
if ($left) {
  # Ended through its task, the service is not restarted as a failure.
  Stop-ScheduledTask -TaskPath '\tsync\' -TaskName 'service' -ErrorAction SilentlyContinue
  $left | Where-Object { -not $_.HasExited } | Stop-Process -Force -ErrorAction SilentlyContinue
}
