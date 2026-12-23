# Tests of scripts\release-windows.ps1, sign.ps1 and signkeeper.ps1. Nothing real is used: a stand-in for SignKeeper's
# signctl (fakes\signctl-standin.js), for the tauri CLI, for cargo and for the GitHub CLI, in a throwaway git
# repository under %TEMP%. It never touches SimplySign, the certificate, the updater key or GitHub.
#   powershell -ExecutionPolicy Bypass -File scripts\tests\run.ps1       (Windows PowerShell 5.1)
#   pwsh -File scripts\tests\run.ps1                                     (PowerShell 7)
#   ... -Only mac        only the tests whose name contains "mac"
# Needs node, git and 7-Zip. Exit code 0 when every check passed.
param([string]$Only = '')
$ErrorActionPreference = 'Stop'
$scripts = Split-Path $PSScriptRoot -Parent
. (Join-Path $scripts 'signkeeper.ps1')
$fakes = Join-Path $PSScriptRoot 'fakes'
$shell = (Get-Process -Id $PID).Path
$standin = Join-Path $fakes 'signctl.cmd'
$work = Join-Path ([IO.Path]::GetTempPath()) "everlookdb-release-tests-$PID"
$script:checks = 0
$script:failed = New-Object System.Collections.Generic.List[string]
$script:test = ''

function Check([string]$what, $ok, [string]$detail = '') {
  $script:checks++
  if ($ok) { return }
  $script:failed.Add("$($script:test): $what")
  Write-Host "  FAILED: $what" -ForegroundColor Red
  if ($detail) { Write-Host ($detail -split '\r?\n' | ForEach-Object { "    | $_" } | Out-String).TrimEnd() }
}
function Test([string]$name, [scriptblock]$body) {
  if ($Only -and $name -notlike "*$Only*") { return }
  $script:test = $name
  Write-Host "- $name"
  try { & $body } catch { Check "no error: $($_.Exception.Message)" $false $_.ScriptStackTrace }
}

