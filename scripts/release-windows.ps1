# Windows release, run on the owner's PC (the code-signing certificate is a SimplySign cloud certificate that only
# works while SimplySign Desktop is logged in, so this can't run in CI). One command does the whole release:
#   1. bump "version" in src-tauri/tauri.conf.json and src-tauri/Cargo.toml, commit, tag vX.Y.Z, push the tag
#      (that starts the macOS build in GitHub Actions, which uploads the Mac files to the same release)
#   2. run:  powershell -ExecutionPolicy Bypass -File scripts\release-windows.ps1
#   3. copy dist\latest.json to https://everlookdb.com/uploader/latest.json (installed apps check that file)
#
# What step 2 does, in this order:
#   - checks that cost nothing (SignKeeper installed, updater key, tag, 7-Zip); anything missing stops it at once
#   - "signctl ensure": SignKeeper logs SimplySign Desktop in and makes a real test signature, before anything slow.
#     When that fails the release stops here, within 3.5 minutes, with the reason
#   - the build, inside "signctl run", which renews the login while the build runs:
#       compile ("tauri build --no-bundle"), then package and sign ("tauri bundle": the app, the uninstaller, the
#       installer, then the updater signature over the signed installer). scripts/sign.ps1 signs each file with
#       "signctl sign", which logs in again and retries by itself
#   - checks the installer and the app inside it: signature valid, signed by our certificate, timestamped
#   - uploads to the GitHub release, waits for the Mac job (-MacWaitMinutes, default 40), writes latest.json with
#     both platforms and publishes the release
# If packaging or signing stops, the compiled app is kept: run the same command again and it continues at the
# packaging and signing step without compiling (it compiles again only when the commit changed).
# The release stays a draft until it has both the Windows and the Mac files. -LatestOnly only does the last part
# again (wait for the Mac files, latest.json, publish), for when the Mac job took longer than the wait.
# Exit codes: 0 done; 1 stopped (the last lines say why); 3 the Windows files are up, the Mac files are not there yet.
param(
  [switch]$LatestOnly,  # only rebuild latest.json from the files already on the release
  [switch]$NoUpload,    # build and sign, but don't touch the GitHub release
  [string]$KeyFile = 'D:\Development_Projects\devkeys\everlookdb-uploader-updater.key',
  [double]$MacWaitMinutes = 40,  # how long to wait for the Mac job's files; 0: don't wait
  [int]$MacPollSeconds = 30,
  [int]$EnsureSeconds = 210,   # this script's limit for "signctl ensure" (signctl's own is 180 s)
  [int]$BuildMinutes = 60,     # limit for the whole build inside "signctl run"
  # Internal: release-windows.ps1 starts itself with -Stage build inside "signctl run".
  [ValidateSet('', 'build')][string]$Stage = '',
  [string]$StageMarker = ''
)
$ErrorActionPreference = 'Stop'
# Nothing may wait for a person: gh and git fail instead of asking.
$env:GH_PROMPT_DISABLED = '1'
$env:GIT_TERMINAL_PROMPT = '0'
. (Join-Path $PSScriptRoot 'signkeeper.ps1')
$Repo = 'quikmn/everlookdb-uploader'
$Root = Split-Path $PSScriptRoot -Parent
Set-Location $Root
$Conf = Get-Content src-tauri\tauri.conf.json -Raw | ConvertFrom-Json
$Version = $Conf.version
$Tag = "v$Version"
$Dist = Join-Path $Root 'dist'
New-Item -ItemType Directory -Force $Dist | Out-Null
$WinAsset = "EverlookDB-Uploader_${Version}_x64-setup.exe"
$MacAsset = "EverlookDB-Uploader_${Version}_universal.app.tar.gz"
$Download = "https://github.com/$Repo/releases/download/$Tag"
$Tauri = @('--yes', '@tauri-apps/cli@2')

