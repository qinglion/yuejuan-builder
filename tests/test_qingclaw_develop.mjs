/** Offline rehearsal with synthetic signed-build receipts and a memory-only OSS adapter. */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { branch, payloads, retain, targets } from '../scripts/qingclaw/retain-preview.mjs'
import { verifyRuns } from '../scripts/qingclaw/verify-preview-runs.mjs'
import { distribute, plan } from '../scripts/qingclaw/distribute-preview.mjs'
import { origin, root, ossStore } from '../scripts/qingclaw/preview-oss.mjs'

const dir = await mkdtemp(join(tmpdir(), 'develop-local-'))
const version = '0.4.0-rc.1', client = 'a'.repeat(40), builder = 'b'.repeat(40)
const env = { GITHUB_REF: 'refs/heads/' + branch, GITHUB_REPOSITORY: 'qinglion/yuejuan-builder',
  GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_SHA: builder, GITHUB_RUN_ATTEMPT: '1',
  QINGCLAW_VERSION: version, QINGCLAW_DSH_SHA: client, DEVELOP_PREVIEW: 'true', REQUESTED_PUBLISH: 'false',
  QINGCLAW_DEPLOYMENT: 'production', QINGCLAW_CHANNEL: 'develop', QINGCLAW_QUALITY: 'stable',
  BUILD_RUN_ID: '123', WINDOWS_RUN_ID: '456' }
const api = {}
for (const [platform, id] of [['macos', '123'], ['windows', '456']]) {
  const path = `.github/workflows/build-qingclaw-${platform}.yml`
  const names = JSON.parse(execFileSync('ruby', ['-ryaml', '-rjson', '-e',
    'puts JSON.generate(YAML.load_file(ARGV[0])["jobs"]["package"]["steps"].map { |step| step["name"] }.compact)', path]))
  api[id] = { id, head_repository: { full_name: env.GITHUB_REPOSITORY }, head_branch: branch, event: 'workflow_dispatch',
    conclusion: 'success', path, display_title: `qingclaw-${platform} (${version}, production, stable) [develop ${client}]`,
    head_sha: builder, run_attempt: 1 }
  const jobs = (id === '123' ? ['Package mac-arm64', 'Package mac-x64'] : ['Package Windows x64'])
    .map(name => ({ name, conclusion: 'success', run_id: Number(id), head_sha: builder, run_attempt: 1, status: 'completed',
      runner_id: 8, started_at: '2026-12-28T12:01:00Z', completed_at: '2026-12-28T12:30:01Z', created_at: '2026-12-28T12:00:57Z',
      steps: names.map(name => ({ name, conclusion: name.endsWith('to OSS') ? 'skipped' : 'success' })) }))
  api[id + '/jobs?filter=all&per_page=100'] = { jobs, total_count: jobs.length }
}
const expected = verifyRuns(env, path => api[path])
function verifyVersion(candidate) {
  const fixtures = structuredClone(api)
  for (const id of ['123', '456']) fixtures[id].display_title = fixtures[id].display_title.replace(version, candidate)
  return verifyRuns({ ...env, QINGCLAW_VERSION: candidate }, path => fixtures[path])
}
for (const suffix of ['.1', '.2']) assert.equal(verifyVersion(version + suffix).version, version + suffix)
for (const suffix of ['.0', '.01', '.1.2', '.20261228.3']) assert.throws(() => verifyVersion(version + suffix))
for (const change of [{ QINGCLAW_CHANNEL: 'stable' }, { QINGCLAW_CHANNEL: 'nightly' }, { QINGCLAW_DSH_SHA: builder },
  { GITHUB_REF: 'refs/heads/main' }, { WINDOWS_RUN_ID: '' }]) {
  assert.throws(() => verifyRuns({ ...env, ...change }, path => api[path]))
}
for (const change of [{ head_sha: client }, { head_branch: 'main' }, { conclusion: 'failure' }, { path: 'other' }]) {
  assert.throws(() => verifyRuns(env, path => path === '456' ? { ...api[path], ...change } : api[path]))
}
for (const step of ['Sign Windows assembled files', 'Package, sign, and notarize', 'Upload signed package to OSS']) {
  const altered = structuredClone(api)
  for (const v of Object.values(altered)) for (const job of v.jobs ?? []) {
    const s = job.steps.find(item => item.name === step)
    if (s) s.conclusion = step.startsWith('Upload') ? 'success' : 'skipped'
  }
  assert.throws(() => verifyRuns(env, path => altered[path]))
}

