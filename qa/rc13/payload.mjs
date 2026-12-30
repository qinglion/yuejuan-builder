/** Bind retained production files to the exact successful build before installing. */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { appendFile, lstat, readFile, writeFile } from 'node:fs/promises'
import { join } from 'node:path'

const expected = JSON.parse(await readFile(new URL('./target.json', import.meta.url), 'utf8'))
const { version, client, builder, ocr } = expected
const repository = 'qinglion/yuejuan-builder'
const [step, target] = process.argv.slice(2)
assert.ok(['mac-arm64', 'mac-x64', 'win-x64'].includes(target))
const windows = target === 'win-x64'
const platform = windows ? 'windows' : 'macos'
const run = expected[platform]
assert.equal(process.env.GITHUB_REPOSITORY, repository)
assert.equal(process.env.GITHUB_REF, 'refs/heads/verify/rc13-installs-1230')
assert.match(ocr, /^[a-f0-9]{64}$/)
assert.match(client, /^[a-f0-9]{40}$/)
assert.match(builder, /^[a-f0-9]{40}$/)
assert.equal(version, '0.4.0-rc.1.3')
assert.match(run, /^[1-9][0-9]+$/)
const name = windows ? 'qingclaw-windows-' + version : 'qingclaw-build-' + version + '-' + target
const jobName = windows ? 'Package Windows x64' : 'Package ' + target

function api(path) {
  return JSON.parse(execFileSync('gh', ['api', 'repos/' + repository + '/actions/runs/' + run + path],
    { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 }))
}

async function source() {
  const r = api('')
  assert.equal(String(r.id), run)
  assert.equal(r.event, 'workflow_dispatch')
  assert.equal(r.head_repository.full_name, repository)
  assert.equal(r.head_sha, builder)
  assert.equal(r.head_branch, 'main')
  assert.equal(r.path, '.github/workflows/build-qingclaw-' + platform + '.yml')
  assert.equal(r.display_title, 'qingclaw-' + platform + ' (' + version + ', production, stable)')
  assert.equal(r.conclusion, 'success')
  const jobs = api('/jobs?per_page=100')
  assert.equal(jobs.jobs.length, jobs.total_count)
  const selected = jobs.jobs.filter(job => job.name === jobName)
  assert.equal(selected.length, 1)
  const [job] = selected
  assert.equal(job.conclusion, 'success')
  assert.equal(job.head_sha, builder)
  const stages = new Map(job.steps.map(s => [s.name, s.conclusion]))
  const required = windows
    ? ['Validate trusted DSH source', 'Sign Windows primary files', 'Sign Windows dependencies files',
      'Sign Windows assembled files', 'Build signed NSIS installer', 'Verify signed installer', 'Retain Windows artifacts']
    : ['Package, sign, and notarize', 'Verify session file locking in the signed Mac update',
      'Retain signed package for aggregate publication']
  for (const stage of required) assert.equal(stages.get(stage), 'success', stage)
  assert.equal(stages.get(windows ? 'Upload installer and feed to OSS' : 'Upload signed package to OSS'), 'skipped')
  const list = api('/artifacts?per_page=100')
  assert.equal(list.artifacts.length, list.total_count)
  const active = list.artifacts.filter(a => a.name === name && !a.expired)
  assert.equal(active.length, 1)
  const [artifact] = active
  assert.match(artifact.digest, /^sha256:[a-f0-9]{64}$/)
  const metadata = { target, version, builder, client, ocr, run, attempt: String(job.run_attempt),
    job: String(job.id), artifact: String(artifact.id), digest: artifact.digest, name }
  await writeFile('build.json', JSON.stringify(metadata), { flag: 'wx' })
  await appendFile(process.env.GITHUB_OUTPUT, 'name=' + name + '\nrun=' + run + '\n')
  console.log(JSON.stringify(metadata))
}

async function payload() {
  const proof = JSON.parse(await readFile('build.json'))
  for (const [k,v] of Object.entries({ target, version, builder, client, ocr, run, name })) assert.equal(proof[k], v)
  const base = 'qingclaw-' + version + '-' + (windows ? 'windows-x64' : target)
  const binary = base + (windows ? '.exe' : '.zip')
  const feed = windows ? 'stable.yml' : 'stable-mac.yml'
  const files = {}
  let length, checksum
  for (const member of [binary, binary + '.blockmap', feed, ...(windows ? [] : [base + '.dmg'])]) {
    const path = join('candidate', member)
    const stat = await lstat(path)
    assert.ok(stat.isFile() && stat.size > 0, member)
    const h = createHash('sha256')
    const h512 = createHash('sha512')
    for await (const chunk of createReadStream(path)) {
      h.update(chunk)
      if (member === binary) h512.update(chunk)
    }
    files[member] = h.digest('hex')
    if (member === binary) {
      length = stat.size
      checksum = h512.digest('base64')
    }
  }
  const lines = (await readFile(join('candidate', feed), 'utf8')).split(/\r?\n/)
  for (const [field, value] of Object.entries({ version, path: binary, '  - url': binary, sha512: checksum,
    '    sha512': checksum, '    size': length })) {
    assert.deepEqual(lines.filter(s => s.startsWith(field + ':')), [field + ': ' + value])
  }
  await writeFile('candidate/acceptance.json', JSON.stringify({ ...proof, files }), { flag: 'wx' })
  console.log('Verified updater and calculated stable payload digests', files)
}

if (step === 'source') await source()
else if (step === 'payload') await payload()
else throw Error('Expected source or payload')