function Stop-Release([string]$message, [int]$code = 1) {
  Write-Host ''
  Write-Host "Release stopped: $message" -ForegroundColor Red
  exit $code
}
function Step([string]$text) { Write-Host ''; Write-Host "== $text" -ForegroundColor Cyan }

# gh with a time limit, its output as lines; ExitCode $null when it was stopped at the limit.
function Invoke-Gh([string[]]$arguments, [int]$seconds = 120) {
  $gh = (Get-Command gh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Path
  $r = Invoke-Limited -FilePath $gh -Arguments $arguments -Seconds $seconds -Capture
  [pscustomobject]@{ ExitCode = $r.ExitCode; Lines = @($r.Output -split '\r?\n' | Where-Object { $_.Trim() }); Output = $r.Output }
}

# Cargo's output folder: CARGO_TARGET_DIR or a target-dir setting when there is one, else src-tauri\target.
function Get-TargetDir {
  $cargo = Get-Command cargo -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cargo) {
    $r = Invoke-Limited -FilePath $cargo.Path -Arguments @('metadata', '--no-deps', '--format-version', '1', '--offline', '--manifest-path', (Join-Path $Root 'src-tauri\Cargo.toml')) -Seconds 60 -Capture
    if ($r.ExitCode -eq 0) {
      $line = $r.Output -split '\r?\n' | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -First 1
      try { $dir = ($line | ConvertFrom-Json).target_directory } catch { $dir = $null }
      if ($dir) { return $dir }
    }
  }
  if ($env:CARGO_TARGET_DIR) { return $env:CARGO_TARGET_DIR }
  Join-Path $Root 'src-tauri\target'
}
function Get-Head { (& git rev-parse HEAD).Trim() }
function Test-TreeClean { -not (& git status --porcelain --untracked-files=no) }

# -- The build stage: runs inside "signctl run" (started below). Exit 0 built and signed; 31 compiling failed;
#    32 packaging or signing failed (the compiled app is kept); 33 something this stage needs is missing. --
if ($Stage -eq 'build') {
  if ($StageMarker) { Set-Content -LiteralPath $StageMarker -Value 'started' -Encoding ASCII }
  $npx = Get-Command npx -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $npx) { Write-Host "npx (Node.js) isn't on PATH." -ForegroundColor Red; exit 33 }
  $release = Join-Path (Get-TargetDir) 'release'
  $exe = Join-Path $release "$($Conf.mainBinaryName).exe"
  $keep = Join-Path $release '.everlookdb-release'
  $kept = Join-Path $keep "$($Conf.mainBinaryName).exe"
  $stampFile = Join-Path $keep 'compiled.json'
  $head = Get-Head
  $clean = Test-TreeClean
  $env:EVERLOOKDB_REQUIRE_SIGNING = '1'

  # Compile, unless the app compiled from this same commit is still here (a run that stopped at packaging or signing).
  $stamp = $null
  if (Test-Path -LiteralPath $stampFile) { try { $stamp = Get-Content -LiteralPath $stampFile -Raw | ConvertFrom-Json } catch { $stamp = $null } }
  $reuse = $stamp -and $clean -and $stamp.commit -eq $head -and $stamp.version -eq $Version -and (Test-Path -LiteralPath $kept) -and
    ((Get-Sha256 $kept) -eq $stamp.sha256)
  if ($reuse) {
    Step "The app compiled from $($head.Substring(0, 12)) on $($stamp.time) is kept: not compiling again"
  } else {
    Step 'Compiling (tauri build --no-bundle)'
    Remove-Item -LiteralPath $stampFile -ErrorAction SilentlyContinue
    & $npx.Path @Tauri build --no-bundle
    if ($LASTEXITCODE -ne 0) { Write-Host "Compiling failed (tauri build --no-bundle, exit code $LASTEXITCODE)." -ForegroundColor Red; exit 31 }
    if (-not (Test-Path -LiteralPath $exe)) { Write-Host "Compiling ended without $exe." -ForegroundColor Red; exit 31 }
    # The compiled app, unsigned, as packaging needs it. Packaging changes and signs $exe and puts the unsigned one
    # back only when it finishes, so each packaging run starts from this copy.
    New-Item -ItemType Directory -Force $keep | Out-Null
    Copy-Item -LiteralPath $exe -Destination $kept -Force
    if ($clean) {
      $stamp = [ordered]@{ commit = $head; version = $Version; sha256 = (Get-Sha256 $kept); time = (Get-Date).ToString('yyyy-MM-dd HH:mm') }
      [IO.File]::WriteAllText($stampFile, ($stamp | ConvertTo-Json))
    } else {
      Write-Host 'The working tree has changes that are not committed: this build is not kept for a later run.' -ForegroundColor Yellow
    }
  }

  Step 'Packaging and signing (tauri bundle: app, uninstaller, installer, updater signature)'
  $now = if (Test-Path -LiteralPath $exe) { (Get-Sha256 $exe) } else { '' }
  if ($now -ne (Get-Sha256 $kept)) { Copy-Item -LiteralPath $kept -Destination $exe -Force }
  Get-ChildItem (Join-Path $release 'bundle\nsis') -Filter "*_${Version}_x64-setup.exe*" -ErrorAction SilentlyContinue | Remove-Item -Force
  $env:TAURI_SIGNING_PRIVATE_KEY = $KeyFile
  $env:TAURI_SIGNING_PRIVATE_KEY_PASSWORD = (Get-Content "$KeyFile.password" -Raw).Trim()
  try {
    & $npx.Path @Tauri bundle --bundles nsis
    $code = $LASTEXITCODE
  } finally {
    Remove-Item Env:TAURI_SIGNING_PRIVATE_KEY, Env:TAURI_SIGNING_PRIVATE_KEY_PASSWORD -ErrorAction SilentlyContinue
  }
  if ($code -ne 0) { Write-Host "Packaging or signing failed (tauri bundle, exit code $code)." -ForegroundColor Red; exit 32 }
  exit 0
}