// GitHub reran only Intel after a network failure. Order of jobs is not significant.
const retry = structuredClone(api)
retry['123'].run_attempt = 2
const macJobs = retry['123/jobs?filter=all&per_page=100']
const intel = macJobs.jobs[1]
macJobs.jobs.unshift({ ...structuredClone(intel), run_attempt: 2, started_at: '2026-12-28T13:19:00Z',
  created_at: '2026-12-28T13:18:51Z', completed_at: '2026-12-28T14:30:01Z' })
intel.conclusion = 'failure'
macJobs.total_count++
const resumed = verifyRuns(env, path => retry[path])
assert.deepEqual(resumed.runs, {
  'mac-arm64': { run: '123', attempt: '1' },
  'mac-x64': { run: '123', attempt: '2' },
  'win-x64': { run: '456', attempt: '1' },
})
for (const change of [{ run_id: 456 }, { head_sha: client }, { run_attempt: 3 }, { status: 'queued' },
  { run_attempt: 1 }, { conclusion: 'failure' }, { conclusion: 'cancelled' }, { steps: [] }]) {
  const latest = macJobs.jobs[0]
  macJobs.jobs[0] = { ...latest, ...change }
  // An older successful job must never mask a failed or ambiguous latest job.
  intel.conclusion = 'success'
  assert.throws(() => verifyRuns(env, path => retry[path]))
  macJobs.jobs[0] = latest
}
// Live Actions also lists a copy of the already successful job with a new ID and
// attempt number. It retains the old execution times, runner and every step.
const arm = macJobs.jobs.find(job => job.name === 'Package mac-arm64')
Object.assign(arm, { runner_id: 17, started_at: '2026-12-28T10:51:04Z', completed_at: '2026-12-28T11:43:40Z',
  created_at: '2026-12-28T10:51:02Z' })
const copy = { ...structuredClone(arm), created_at: '2026-12-28T13:18:51Z', run_attempt: 2 }
macJobs.jobs.push(copy)
macJobs.total_count++
assert.deepEqual(verifyRuns(env, path => retry[path]), resumed)
for (const change of [{ runner_id: 42 }, { completed_at: '2026-12-28T12:43:40Z' },
  { conclusion: 'failure' }, { steps: copy.steps.slice(1) }]) {
  macJobs.jobs[macJobs.jobs.length - 1] = { ...copy, ...change }
  assert.throws(() => verifyRuns(env, path => retry[path]))
}
macJobs.jobs.pop()
macJobs.total_count--
macJobs.total_count++
assert.throws(() => verifyRuns(env, path => retry[path]))
macJobs.total_count--
retry['123'].run_attempt = 3
assert.throws(() => verifyRuns(env, path => retry[path]))

const stable = ['arm64/stable-mac.yml', 'x64/stable-mac.yml', 'win-x64/stable.yml', 'win-x64/nightly.yml']
const feeds = ['arm64/develop-mac.yml', 'x64/develop-mac.yml', 'win-x64/develop.yml']
function fixture() {
  const objects = new Map(stable.map(key => [key, 'version: 0.3.0-rc.5-build.1\n']))
  const writes = []
  const state = { objects, writes }
  const execute = (bin, args) => {
    assert.equal(bin, 'ossutil')
    const get = key => args[args.indexOf(key) + 1]
    if (args[1] === 'get-bucket-versioning') {
      const elapsed = args.includes('--quiet') ? '' : '\n0.004332(s) elapsed\n'
      return { status: 0, stdout: JSON.stringify(state.policy ?? {}) + elapsed }
    }
    if (args[1] === 'get-object') {
      const key = get('--key').slice(root.length)
      return objects.has(key) ? { status: 0, stdout: 'x' } : { status: 1, stderr: state.readError ?? 'NoSuchKey' }
    }
    if (args[0] === 'cp') {
      const key = args[1].slice(('oss://fake/' + root).length)
      if (!objects.has(key)) return { status: 1, stderr: state.readError ?? 'NoSuchKey' }
      writeFileSync(args[2], objects.get(key))
      return { status: 0, stdout: '' }
    }
    assert.equal(args[1], 'put-object')
    const key = get('--key').slice(root.length)
    assert.ok(!stable.includes(key))
    const data = get('--body')
    if (state.failAt === writes.length + 1) return { status: 1 }
    if (key.endsWith('.yml')) assert.ok(feeds.includes(key))
    else {
      assert.equal(get('--forbid-overwrite'), 'true')
      assert.equal(objects.has(key), false)
    }
    writes.push(key)
    objects.set(key, key.endsWith('.yml') ? data : readFileSync(data.slice(7)))
    return { status: 0, stdout: '' }
  }
  const get = url => {
    assert.ok(url.startsWith(origin))
    const key = url.slice(origin.length)
    if (state.interrupt === key) {
      state.interrupt = null
      return { status: 200, body: (async function * () {
        yield Buffer.from('partial')
        throw new TypeError('terminated', { cause: { code: 'UND_ERR_SOCKET' } })
      })() }
    }
    return new Response(key === state.corrupt ? 'corrupt' : objects.get(key), { headers: { 'cache-control': 'no-store' } })
  }
  state.store = ossStore({ OSS_BUCKET_NAME: 'fake', OSS_ENDPOINT: 'fake.invalid', OSS_ACCESS_KEY_ID: 'fake', OSS_ACCESS_KEY_SECRET: 'fake' }, execute, get)
  return state
}