# A throwaway repository holding the three scripts, tagged v9.9.9, and what the stand-ins need.
function New-Sandbox {
  $box = Join-Path $work ([guid]::NewGuid().ToString('N').Substring(0, 8))
  $root = Join-Path $box 'repo'
  New-Item -ItemType Directory -Force (Join-Path $root 'scripts'), (Join-Path $root 'src-tauri') | Out-Null
  Copy-Item (Join-Path $scripts '*.ps1') (Join-Path $root 'scripts')
  [IO.File]::WriteAllText((Join-Path $root 'src-tauri\tauri.conf.json'), '{ "productName": "EverlookDB", "mainBinaryName": "everlookdb-uploader", "version": "9.9.9" }')
  [IO.File]::WriteAllText((Join-Path $root '.gitignore'), '/dist/')
  [IO.File]::WriteAllText((Join-Path $box 'test.key'), 'not a key')
  [IO.File]::WriteAllText((Join-Path $box 'test.key.password'), 'not a password')
  [IO.File]::WriteAllText((Join-Path $box 'gh.json'), '{ "release": false, "published": false, "assets": [], "runs": [], "calls": [] }')
  foreach ($a in @('init', '-q'), @('add', '-A'), @('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-q', '-m', 'test'), @('tag', 'v9.9.9')) {
    $r = Invoke-Limited -FilePath (Get-Command git -CommandType Application | Select-Object -First 1).Path -Arguments $a -Seconds 60 -Capture -WorkingDirectory $root
    if ($r.ExitCode -ne 0) { throw "git $($a -join ' ') failed: $($r.Output)" }
  }
  [pscustomobject]@{ Box = $box; Root = $root; Target = (Join-Path $box 'target'); Log = (Join-Path $box 'calls.log'); Gh = (Join-Path $box 'gh.json'); Key = (Join-Path $box 'test.key') }
}
function Get-Calls($box) {
  if (-not (Test-Path -LiteralPath $box.Log)) { return @() }
  @(Get-Content -LiteralPath $box.Log | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}
function Get-Gh($box) { Get-Content -LiteralPath $box.Gh -Raw | ConvertFrom-Json }
function Set-Gh($box, [string]$json) { [IO.File]::WriteAllText($box.Gh, $json) }

# Runs a script of the sandbox in a new PowerShell with the stand-ins first on PATH. $set: more environment variables.
function Invoke-Script($box, [string]$script, [string[]]$arguments = @(), [hashtable]$set = @{}, [int]$seconds = 180) {
  $vars = @{
    PATH = "$fakes;$env:PATH"; SIGNKEEPER_SIGNCTL = $standin; STANDIN_LOG = $box.Log; FAKE_LOG = $box.Log
    FAKE_TARGET = $box.Target; FAKE_GH_STATE = $box.Gh
    STANDIN_ENSURE = ''; STANDIN_ENSURE_SLEEP = ''; STANDIN_RUN_ENSURE = ''; STANDIN_SIGN_FAIL = ''; STANDIN_SIGN_FAIL_ONCE = ''
    STANDIN_PFX = ''; FAKE_COMPILE_FAILS = ''; EVERLOOKDB_REQUIRE_SIGNING = ''; EVERLOOKDB_SKIP_SIGNING = ''; EVERLOOKDB_SIGN_LOG = ''
  }
  foreach ($k in $set.Keys) { $vars[$k] = $set[$k] }
  $old = @{}
  foreach ($k in $vars.Keys) { $old[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $(if ($vars[$k] -eq '') { $null } else { $vars[$k] })) }
  try {
    Invoke-Limited -FilePath $shell -Arguments (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $box.Root "scripts\$script")) + $arguments) -Seconds $seconds -Capture -WorkingDirectory $box.Box
  } finally {
    foreach ($k in $old.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) }
  }
}
function Invoke-Release($box, [string[]]$arguments = @(), [hashtable]$set = @{}, [int]$seconds = 180) {
  Invoke-Script $box 'release-windows.ps1' (@('-KeyFile', $box.Key) + $arguments) $set $seconds
}

