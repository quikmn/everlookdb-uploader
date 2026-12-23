// Stand-in for "npx --yes @tauri-apps/cli@2 ..." in scripts/tests/run.ps1 (through npx.cmd). It does what the real
// tauri CLI does to files, in the same order (tauri-bundler 2.13: bundle.rs, windows/nsis/mod.rs, tauri-cli bundle.rs):
//   build --no-bundle      writes <target>\release\<app>.exe
//   bundle --bundles nsis  changes the app exe and asks for its signature; builds the installer and asks for its
//                          signature; puts the unchanged app exe back; writes the updater signature (.sig).
//                          When a signature is refused it stops right there, leaving the changed exe behind.
// It asks for signatures the way tauri.conf.json's signCommand does: powershell -File scripts\sign.ps1 <file>.
// FAKE_TARGET is cargo's output folder, FAKE_LOG gets one JSON line per call, FAKE_COMPILE_FAILS=1 fails the compile.
const { appendFileSync, copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } = require('node:fs')
const { spawnSync } = require('node:child_process')
const { createHash } = require('node:crypto')
const { join } = require('node:path')

const args = process.argv.slice(2)
const root = process.cwd()
const conf = JSON.parse(readFileSync(join(root, 'src-tauri', 'tauri.conf.json'), 'utf8'))
const release = join(process.env.FAKE_TARGET, 'release')
const exe = join(release, conf.mainBinaryName + '.exe')
const sha = (file) => createHash('sha256').update(readFileSync(file)).digest('hex')
const log = (entry) => appendFileSync(process.env.FAKE_LOG, JSON.stringify({ tool: 'tauri', ...entry }) + '\n')
const sign = (file) => spawnSync('powershell', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', join(root, 'scripts', 'sign.ps1'), file], { stdio: 'inherit', cwd: join(root, 'src-tauri') }).status === 0

if (args.includes('build')) {
  if (!args.includes('--no-bundle')) { console.error('fake tauri: expected build --no-bundle'); process.exit(64) }
  if (process.env.FAKE_COMPILE_FAILS === '1') { log({ command: 'build', result: 'failed' }); console.error('error: could not compile'); process.exit(101) }
  mkdirSync(release, { recursive: true })
  writeFileSync(exe, 'compiled app ' + Date.now() + ' ' + Math.random())
  log({ command: 'build', exe: sha(exe) })
  process.exit(0)
}
if (args.includes('bundle')) {
  const before = sha(exe)
  log({ command: 'bundle', exe: before, requireSigning: process.env.EVERLOOKDB_REQUIRE_SIGNING || '', key: !!process.env.TAURI_SIGNING_PRIVATE_KEY })
  const original = readFileSync(exe)
  writeFileSync(exe, Buffer.concat([original, Buffer.from('__TAURI_BUNDLE_TYPE_VAR_NSS')]))
  if (!sign(exe)) { console.error('failed to bundle project: failed to run powershell'); process.exit(1) }
  const nsis = join(release, 'bundle', 'nsis')
  mkdirSync(nsis, { recursive: true })
  const setup = join(nsis, conf.productName + '_' + conf.version + '_x64-setup.exe')
  // An installer 7-Zip can unpack, holding the app exe, like the real NSIS installer.
  rmSync(setup, { force: true })
  const packed = spawnSync(process.env.ProgramFiles + '\\7-Zip\\7z.exe', ['a', '-sfx', setup, exe], { encoding: 'utf8' })
  if (packed.status !== 0) { console.error('fake tauri: 7z failed: ' + packed.stdout + packed.stderr); process.exit(65) }
  if (!sign(setup)) { console.error('failed to bundle project: failed to run powershell'); process.exit(1) }
  writeFileSync(exe, original)
  if (!process.env.TAURI_SIGNING_PRIVATE_KEY || !existsSync(process.env.TAURI_SIGNING_PRIVATE_KEY)) {
    console.error('A public key has been found, but no private key. Make sure to set TAURI_SIGNING_PRIVATE_KEY environment variable.')
    process.exit(1)
  }
  writeFileSync(setup + '.sig', 'updater signature of ' + sha(setup))
  log({ command: 'bundle', result: 'done' })
  process.exit(0)
}
console.error('fake tauri: unknown arguments ' + args.join(' '))
process.exit(64)