try {
  for (const target of targets) {
    const win = target === 'win-x64', source = join(dir, 'source-' + target)
    const folder = join(dir, target.replace(/^mac-/, ''))
    await mkdir(source)
    const names = payloads(version, target)
    const file = names[0]
    const digest = createHash('sha512').update(file).digest('base64')
    for (const name of names) await writeFile(join(source, name), name.endsWith('.yml')
      ? `version: ${version}\nfiles:\n  - url: ${file}\n    sha512: ${digest}\n    size: ${file.length}\npath: ${file}\nsha512: ${digest}\n` : name)
    await retain({ ...env, QINGCLAW_CHANNEL: 'stable', PREVIEW_DIRECTORY: source, PREVIEW_TARGET: target,
      GITHUB_RUN_ID: win ? '456' : '123' }, client, builder, folder)
  }
  execFileSync('bash', ['scripts/qingclaw/verify-retained-updates.sh', dir], { env: { ...process.env, QINGCLAW_VERSION: version } })
  const candidate = await plan(dir, expected)
  await assert.rejects(plan(dir, { ...expected, builder: client }))
  await assert.rejects(plan(dir, resumed)) // stale Intel receipt
  const proof = join(dir, 'x64', 'receipt.json')
  const original = readFileSync(proof, 'utf8')
  await writeFile(proof, JSON.stringify({ ...JSON.parse(original), attempt: '2' }))
  assert.deepEqual(await plan(dir, resumed), candidate)
  await assert.rejects(plan(dir, expected))
  await writeFile(proof, original)
  const fixture1 = fixture()
  fixture1.failAt = 8
  await assert.rejects(distribute(candidate, fixture1.store), /OSS put-object failed/)
  assert.equal(fixture1.writes.length, 7)
  assert.ok(fixture1.writes.every(key => !key.endsWith('.yml')))
  fixture1.failAt = 10
  await assert.rejects(distribute(candidate, fixture1.store), /OSS put-object failed/)
  fixture1.failAt = null
  await distribute(candidate, fixture1.store)
  await distribute(candidate, fixture1.store)
  assert.deepEqual(fixture1.writes.slice(8), feeds)
  assert.equal(fixture1.writes.length, 11)
  assert.ok(fixture1.objects.get(feeds[2]).includes(origin + 'qingclaw-' + version + '-windows-x64.exe'))
  assert.ok(fixture1.objects.get(feeds[0]).includes('path: qingclaw-' + version + '-mac-arm64.zip'))
  for (const prepare of [
    f => f.objects.set(stable[0], 'version: ' + version), f => f.objects.set(feeds[0], 'version: 0.4.0'),
    f => f.objects.set(feeds[0], 'version: ' + version), f => f.objects.delete(stable[2]),
    f => { f.policy = { Status: 'Enabled' } }, f => { f.readError = 'AccessDenied' },
    f => f.objects.set(candidate.files.at(-1).key, 'wrong bytes'),
  ]) {
    const f = fixture()
    prepare(f)
    await assert.rejects(distribute(candidate, f.store))
    assert.equal(f.writes.length, 0)
  }
  const interrupted = fixture()
  interrupted.interrupt = candidate.files[0].key
  await distribute(candidate, interrupted.store)
  assert.deepEqual(interrupted.writes.slice(8), feeds)
  const stale = fixture()
  stale.corrupt = candidate.files.at(-1).key
  await assert.rejects(distribute(candidate, stale.store))
  assert.equal(stale.writes.length, 8)
  await writeFile(candidate.files.at(-1).file, 'modified')
  await assert.rejects(plan(dir, expected))
  console.log('Offline develop rehearsal passed: two signed workflow fixtures, eight objects, three feeds, retry and refusal paths')
} finally {
  await rm(dir, { recursive: true, force: true })
}
