# Shared by scripts/release-windows.ps1 and scripts/sign.ps1. Not run by hand.
# Windows signing goes through SignKeeper (C:\Dev\SignKeeper): its command line program signctl.exe logs SimplySign
# Desktop in, keeps the login alive during a build, signs, checks and retries by itself. Nothing here waits without a
# time limit and nothing asks a question. Works in Windows PowerShell 5.1 and PowerShell 7.

# Get-AuthenticodeSignature comes from this module; Windows PowerShell can't autoload it when PSModulePath points at
# PowerShell 7's modules (a release started from a PowerShell 7 window).
if ($PSVersionTable.PSVersion.Major -le 5 -and -not (Get-Module Microsoft.PowerShell.Security)) {
  Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1')
}

$script:SigningSubject = 'Open Source Developer Viktor Lundgren'
$script:SignctlInstallPath = Join-Path $env:LOCALAPPDATA 'Programs\SignKeeper\signctl.exe'

function Get-SigningSubject { $script:SigningSubject }
function Get-SignctlInstallPath { $script:SignctlInstallPath }

# signctl.exe: where SignKeeper installs it, else on PATH. SIGNKEEPER_SIGNCTL names another file (tests use a
# stand-in); the value "none" means "not installed". Returns $null when there is none.
function Find-Signctl {
  $override = $env:SIGNKEEPER_SIGNCTL
  if ($override) {
    if ($override -ne 'none' -and (Test-Path -LiteralPath $override -PathType Leaf)) { return (Resolve-Path -LiteralPath $override).Path }
    return $null
  }
  if (Test-Path -LiteralPath $script:SignctlInstallPath -PathType Leaf) { return $script:SignctlInstallPath }
  $onPath = Get-Command signctl.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($onPath) { return $onPath.Path }
  return $null
}

function Get-SignctlMissingLine {
  "SignKeeper isn't installed: signctl.exe isn't at $script:SignctlInstallPath or on PATH. Install it (C:\Dev\SignKeeper\install.ps1), then run this again."
}

# SHA-256 of a file, as hex. (Not Get-FileHash: Windows PowerShell can't load its module when PSModulePath points at
# PowerShell 7's modules.)
function Get-Sha256 {
  param([Parameter(Mandatory)][string]$Path)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $stream = [IO.File]::OpenRead($Path)
  try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() } finally { $stream.Dispose(); $sha.Dispose() }
}

