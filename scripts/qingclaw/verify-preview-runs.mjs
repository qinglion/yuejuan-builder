/** Check both Actions attempts before downloading their named preview artifacts. */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { branch, versionPattern } from './retain-preview.mjs'

const repository = 'qinglion/yuejuan-builder'

export function verifyRuns(env, query) {
  const { QINGCLAW_VERSION: version, QINGCLAW_DSH_SHA: client, BUILD_RUN_ID: mac, WINDOWS_RUN_ID: win } = env
  assert.equal(env.GITHUB_REPOSITORY, repository)
  assert.equal(env.GITHUB_REF, 'refs/heads/' + branch)
  assert.equal(env.GITHUB_EVENT_NAME, 'workflow_dispatch')
  assert.equal(env.QINGCLAW_QUALITY + '/' + env.QINGCLAW_CHANNEL, 'stable/develop')
  assert.match(client, /^[a-f0-9]{40}$/)
  assert.match(version, versionPattern)
  assert.notEqual(mac, win)
  const expected = { version, client, runs: {} }
  for (const [platform, id] of [['macos', mac], ['windows', win]]) {
    assert.match(id, /^[1-9][0-9]*$/)
    const run = query(id)
    assert.equal(String(run.id), id)
    assert.equal(run.head_repository.full_name, repository)
    assert.equal(run.head_branch, branch)
    assert.equal(run.event, 'workflow_dispatch')
    assert.equal(run.conclusion, 'success')
    assert.equal(run.path, `.github/workflows/build-qingclaw-${platform}.yml`)
    assert.equal(run.display_title, `qingclaw-${platform} (${version}, production, stable) [develop ${client}]`)
    assert.match(run.head_sha, /^[a-f0-9]{40}$/)
    expected.builder ??= run.head_sha
    assert.equal(run.head_sha, expected.builder, 'Both platforms must use the same builder commit')
    assert.ok(Number.isSafeInteger(run.run_attempt) && run.run_attempt > 0)
    const { jobs } = query(id + '/attempts/' + run.run_attempt + '/jobs?per_page=100')
    const windows = platform === 'windows'
    for (const name of windows ? ['Package Windows x64'] : ['Package mac-arm64', 'Package mac-x64']) {
      const job = jobs.find(j => j.name === name)
      assert.equal(job?.conclusion, 'success', name)
      const required = windows
        ? ['Validate trusted DSH source', 'Sign Windows primary files', 'Sign Windows dependencies files',
          'Sign Windows assembled files', 'Build signed NSIS installer', 'Verify signed installer']
        : ['Recheck preview source before signing', 'Package, sign, and notarize', 'Verify session file locking in the signed Mac update']
      for (const step of [...required, 'Bind preview files to the checked-out commits', 'Retain verified preview']) {
        assert.equal(job.steps.find(s => s.name === step)?.conclusion, 'success', step)
      }
      const upload = windows ? 'Upload installer and feed to OSS' : 'Upload signed package to OSS'
      assert.equal(job.steps.find(s => s.name === upload)?.conclusion, 'skipped', upload)
    }
    expected.runs[platform] = { run: id, attempt: String(run.run_attempt) }
  }
  return expected
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const expected = verifyRuns(process.env, path => JSON.parse(execFileSync('gh', ['api',
    'repos/' + repository + '/actions/runs/' + path], { encoding: 'utf8' })))
  // A later distribution-only commit is fine. Never accept another build recipe.
  execFileSync('git', ['merge-base', '--is-ancestor', expected.builder, 'HEAD'])
  execFileSync('git', ['diff', '--quiet', expected.builder, 'HEAD', '--',
    '.github/workflows/build-qingclaw-*.yml', 'scripts/', ':(exclude)scripts/qingclaw/distribute-preview.mjs',
    ':(exclude)scripts/qingclaw/preview-oss.mjs', ':(exclude)scripts/qingclaw/verify-preview-runs.mjs'])
  writeFileSync('expected.json', JSON.stringify(expected), { flag: 'wx' })
  console.log('Verified preview builds:', expected)
}