if (-not $LatestOnly) {
  # -- Checks that cost nothing, before anything else --
  Step "Checking $Tag"
  $signctl = Find-Signctl
  if (-not $signctl) { Stop-Release "$(Get-SignctlMissingLine) Nothing was built." }
  if (-not (Test-Path $KeyFile) -or -not (Test-Path "$KeyFile.password")) { Stop-Release "the updater key or its .password file is missing: $KeyFile" }
  foreach ($tool in 'git', 'npx', 'cargo') {
    if (-not (Get-Command $tool -CommandType Application -ErrorAction SilentlyContinue)) { Stop-Release "$tool isn't installed or not on PATH." }
  }
  if (-not $NoUpload -and -not (Get-Command gh -CommandType Application -ErrorAction SilentlyContinue)) { Stop-Release "gh (the GitHub CLI) isn't installed or not on PATH." }
  $sevenZip = @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
  if (-not $sevenZip) { Stop-Release "7-Zip isn't installed (C:\Program Files\7-Zip\7z.exe): it unpacks the installer to check the signature of the app inside." }
  if ((git tag --points-at HEAD) -notcontains $Tag) { Stop-Release "HEAD isn't tagged $Tag. Tag and push it first." }

  # -- SimplySign: logged in and signing, before anything slow --
  Step 'Checking code signing (signctl ensure: logs SimplySign in when needed, then a real test signature)'
  $ensure = Invoke-SignctlEnsure -Signctl $signctl -LimitSeconds $EnsureSeconds
  if (-not $ensure.Ok) { Stop-Release "code signing isn't ready: $($ensure.Message) (signctl exit code $($ensure.ExitCode)). Nothing was built." }
  Write-Host $ensure.Message

  # -- Build and sign, inside "signctl run" (it keeps the login alive while the build runs) --
  $signLog = Join-Path ([IO.Path]::GetTempPath()) "everlookdb-sign-$Version-$PID.log"
  $marker = Join-Path ([IO.Path]::GetTempPath()) "everlookdb-build-$Version-$PID.started"
  Remove-Item -LiteralPath $signLog, $marker -ErrorAction SilentlyContinue
  $env:EVERLOOKDB_SIGN_LOG = $signLog
  $shell = (Get-Process -Id $PID).Path
  $runArguments = @('run', '--', $shell, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Stage', 'build', '-StageMarker', $marker, '-KeyFile', $KeyFile)
  $run = Invoke-Limited -FilePath $signctl -Arguments $runArguments -Seconds ($BuildMinutes * 60)
  Remove-Item Env:EVERLOOKDB_SIGN_LOG -ErrorAction SilentlyContinue
  $started = Test-Path -LiteralPath $marker
  Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue
  $signLines = @(if (Test-Path -LiteralPath $signLog) { Get-Content -LiteralPath $signLog })
  Remove-Item -LiteralPath $signLog -ErrorAction SilentlyContinue
  $failedSign = "$($signLines | Where-Object { $_ -match 'Signing failed' } | Select-Object -Last 1)" -replace '^\S+ ', ''
  $again = 'The compiled app is kept: run the same command again and it continues at the packaging and signing step, without compiling.'
  if ($run.TimedOut) { Stop-Release "the build didn't finish within $BuildMinutes minutes and was stopped.$(if ($started) { " $again" })" }
  if (-not $started) { Stop-Release "code signing isn't ready, so the build was not started: $(Get-SignctlMeaning $run.ExitCode) (signctl run, exit code $($run.ExitCode); its own lines are above). Nothing was built." }
  switch ($run.ExitCode) {
    0 { }
    31 { Stop-Release 'compiling failed (see above). This is not a signing problem.' }
    32 {
      if ($failedSign) { Stop-Release "$failedSign $again" }
      Stop-Release "packaging failed (tauri bundle, see above); no signature was refused. $again"
    }
    33 { Stop-Release 'the build could not start (see above).' }
    default { Stop-Release "the build ended with exit code $($run.ExitCode) (see above). $again" }
  }

  # -- Check what was built: the installer and the app inside it --
  Step 'Checking signatures'
  $setup = Get-ChildItem (Join-Path (Get-TargetDir) 'release\bundle\nsis') -Filter '*_x64-setup.exe' -ErrorAction SilentlyContinue | Where-Object Name -like "*_${Version}_*" | Select-Object -First 1
  if (-not $setup) { Stop-Release "no installer was built. $again" }
  $updaterSig = "$($setup.FullName).sig"
  if (-not (Test-Path -LiteralPath $updaterSig) -or -not (Get-Item -LiteralPath $updaterSig).Length) { Stop-Release "the updater signature $updaterSig is missing. $again" }
  # The updater signature covers the installer's bytes, so it must be made after the installer was signed.
  if ((Get-Item -LiteralPath $updaterSig).LastWriteTimeUtc -lt $setup.LastWriteTimeUtc) { Stop-Release "the updater signature is older than the installer, so it doesn't cover the signed file. $again" }
  # Not target\release\everlookdb-uploader.exe: tauri signs that file before packaging it, then puts the unsigned one
  # back. The copy that ships is the one inside the installer (and the uninstaller next to it, where 7-Zip shows it).
  $check = @($setup.FullName)
  $unpacked = Join-Path $env:TEMP "everlookdb-setup-check-$PID"
  Remove-Item $unpacked -Recurse -Force -ErrorAction SilentlyContinue
  & $sevenZip x -y "-o$unpacked" $setup.FullName | Out-Null
  $inner = Get-ChildItem $unpacked -Recurse -Filter "$($Conf.mainBinaryName).exe" -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $inner) { Remove-Item $unpacked -Recurse -Force -ErrorAction SilentlyContinue; Stop-Release "$($Conf.mainBinaryName).exe not found inside the installer. $again" }
  $check += $inner.FullName
  $check += @(Get-ChildItem $unpacked -Recurse -Filter 'uninstall*.exe' | ForEach-Object FullName)
  $problem = $null
  foreach ($f in $check) {
    $problem = Get-SignatureProblem -Path $f
    if ($problem) { break }
    Write-Host "Signed: $f"
  }
  Remove-Item $unpacked -Recurse -Force -ErrorAction SilentlyContinue
  if ($problem) { Stop-Release "$problem Nothing was uploaded. $again" }
  Copy-Item $setup.FullName (Join-Path $Dist $WinAsset) -Force
  Copy-Item $updaterSig (Join-Path $Dist "$WinAsset.sig") -Force
  Write-Host "Built and signed $WinAsset" -ForegroundColor Green

  if (-not $NoUpload) {
    Step "Uploading to the $Tag release"
    # The Mac job may not have created the release yet, and then we create it here.
    $view = Invoke-Gh @('release', 'view', $Tag, '-R', $Repo, '--json', 'tagName')
    if ($view.ExitCode -ne 0) {
      $create = Invoke-Gh @('release', 'create', $Tag, '-R', $Repo, '--draft', '--title', "EverlookDB $Version", '--notes', "EverlookDB $Version")
      if ($create.ExitCode -ne 0) { Stop-Release "couldn't create the release $Tag on GitHub: $($create.Output) $again" }
    }
    # fixed name too: everlookdb.com links to releases/latest/download/EverlookDB-Uploader-windows.exe
    Copy-Item (Join-Path $Dist $WinAsset) (Join-Path $Dist 'EverlookDB-Uploader-windows.exe') -Force
    $upload = Invoke-Gh @('release', 'upload', $Tag, '-R', $Repo, (Join-Path $Dist $WinAsset), (Join-Path $Dist "$WinAsset.sig"), (Join-Path $Dist 'EverlookDB-Uploader-windows.exe'), '--clobber') 900
    if ($upload.ExitCode -ne 0) { Stop-Release "the upload failed: $($upload.Output) $again" }
    Write-Host 'Uploaded.'
  }
}

