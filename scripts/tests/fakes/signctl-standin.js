// Stand-in for SignKeeper's signctl.exe in scripts/tests/run.ps1 (through signctl.cmd). It follows the command line
// in C:\Dev\SignKeeper\SPEC.md: ensure, run, sign, their exit codes, and a last line in plain words. It never touches
// SimplySign. What it does is set by environment variables:
//   STANDIN_LOG            a file that gets one JSON line per call
//   STANDIN_ENSURE         exit code of "ensure" (default 0); STANDIN_ENSURE_SLEEP: seconds it takes
//   STANDIN_RUN_ENSURE     exit code of the login check inside "run" (default 0); not 0: the program is not started
//   STANDIN_SIGN_FAIL      a regular expression: "sign" fails (exit 18) for file names that match
//   STANDIN_SIGN_FAIL_ONCE a file name: while it doesn't exist, STANDIN_SIGN_FAIL applies and the file is created;
//                          once it exists, every signature works (a signing problem that is gone on the next run)
//   STANDIN_PFX            a .pfx file with a throwaway test certificate (password in STANDIN_PFX_PASSWORD): "sign"
//                          then makes a real Authenticode signature with it. Without it "sign" changes nothing.
const { appendFileSync, existsSync, writeFileSync } = require('node:fs')
const { spawnSync } = require('node:child_process')
const { basename } = require('node:path')

const args = process.argv.slice(2)
const command = args[0]
const meaning = {
  10: 'Certum refused the login.', 11: 'Logins are paused for 30 minutes after two refused logins.',
  12: 'No SimplySign seed is stored on this PC.', 13: "Certum can't be reached (no network).",
  14: 'SimplySign Desktop is not responding.', 15: 'The code-signing certificate has expired.',
  16: 'Out of time.', 17: 'No signed-in Windows desktop.', 18: 'A file could not be signed.',
}
function log(entry) {
  if (process.env.STANDIN_LOG) appendFileSync(process.env.STANDIN_LOG, JSON.stringify({ time: new Date().toISOString().slice(11, 19), tool: 'signctl', command, ...entry }) + '\n')
}
function end(code, line) { console.log(line); process.exit(code) }
function sleep(seconds) { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, seconds * 1000) }

if (command === 'ensure') {
  log({ args: args.slice(1) })
  if (process.env.STANDIN_ENSURE_SLEEP) sleep(Number(process.env.STANDIN_ENSURE_SLEEP))
  const code = Number(process.env.STANDIN_ENSURE || 0)
  end(code, code === 0 ? 'Ready: the test signature worked, 110 minutes left.' : meaning[code] || 'ensure failed (' + code + ').')
}
if (command === 'run') {
  const at = args.indexOf('--')
  if (at < 0 || at === args.length - 1) end(2, 'Usage: signctl run [--minutes N] -- <program> [args]')
  const code = Number(process.env.STANDIN_RUN_ENSURE || 0)
  log({ program: basename(args[at + 1]), started: code === 0 })
  if (code !== 0) end(code, meaning[code] || 'ensure failed (' + code + ').')
  const child = spawnSync(args[at + 1], args.slice(at + 2), { stdio: 'inherit', windowsVerbatimArguments: false })
  if (child.error) end(2, "Can't start " + args[at + 1] + ': ' + child.error.message)
  process.exit(child.status === null ? 1 : child.status)
}
if (command === 'sign') {
  const files = args.slice(1).filter((a) => !a.startsWith('--'))
  if (!files.length) end(2, 'Usage: signctl sign <file> [<file>...]')
  for (const file of files) {
    let fail = process.env.STANDIN_SIGN_FAIL && new RegExp(process.env.STANDIN_SIGN_FAIL, 'i').test(basename(file))
    const once = process.env.STANDIN_SIGN_FAIL_ONCE
    if (fail && once) { if (existsSync(once)) fail = false; else writeFileSync(once, 'failed once\n') }
    if (!existsSync(file)) { log({ file, result: 'missing' }); end(18, 'Not signed: ' + file + " doesn't exist.") }
    if (fail) { log({ file, result: 'failed' }); end(18, 'Not signed: ' + file + ': the login ended and logging in again did not work.') }
    if (process.env.STANDIN_PFX) {
      const script = "$ErrorActionPreference = 'Stop'; if ($PSVersionTable.PSVersion.Major -le 5) { Import-Module (Join-Path $PSHOME 'Modules\\Microsoft.PowerShell.Security\\Microsoft.PowerShell.Security.psd1') }; " +
        '$c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($env:STANDIN_PFX, $env:STANDIN_PFX_PASSWORD); ' +
        "$r = Set-AuthenticodeSignature -LiteralPath $env:STANDIN_FILE -Certificate $c -HashAlgorithm SHA256; if (-not $r.SignerCertificate) { throw $r.StatusMessage }"
      const signed = spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-Command', script], { encoding: 'utf8', env: { ...process.env, STANDIN_FILE: file, PSModulePath: '' } })
      if (signed.status !== 0) { log({ file, result: 'failed', why: (signed.stderr || '').slice(0, 300) }); end(18, 'Not signed: ' + file + ': ' + (signed.stderr || '').trim().split('\n')[0]) }
    }
    log({ file, result: 'signed' })
    console.log('Signed ' + file)
  }
  end(0, 'Signed ' + files.length + ' file(s).')
}
if (command === 'status' || command === 'test' || command === 'doctor') { log({}); end(0, 'Ready.') }
end(2, 'Usage: signctl ensure | run | sign | status | test | doctor')
