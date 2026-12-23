# Called by "tauri build" and "tauri bundle" for every Windows file they sign (tauri.conf.json bundle.windows.signCommand).
# Signs through SignKeeper: "signctl sign" uses the Certum code-signing certificate ("Open Source Developer Viktor
# Lundgren", a SimplySign cloud certificate), SHA256 and timestamped, checks the result, and when SimplySign's login
# has ended it logs in again and retries by itself, so the build goes on instead of failing.
# Without SignKeeper it leaves files unsigned, so anyone can build, except in a release
# (EVERLOOKDB_REQUIRE_SIGNING=1, set by release-windows.ps1): there it stops at once and says what is missing.
# EVERLOOKDB_SKIP_SIGNING=1 leaves files unsigned even when SignKeeper is there (test builds).
# EVERLOOKDB_SIGN_LOG names a file that gets one line per call (release-windows.ps1 shows it when a build stops).
param([Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$Files)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'signkeeper.ps1')
$release = $env:EVERLOOKDB_REQUIRE_SIGNING -eq '1'

function Write-SignLog([string]$line) {
  if ($env:EVERLOOKDB_SIGN_LOG) { Add-Content -LiteralPath $env:EVERLOOKDB_SIGN_LOG -Value "$((Get-Date).ToString('HH:mm:ss')) $line" -Encoding UTF8 }
}

if ($env:EVERLOOKDB_SKIP_SIGNING -eq '1' -and -not $release) { Write-Host 'EVERLOOKDB_SKIP_SIGNING=1: leaving files unsigned.' -ForegroundColor Yellow; exit 0 }
$signctl = Find-Signctl
if (-not $signctl) {
  if ($release) {
    $line = "Signing failed: $(Get-SignctlMissingLine)"
    Write-SignLog $line
    Write-Host $line -ForegroundColor Red
    exit 1
  }
  Write-Host "SignKeeper isn't installed (no signctl.exe): leaving files unsigned." -ForegroundColor Yellow
  exit 0
}
$result = Invoke-SignctlSign -Signctl $signctl -Files $Files
if (-not $result.Ok) {
  $line = "Signing failed: $($Files -join ', '): $($result.Message) (signctl exit code $($result.ExitCode))"
  Write-SignLog $line
  Write-Host $line -ForegroundColor Red
  exit 1
}
foreach ($file in $Files) { Write-SignLog "Signed $file"; Write-Host "Signed $file" }
