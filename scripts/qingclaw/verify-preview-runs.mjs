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
    // A GitHub partial rerun retains successful jobs from earlier attempts in the same run.
    // Always use the newest attempt of each target, even when it failed.
    const { jobs, total_count } = query(id + '/jobs?filter=all&per_page=100')
    assert.equal(jobs.length, total_count, 'Incomplete build job history')
    const windows = platform === 'windows'
    const targets = windows ? ['win-x64'] : ['mac-arm64', 'mac-x64']
    for (const target of targets) {
      const name = windows ? 'Package Windows x64' : 'Package ' + target
      const matches = jobs.filter(j => j.name === name)
      assert.ok(matches.length, name)
      for (const entry of matches) {
        assert.equal(String(entry.run_id), id)
        assert.equal(entry.head_sha, expected.builder)
        assert.ok(Number.isSafeInteger(entry.run_attempt) && entry.run_attempt > 0 && entry.run_attempt <= run.run_attempt)
      }
      const latest = Math.max(...matches.map(j => j.run_attempt))
      const selected = matches.filter(j => j.run_attempt === latest)
      assert.equal(selected.length, 1, 'Ambiguous build attempt for ' + name)
      const [job] = selected
      assert.equal(job.status, 'completed', name)
      assert.equal(job.conclusion, 'success', name)
      const required = windows
        ? ['Validate trusted DSH source', 'Sign Windows primary files', 'Sign Windows dependencies files',
          'Sign Windows assembled files', 'Build signed NSIS installer', 'Verify signed installer']
        : ['Recheck preview source before signing', 'Package, sign, and notarize', 'Verify session file locking in the signed Mac update']
      for (const step of [...required, 'Bind preview files to the checked-out commits', 'Retain verified preview']) {
        assert.equal(job.steps.find(s => s.name === step)?.conclusion, 'success', step)
      }
      const upload = windows ? 'Upload installer and feed to OSS' : 'Upload signed package to OSS'
      assert.equal(job.steps.find(s => s.name === upload)?.conclusion, 'skipped', upload)
      // GitHub copies completed jobs to a partial rerun, including the original timestamps.
      // Check the newest job first. Only an identical execution can supply its receipt.
      const sameExecution = matches.filter(entry => entry.started_at === job.started_at &&
        entry.completed_at === job.completed_at && entry.runner_id === job.runner_id)
      const originals = sameExecution.filter(entry => Date.parse(entry.created_at) <= Date.parse(entry.completed_at))
      assert.equal(originals.length, 1, 'Expected one original execution for ' + name)
      const [original] = originals
      assert.equal(original.status, 'completed')
      assert.equal(original.conclusion, 'success')
      assert.deepEqual(original.steps, job.steps, 'Retried job differs from original execution')
      expected.runs[target] = { run: id, attempt: String(original.run_attempt) }
    }
    assert.ok(targets.some(t => expected.runs[t].attempt === String(run.run_attempt)), 'No build in latest attempt')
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