foreach ($tool in 'node', 'git') { if (-not (Get-Command $tool -CommandType Application -ErrorAction SilentlyContinue)) { throw "$tool is needed for these tests." } }
if (-not (Test-Path "$env:ProgramFiles\7-Zip\7z.exe")) { throw '7-Zip is needed for these tests (C:\Program Files\7-Zip\7z.exe).' }
New-Item -ItemType Directory -Force $work | Out-Null
try {
  Test 'helpers: command lines, time limit, finding signctl' {
    Check 'quoting' ((ConvertTo-CommandLine @('a', 'b c', 'd"e', 'C:\x y\', '', '--')) -ceq 'a "b c" "d\"e" "C:\x y\\" "" --')
    $r = Invoke-Limited -FilePath "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'echo one& echo two& exit 5') -Seconds 30 -Capture
    Check 'exit code and last line' ($r.ExitCode -eq 5 -and $r.LastLine -eq 'two' -and -not $r.TimedOut) ($r | Out-String)
    $r = Invoke-Limited -FilePath "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'echo closing line& echo a note 1>&2') -Seconds 30 -Capture
    Check 'the last line is the one on standard output; notes on standard error are kept in the output' ($r.LastLine -eq 'closing line' -and $r.Output -like '*a note*') ($r | Out-String)
    $r = Invoke-Limited -FilePath "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'echo only an error 1>&2& exit 3') -Seconds 30 -Capture
    Check 'with nothing on standard output, the last error line is the last line' ($r.ExitCode -eq 3 -and $r.LastLine -eq 'only an error') ($r | Out-String)
    $r = Invoke-Limited -FilePath "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'ping -n 60 127.0.0.1 >nul') -Seconds 2 -Capture
    Check 'a program over its limit is stopped' ($r.TimedOut -and $null -eq $r.ExitCode -and $r.Seconds -lt 20) ($r | Out-String)
    $r = Invoke-Limited -FilePath "$env:SystemRoot\System32\cmd.exe" -Arguments @('/d', '/c', 'set /p x=answer: & echo after') -Seconds 20 -Capture
    Check 'a program that asks a question gets no answer and goes on' ($r.ExitCode -eq 0 -and -not $r.TimedOut -and $r.LastLine -like '*after') ($r | Out-String)
    $old = $env:SIGNKEEPER_SIGNCTL
    try {
      $env:SIGNKEEPER_SIGNCTL = 'none'; Check 'none means not installed' ($null -eq (Find-Signctl))
      $env:SIGNKEEPER_SIGNCTL = Join-Path $work 'no-such-signctl.exe'; Check 'a file that is not there means not installed' ($null -eq (Find-Signctl))
      $env:SIGNKEEPER_SIGNCTL = $standin; Check 'the named file is used' ((Find-Signctl) -eq $standin)
    } finally { $env:SIGNKEEPER_SIGNCTL = $old }
  }

  Test 'signature check: valid, right signer, timestamp' {
    $node = (Get-Command node -CommandType Application | Select-Object -First 1).Path
    $real = Get-AuthenticodeSignature -LiteralPath $node
    if ("$($real.Status)" -ne 'Valid' -or -not $real.TimeStamperCertificate) { Write-Host '  (node.exe has no valid timestamped signature here: skipped)' -ForegroundColor Yellow; return }
    $signer = $real.SignerCertificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    Check 'a valid, timestamped file of the expected signer passes' ($null -eq (Get-SignatureProblem -Path $node -Subject $signer))
    Check 'another signer is refused' ((Get-SignatureProblem -Path $node) -like "*is signed by '*', expected 'Open Source Developer Viktor Lundgren'.")
    Check 'a signer whose name only contains the expected one is refused' ((Get-SignatureProblem -Path $node -Subject $signer.Substring(0, $signer.Length - 1)) -like '*is signed by*')
    $changed = Join-Path $work 'changed.exe'
    Copy-Item -LiteralPath $node -Destination $changed
    $bytes = [IO.File]::ReadAllBytes($changed); $at = [int]($bytes.Length / 2); $bytes[$at] = $bytes[$at] -bxor 1; [IO.File]::WriteAllBytes($changed, $bytes)
    Check 'a file changed after signing is refused' ((Get-SignatureProblem -Path $changed -Subject $signer) -like "*isn't validly signed (HashMismatch*")
    $plain = Join-Path $work 'plain.ps1'
    Set-Content -LiteralPath $plain -Value '# not signed'
    Check 'an unsigned file is refused' ((Get-SignatureProblem -Path $plain -Subject $signer) -like "*isn't validly signed (NotSigned*")
    $noStamp = { param($p) [pscustomobject]@{ Status = 'Valid'; SignerCertificate = $real.SignerCertificate; TimeStamperCertificate = $null } }.GetNewClosure()
    Check 'a signature without a timestamp is refused' ((Get-SignatureProblem -Path $node -Subject $signer -GetSignature $noStamp) -like '*has no timestamp*')
    Check 'a missing file is refused' ((Get-SignatureProblem -Path (Join-Path $work 'nothing.exe')) -like '*is missing.')
  }

  Test 'sign.ps1: without SignKeeper it stops at once in a release, and leaves files unsigned otherwise' {
    $box = New-Sandbox
    $file = Join-Path $box.Box 'app.exe'; Set-Content -LiteralPath $file -Value 'x'
    $r = Invoke-Script $box 'sign.ps1' @($file) @{ SIGNKEEPER_SIGNCTL = 'none'; EVERLOOKDB_REQUIRE_SIGNING = '1' } 30
    Check 'release: exit 1, says what is missing, within seconds' ($r.ExitCode -eq 1 -and $r.Output -like "*SignKeeper isn't installed*signctl.exe*" -and $r.Seconds -lt 15) $r.Output
    $r = Invoke-Script $box 'sign.ps1' @($file) @{ SIGNKEEPER_SIGNCTL = 'none' } 30
    Check 'no release: exit 0, unsigned' ($r.ExitCode -eq 0 -and $r.Output -like '*leaving files unsigned*') $r.Output
    $r = Invoke-Script $box 'sign.ps1' @($file) @{ EVERLOOKDB_SKIP_SIGNING = '1' } 30
    Check 'EVERLOOKDB_SKIP_SIGNING=1: exit 0 and signctl is not called' ($r.ExitCode -eq 0 -and @(Get-Calls $box).Count -eq 0) $r.Output
  }

  Test 'sign.ps1: signs through signctl, and a refused signature fails with the reason' {
    $box = New-Sandbox
    $file = Join-Path $box.Box 'my app.exe'; Set-Content -LiteralPath $file -Value 'x'
    $signLog = Join-Path $box.Box 'sign.log'
    $r = Invoke-Script $box 'sign.ps1' @($file) @{ EVERLOOKDB_REQUIRE_SIGNING = '1'; EVERLOOKDB_SIGN_LOG = $signLog } 60
    $calls = @(Get-Calls $box)
    Check 'exit 0 and "signctl sign <file>" was called with the whole path' ($r.ExitCode -eq 0 -and $calls.Count -eq 1 -and $calls[0].command -eq 'sign' -and $calls[0].file -eq $file) ($r.Output + (Get-Content $box.Log -Raw))
    $r = Invoke-Script $box 'sign.ps1' @($file) @{ STANDIN_SIGN_FAIL = '.'; EVERLOOKDB_SIGN_LOG = $signLog } 60
    Check 'exit 1 with the reason signctl gave and its exit code' ($r.ExitCode -eq 1 -and $r.Output -like '*Signing failed:*the login ended*signctl exit code 18*') $r.Output
    Check 'the reason is in the sign log' ((Get-Content -LiteralPath $signLog -Raw) -like '*Signed*Signing failed:*login ended*')
  }

  Test 'release: SignKeeper not installed stops at once and builds nothing' {
    $box = New-Sandbox
    $r = Invoke-Release $box @('-NoUpload') @{ SIGNKEEPER_SIGNCTL = 'none' } 60
    Check 'exit 1 within seconds' ($r.ExitCode -eq 1 -and $r.Seconds -lt 20) $r.Output
    Check 'says what is missing' ($r.Output -like "*Release stopped: SignKeeper isn't installed*signctl.exe*Nothing was built.*") $r.Output
    Check 'nothing was started' (@(Get-Calls $box).Count -eq 0)
  }

  Test 'release: "signctl ensure" comes first; when it fails nothing is built' {
    $box = New-Sandbox
    $r = Invoke-Release $box @('-NoUpload') @{ STANDIN_ENSURE = '10' } 60
    $calls = @(Get-Calls $box)
    Check 'exit 1 with the reason signctl gave' ($r.ExitCode -eq 1 -and $r.Output -like "*Release stopped: code signing isn't ready: Certum refused the login. (signctl exit code 10). Nothing was built.*") $r.Output
    Check 'only ensure was called' ($calls.Count -eq 1 -and $calls[0].command -eq 'ensure') ($calls | Out-String)
  }

  Test 'release: a signctl that does not answer is stopped at the limit' {
    $box = New-Sandbox
    $r = Invoke-Release $box @('-NoUpload', '-EnsureSeconds', '3') @{ STANDIN_ENSURE_SLEEP = '90' } 60
    Check 'exit 1 soon after the limit' ($r.ExitCode -eq 1 -and $r.Seconds -lt 30) "$($r.Seconds) s"
    Check 'says so' ($r.Output -like "*signctl ensure didn't answer within 3 s and was stopped*Nothing was built.*") $r.Output
    Check 'nothing was built' (@(Get-Calls $box | Where-Object tool -eq 'tauri').Count -eq 0)
  }

  Test 'release: when "signctl run" cannot log in, the build is not started' {
    $box = New-Sandbox
    $r = Invoke-Release $box @('-NoUpload') @{ STANDIN_RUN_ENSURE = '13' } 60
    Check 'exit 1, the reason, nothing built' ($r.ExitCode -eq 1 -and $r.Output -like "*the build was not started: Certum or the network can't be reached (signctl run, exit code 13*Nothing was built.*") $r.Output
    Check 'tauri was not called' (@(Get-Calls $box | Where-Object tool -eq 'tauri').Count -eq 0)
  }

  Test 'release: order of the steps, and the signature check refuses what the stand-in "signed"' {
    $box = New-Sandbox
    $r = Invoke-Release $box @('-NoUpload')
    $calls = @(Get-Calls $box)
    $order = ($calls | ForEach-Object { if ($_.tool -eq 'signctl') { "signctl $($_.command)" } else { "tauri $($_.command)" } }) -join ', '
    Check 'ensure, run, compile, package, sign the app, sign the installer' ($order -eq 'signctl ensure, signctl run, tauri build, tauri bundle, signctl sign, signctl sign, tauri bundle') $order
    $signed = @($calls | Where-Object { $_.command -eq 'sign' } | ForEach-Object { Split-Path $_.file -Leaf })
    Check 'the app first, then the installer' (($signed -join ', ') -eq 'everlookdb-uploader.exe, EverlookDB_9.9.9_x64-setup.exe') ($signed -join ', ')
    $bundle = $calls | Where-Object { $_.tool -eq 'tauri' -and $_.command -eq 'bundle' } | Select-Object -First 1
    Check 'packaging ran as a release with the updater key' ($bundle.requireSigning -eq '1' -and $bundle.key -eq $true) ($bundle | Out-String)
    Check 'the unsigned installer is refused and nothing is uploaded' ($r.ExitCode -eq 1 -and $r.Output -like "*Release stopped:*EverlookDB_9.9.9_x64-setup.exe isn't validly signed (NotSigned*Nothing was uploaded.*") $r.Output
    Check 'GitHub was not touched' (@((Get-Gh $box).calls).Count -eq 0)
    Check 'nothing was copied to dist' (-not (Test-Path (Join-Path $box.Root 'dist\EverlookDB-Uploader_9.9.9_x64-setup.exe')))
  }

  Test 'release: a refused signature keeps the compiled app, and the next run continues at packaging' {
    $box = New-Sandbox
    $once = Join-Path $box.Box 'failed-once'
    $r = Invoke-Release $box @('-NoUpload') @{ STANDIN_SIGN_FAIL = 'setup'; STANDIN_SIGN_FAIL_ONCE = $once }
    Check 'first run: exit 1 with the reason and what to do' ($r.ExitCode -eq 1 -and $r.Output -like '*Release stopped: Signing failed:*x64-setup.exe*the login ended*The compiled app is kept: run the same command again*') $r.Output
    $first = @(Get-Calls $box)
    $built = $first | Where-Object { $_.tool -eq 'tauri' -and $_.command -eq 'build' } | Select-Object -First 1
    $changed = Get-Sha256 (Join-Path $box.Target 'release\everlookdb-uploader.exe')
    Check 'the stopped packaging left the app exe changed, as tauri does' ($changed -ne $built.exe)
    $r = Invoke-Release $box @('-NoUpload') @{ STANDIN_SIGN_FAIL = 'setup'; STANDIN_SIGN_FAIL_ONCE = $once }
    $all = @(Get-Calls $box)
    Check 'second run: not compiled again' (@($all | Where-Object { $_.tool -eq 'tauri' -and $_.command -eq 'build' }).Count -eq 1 -and $r.Output -like '*is kept: not compiling again*') $r.Output
    $bundles = @($all | Where-Object { $_.tool -eq 'tauri' -and $_.command -eq 'bundle' -and $_.exe })
    Check 'second run: packaged again, from the app exe as it was compiled' ($bundles.Count -eq 2 -and $bundles[1].exe -eq $built.exe) ($bundles | Out-String)
    Check 'second run: every signature was made, and it went on to the signature check' ($r.Output -like "*isn't validly signed (NotSigned*") $r.Output
  }

  Test 'release: a new commit is compiled again; a failed compile is not a signing problem' {
    $box = New-Sandbox
    $null = Invoke-Release $box @('-NoUpload')
    Add-Content -LiteralPath (Join-Path $box.Root 'src-tauri\tauri.conf.json') -Value ' '
    $git = (Get-Command git -CommandType Application | Select-Object -First 1).Path
    foreach ($a in @('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-q', '-am', 'change'), @('tag', '-f', 'v9.9.9')) { $null = Invoke-Limited -FilePath $git -Arguments $a -Seconds 60 -Capture -WorkingDirectory $box.Root }
    $r = Invoke-Release $box @('-NoUpload')
    Check 'compiled twice' (@(Get-Calls $box | Where-Object { $_.tool -eq 'tauri' -and $_.command -eq 'build' }).Count -eq 2) $r.Output
    $r = Invoke-Release (New-Sandbox) @('-NoUpload') @{ FAKE_COMPILE_FAILS = '1' }
    Check 'exit 1, named as a compile failure' ($r.ExitCode -eq 1 -and $r.Output -like '*Release stopped: compiling failed*not a signing problem*') $r.Output
  }

  Test 'release: without a tag on HEAD it stops before logging in' {
    $box = New-Sandbox
    $git = (Get-Command git -CommandType Application | Select-Object -First 1).Path
    $null = Invoke-Limited -FilePath $git -Arguments @('tag', '-d', 'v9.9.9') -Seconds 60 -Capture -WorkingDirectory $box.Root
    $r = Invoke-Release $box @('-NoUpload')
    Check 'exit 1 and no signctl call' ($r.ExitCode -eq 1 -and $r.Output -like "*HEAD isn't tagged v9.9.9*" -and @(Get-Calls $box).Count -eq 0) $r.Output
  }

  $winFiles = '"EverlookDB-Uploader_9.9.9_x64-setup.exe", "EverlookDB-Uploader_9.9.9_x64-setup.exe.sig", "EverlookDB-Uploader-windows.exe"'
  Test 'mac: waits for the Mac job, then latest.json has every platform and the release is published' {
    $box = New-Sandbox
    Set-Gh $box "{ ""release"": true, ""published"": false, ""assets"": [$winFiles], ""runs"": [{ ""status"": ""in_progress"", ""conclusion"": """", ""url"": ""https://example.invalid/run/1"" }], ""macAfter"": 3, ""calls"": [] }"
    $r = Invoke-Release $box @('-LatestOnly', '-MacPollSeconds', '1')
    $state = Get-Gh $box
    $latest = Get-Content -LiteralPath (Join-Path $box.Root 'dist\latest.json') -Raw | ConvertFrom-Json
    Check 'exit 0 and published' ($r.ExitCode -eq 0 -and $state.published -eq $true -and $r.Output -like '*Published v9.9.9*') $r.Output
    Check 'it waited' ($r.Output -like '*Waiting for the Mac job*')
    Check 'latest.json: Windows and both Mac entries, pointing at the release' ($latest.version -eq '9.9.9' -and $latest.platforms.'windows-x86_64'.url -like '*/v9.9.9/EverlookDB-Uploader_9.9.9_x64-setup.exe' -and $latest.platforms.'darwin-aarch64'.url -like '*_universal.app.tar.gz' -and $latest.platforms.'darwin-x86_64'.signature -like 'signature of*') (Get-Content (Join-Path $box.Root 'dist\latest.json') -Raw)
    Check 'latest.json was uploaded' ($state.assets -contains 'latest.json')
    Check 'no signing and no build in this mode' (@(Get-Calls $box).Count -eq 0)
  }

  Test 'mac: a failed Mac job ends the wait at once; the release stays a draft' {
    $box = New-Sandbox
    Set-Gh $box "{ ""release"": true, ""published"": false, ""assets"": [$winFiles], ""runs"": [{ ""status"": ""completed"", ""conclusion"": ""failure"", ""url"": ""https://example.invalid/run/2"" }], ""calls"": [] }"
    $r = Invoke-Release $box @('-LatestOnly', '-MacPollSeconds', '1')
    $latest = Get-Content -LiteralPath (Join-Path $box.Root 'dist\latest.json') -Raw | ConvertFrom-Json
    Check 'exit 3, says the job failed and where' ($r.ExitCode -eq 3 -and $r.Output -like '*The Mac job failed: https://example.invalid/run/2*-LatestOnly*' -and $r.Seconds -lt 30) $r.Output
    Check 'not published, latest.json lists Windows only' ((Get-Gh $box).published -eq $false -and $latest.platforms.'windows-x86_64' -and -not $latest.platforms.'darwin-aarch64')
  }

  Test 'mac: the wait has a limit; a job without updater files and a job that never started are named' {
    $box = New-Sandbox
    Set-Gh $box "{ ""release"": true, ""published"": false, ""assets"": [$winFiles], ""runs"": [{ ""status"": ""in_progress"", ""conclusion"": """", ""url"": ""https://example.invalid/run/3"" }], ""calls"": [] }"
    $r = Invoke-Release $box @('-LatestOnly', '-MacPollSeconds', '1', '-MacWaitMinutes', '0.05')
    Check 'time limit: exit 3 after the wait' ($r.ExitCode -eq 3 -and $r.Output -like '*were not on the release after 0.05 minutes*-LatestOnly*' -and $r.Seconds -lt 40) $r.Output
    $box = New-Sandbox
    Set-Gh $box "{ ""release"": true, ""published"": false, ""assets"": [$winFiles, ""EverlookDB-Uploader_9.9.9_universal.dmg""], ""runs"": [{ ""status"": ""completed"", ""conclusion"": ""success"", ""url"": ""https://example.invalid/run/4"" }], ""calls"": [] }"
    $r = Invoke-Release $box @('-LatestOnly', '-MacPollSeconds', '1')
    Check 'no updater files: exit 3, named' ($r.ExitCode -eq 3 -and $r.Output -like '*finished without updater files*') $r.Output
    $box = New-Sandbox
    Set-Gh $box "{ ""release"": true, ""published"": false, ""assets"": [$winFiles], ""runs"": [], ""calls"": [] }"
    $r = Invoke-Release $box @('-LatestOnly', '-MacPollSeconds', '1', '-MacWaitMinutes', '0.05')
    Check 'no job: exit 3, named' ($r.ExitCode -eq 3 -and $r.Output -like '*No Mac job has started for v9.9.9*') $r.Output
    $box = New-Sandbox
    Set-Gh $box "{ ""release"": true, ""published"": false, ""assets"": [$winFiles], ""runs"": [], ""calls"": [] }"
    $r = Invoke-Release $box @('-LatestOnly', '-MacWaitMinutes', '0')
    Check '-MacWaitMinutes 0 does not wait' ($r.ExitCode -eq 3 -and $r.Seconds -lt 20 -and $r.Output -notlike '*Waiting for the Mac job*') $r.Output
  }
} finally {
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
if ($script:failed.Count) {
  Write-Host "$($script:failed.Count) of $($script:checks) checks failed:" -ForegroundColor Red
  $script:failed | ForEach-Object { Write-Host "  $_" }
  exit 1
}
Write-Host "All $($script:checks) checks passed." -ForegroundColor Green
exit 0
