// Stand-in for cargo in scripts/tests/run.ps1: "cargo metadata" names FAKE_TARGET as the output folder.
if (process.argv[2] === 'metadata') { console.log(JSON.stringify({ target_directory: process.env.FAKE_TARGET })); process.exit(0) }
console.error('fake cargo: only metadata')
process.exit(64)