# One argument list as a Windows command line (the quoting rules of CommandLineToArgvW).
function ConvertTo-CommandLine {
  param([string[]]$Arguments = @())
  $parts = foreach ($a in $Arguments) {
    if ($a -ne '' -and $a -notmatch '[\s"]') { $a; continue }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $slashes = 0
    foreach ($c in $a.ToCharArray()) {
      if ($c -eq '\') { $slashes++; continue }
      if ($c -eq '"') { [void]$sb.Append('\', $slashes * 2 + 1) } elseif ($slashes) { [void]$sb.Append('\', $slashes) }
      $slashes = 0
      [void]$sb.Append($c)
    }
    if ($slashes) { [void]$sb.Append('\', $slashes * 2) }
    [void]$sb.Append('"')
    $sb.ToString()
  }
  $parts -join ' '
}

function Stop-ProcessTree {
  param([Parameter(Mandatory)][int]$Id)
  # through cmd, so taskkill's own messages never become PowerShell errors
  & "$env:SystemRoot\System32\cmd.exe" /d /c "taskkill /T /F /PID $Id >nul 2>&1"
}

# Runs a program with a time limit; its standard input is closed, so it can't wait for a person. Over the limit, the
# program and everything it started are stopped. Returns ExitCode ($null when stopped), TimedOut, Seconds, and with
# -Capture also Output (what it printed) and LastLine. Without -Capture the output goes straight to the console.
function Invoke-Limited {
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [string[]]$Arguments = @(),
    [Parameter(Mandatory)][int]$Seconds,
    [switch]$Capture,
    [string]$WorkingDirectory = ''
  )
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = ConvertTo-CommandLine $Arguments
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
  if ($Capture) { $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true }
  $watch = [Diagnostics.Stopwatch]::StartNew()
  $p = [System.Diagnostics.Process]::Start($psi)
  try { $p.StandardInput.Close() } catch { $null = $_ }
  if ($Capture) { $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync() }
  $timedOut = -not $p.WaitForExit([int]([Math]::Min([double]$Seconds * 1000, [int]::MaxValue)))
  if ($timedOut) { Stop-ProcessTree -Id $p.Id; $null = $p.WaitForExit(10000) }
  $text = ''
  $last = ''
  if ($Capture) {
    if ($outTask.Wait(5000)) { $text = $outTask.Result }
    # The last line is the last one on standard output (signctl's closing line); what came on standard error is put
    # after it in Output, and counts as the last line only when standard output had nothing.
    $last = @($text -split '\r?\n' | Where-Object { $_.Trim() }) | Select-Object -Last 1
    if ($errTask.Wait(5000) -and $errTask.Result) {
      if (-not $last) { $last = @($errTask.Result -split '\r?\n' | Where-Object { $_.Trim() }) | Select-Object -Last 1 }
      $text = ($text.TrimEnd() + [Environment]::NewLine + $errTask.Result)
    }
  }
  [pscustomobject]@{
    ExitCode = $(if ($timedOut) { $null } else { $p.ExitCode })
    TimedOut = $timedOut
    Seconds  = [int]$watch.Elapsed.TotalSeconds
    Output   = $text.Trim()
    LastLine = "$last".Trim()
  }
}

# What a signctl exit code means when signctl itself printed nothing (SignKeeper's SPEC.md).
function Get-SignctlMeaning {
  param($ExitCode)
  switch ("$ExitCode") {
    '0'  { 'done' }
    '2'  { 'signctl was called the wrong way' }
    '10' { 'Certum refused the login' }
    '11' { 'logins are paused for 30 minutes after refused logins' }
    '12' { 'no SimplySign seed is stored on this PC' }
    '13' { "Certum or the network can't be reached" }
    '14' { 'SimplySign Desktop is missing or not responding' }
    '15' { 'the code-signing certificate is expired or missing' }
    '16' { 'signctl ran out of time' }
    '17' { 'no signed-in Windows desktop' }
    '18' { "a file could not be signed" }
    default { "signctl ended with exit code $ExitCode" }
  }
}

# "signctl ensure": 0 only after a real test signature worked and the login has time left; it logs in when needed.
# Returns Ok, ExitCode, Message (plain words). -LimitSeconds is this script's own limit on top of signctl's.
function Invoke-SignctlEnsure {
  param([Parameter(Mandatory)][string]$Signctl, [int]$LimitSeconds = 210)
  $r = Invoke-Limited -FilePath $Signctl -Arguments @('ensure') -Seconds $LimitSeconds -Capture
  if ($r.TimedOut) {
    return [pscustomobject]@{ Ok = $false; ExitCode = $null; Message = "signctl ensure didn't answer within $LimitSeconds s and was stopped." }
  }
  $message = $r.LastLine
  if (-not $message) { $message = Get-SignctlMeaning $r.ExitCode }
  [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); ExitCode = $r.ExitCode; Message = $message }
}

# "signctl sign <file>...": signs (SHA256, timestamped), checks the result and retries by itself (login ended,
# timestamp server down, file locked) for up to 600 s. Returns Ok, ExitCode, Message.
function Invoke-SignctlSign {
  param([Parameter(Mandatory)][string]$Signctl, [Parameter(Mandatory)][string[]]$Files, [int]$LimitSeconds = 660)
  $r = Invoke-Limited -FilePath $Signctl -Arguments (@('sign') + $Files) -Seconds $LimitSeconds -Capture
  if ($r.Output) { Write-Host $r.Output }
  if ($r.TimedOut) {
    return [pscustomobject]@{ Ok = $false; ExitCode = $null; Message = "signctl sign didn't finish within $LimitSeconds s and was stopped." }
  }
  $message = $r.LastLine
  if (-not $message) { $message = Get-SignctlMeaning $r.ExitCode }
  [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); ExitCode = $r.ExitCode; Message = $message }
}

# What is wrong with a file's signature, or $null when it is valid, signed by -Subject (the certificate's name,
# compared exactly) and timestamped. -GetSignature replaces Get-AuthenticodeSignature (tests).
function Get-SignatureProblem {
  param([Parameter(Mandatory)][string]$Path, [string]$Subject = $script:SigningSubject, [scriptblock]$GetSignature)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "$Path is missing." }
  $sig = if ($GetSignature) { & $GetSignature $Path } else { Get-AuthenticodeSignature -LiteralPath $Path }
  if ("$($sig.Status)" -ne 'Valid') { return "$Path isn't validly signed ($($sig.Status): $($sig.StatusMessage))" }
  $name = $sig.SignerCertificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
  if ($name -ne $Subject) { return "$Path is signed by '$($sig.SignerCertificate.Subject)', expected '$Subject'." }
  if (-not $sig.TimeStamperCertificate) { return "$Path has no timestamp; it would stop validating when the certificate expires." }
  return $null
}
