// Stand-in for the GitHub CLI in scripts/tests/run.ps1 (through gh.cmd). The release it shows lives in the JSON file
// FAKE_GH_STATE: { release, published, assets: [names], runs: [{status, conclusion, url}], macAfter, calls: [...] }.
// macAfter: after that many looks at the release's files, the Mac job finishes and its files appear.
const { readFileSync, writeFileSync } = require('node:fs')
const { basename, join } = require('node:path')

const args = process.argv.slice(2)
const state = JSON.parse(readFileSync(process.env.FAKE_GH_STATE, 'utf8'))
state.calls.push(args.join(' '))
const save = (code, text) => { writeFileSync(process.env.FAKE_GH_STATE, JSON.stringify(state, null, 1)); if (text) console.log(text); process.exit(code) }
const value = (flag) => args[args.indexOf(flag) + 1]
const version = (args[2] || '').replace(/^v/, '')
const macFiles = ['EverlookDB-Uploader_' + version + '_universal.dmg', 'EverlookDB-Uploader_' + version + '_universal.app.tar.gz', 'EverlookDB-Uploader_' + version + '_universal.app.tar.gz.sig']

if (args[0] === 'release' && args[1] === 'view') {
  if (!state.release) { console.error('release not found'); save(1) }
  if (value('--json') === 'assets') {
    if (typeof state.macAfter === 'number') {
      state.macAfter -= 1
      if (state.macAfter <= 0) { state.assets.push(...macFiles); state.runs = [{ status: 'completed', conclusion: 'success', url: 'https://example.invalid/run/1' }]; delete state.macAfter }
    }
    save(0, state.assets.join('\n'))
  }
  save(0, JSON.stringify({ tagName: args[2] }))
}
if (args[0] === 'release' && args[1] === 'create') { state.release = true; save(0) }
if (args[0] === 'release' && args[1] === 'upload') {
  if (state.uploadFails) { console.error('HTTP 502'); save(1) }
  for (const a of args.slice(3)) if (!a.startsWith('-') && a !== value('-R')) state.assets.push(basename(a))
  state.assets = [...new Set(state.assets)]
  save(0)
}
if (args[0] === 'release' && args[1] === 'download') {
  const name = value('-p')
  if (!state.assets.includes(name)) { console.error('no assets match the file pattern'); save(1) }
  writeFileSync(join(value('-D'), name), 'signature of ' + name + '\n')
  save(0)
}
if (args[0] === 'release' && args[1] === 'edit') { if (args.includes('--draft=false')) state.published = true; save(0) }
if (args[0] === 'run' && args[1] === 'list') save(0, JSON.stringify(state.runs))
console.error('fake gh: unknown arguments ' + args.join(' '))
save(64)