# -- The Mac files: wait for the macOS job (release.yml, started by the tag) to put them on the release --
# Returns ready, no-updater-files (the job finished without them), failed, no-run or timeout; $script:MacRunUrl is set.
function Wait-MacFiles {
  $deadline = (Get-Date).AddMinutes($MacWaitMinutes)
  $noRunDeadline = (Get-Date).AddMinutes([Math]::Min(5, $MacWaitMinutes))
  $told = $false
  while ($true) {
    $assets = Invoke-Gh @('release', 'view', $Tag, '-R', $Repo, '--json', 'assets', '--jq', '.assets[].name')
    if ($assets.ExitCode -eq 0 -and $assets.Lines -contains "$MacAsset.sig") { return 'ready' }
    # Tag pushes run with the tag as their branch name.
    $runs = Invoke-Gh @('run', 'list', '-R', $Repo, '--workflow', 'release.yml', '--branch', $Tag, '--limit', '1', '--json', 'status,conclusion,url')
    $run = $null
    if ($runs.ExitCode -eq 0 -and $runs.Output) { try { $run = @($runs.Output | ConvertFrom-Json) | Select-Object -First 1 } catch { $run = $null } }
    if ($run) {
      $script:MacRunUrl = $run.url
      if ($run.status -eq 'completed') {
        if ($run.conclusion -ne 'success') { return 'failed' }
        # It uploads as its last step: look once more before deciding the files are not coming.
        $assets = Invoke-Gh @('release', 'view', $Tag, '-R', $Repo, '--json', 'assets', '--jq', '.assets[].name')
        if ($assets.ExitCode -eq 0 -and $assets.Lines -contains "$MacAsset.sig") { return 'ready' }
        if ($assets.ExitCode -eq 0) { return 'no-updater-files' }
      }
    } elseif ($runs.ExitCode -eq 0 -and (Get-Date) -ge $noRunDeadline) { return 'no-run' }
    if ((Get-Date) -ge $deadline) { return 'timeout' }
    if (-not $told) { Write-Host "Waiting for the Mac job to put its files on the release (up to $MacWaitMinutes minutes; it usually takes 5 to 16)$(if ($run) { ": $($run.url)" })"; $told = $true }
    Start-Sleep -Seconds $MacPollSeconds
  }
}

# latest.json for the Tauri updater: every platform points at the files on the GitHub release.
$platforms = [ordered]@{}
$winSig = Join-Path $Dist "$WinAsset.sig"
if (-not (Test-Path $winSig) -and -not $NoUpload) { $null = Invoke-Gh @('release', 'download', $Tag, '-R', $Repo, '-p', "$WinAsset.sig", '-D', $Dist, '--clobber') 300 }
if (Test-Path $winSig) {
  $platforms['windows-x86_64'] = @{ signature = (Get-Content $winSig -Raw).Trim(); url = "$Download/$WinAsset" }
}
$macSig = Join-Path $Dist "$MacAsset.sig"
$macState = 'not-asked'
$script:MacRunUrl = ''
if (-not $NoUpload) {
  Step 'The Mac files'
  Remove-Item -LiteralPath $macSig -ErrorAction SilentlyContinue
  $macState = if ($MacWaitMinutes -gt 0) { Wait-MacFiles } else { 'not-waited' }
  if ($macState -in 'ready', 'not-waited') { $null = Invoke-Gh @('release', 'download', $Tag, '-R', $Repo, '-p', "$MacAsset.sig", '-D', $Dist, '--clobber') 300 }
}
if (Test-Path $macSig) {
  $mac = @{ signature = (Get-Content $macSig -Raw).Trim(); url = "$Download/$MacAsset" }
  $platforms['darwin-aarch64'] = $mac
  $platforms['darwin-x86_64'] = $mac
} else {
  $macNote = switch ($macState) {
    'failed' { "The Mac job failed: $script:MacRunUrl . Run it again there, then run this with -LatestOnly." }
    'no-updater-files' { "The Mac job finished without updater files (no TAURI_SIGNING_PRIVATE_KEY secret?): $script:MacRunUrl . Fix that, run the job again, then run this with -LatestOnly." }
    'no-run' { "No Mac job has started for $Tag (is the tag pushed?). When it has run, run this with -LatestOnly." }
    'timeout' { "The Mac files were not on the release after $MacWaitMinutes minutes: $script:MacRunUrl . Run this with -LatestOnly when the Mac job is done." }
    default { 'The Mac files are not on the release yet. Run this with -LatestOnly when the Mac job is done.' }
  }
  Write-Host "$macNote latest.json lists Windows only and the release stays a draft." -ForegroundColor Yellow
}
$latest = [ordered]@{
  version   = $Version
  notes     = "EverlookDB $Version"
  pub_date  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
  platforms = $platforms
}
$latestPath = Join-Path $Dist 'latest.json'
[IO.File]::WriteAllText($latestPath, ($latest | ConvertTo-Json -Depth 5))
Write-Host "Wrote $latestPath"
if (-not $NoUpload) {
  $upload = Invoke-Gh @('release', 'upload', $Tag, '-R', $Repo, $latestPath, '--clobber') 300
  if ($upload.ExitCode -ne 0) { Stop-Release "couldn't upload latest.json: $($upload.Output) Run this again with -LatestOnly." }
  if ($platforms.Contains('windows-x86_64') -and $platforms.Contains('darwin-aarch64')) {
    $publish = Invoke-Gh @('release', 'edit', $Tag, '-R', $Repo, '--draft=false')
    if ($publish.ExitCode -ne 0) { Stop-Release "couldn't publish the release $Tag : $($publish.Output) Run this again with -LatestOnly." }
    Write-Host "Published $Tag. Now copy dist\latest.json to https://everlookdb.com/uploader/latest.json." -ForegroundColor Green
    exit 0
  }
  exit 3
}
exit 0
