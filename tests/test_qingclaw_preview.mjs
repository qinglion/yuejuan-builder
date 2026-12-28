/** Offline workflow guard and receipt tests. No checkout or network operations. */
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtemp, writeFile, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { branch, checksum, payloads, retain, targets } from '../scripts/qingclaw/retain-preview.mjs'

const dir = await mkdtemp(join(tmpdir(), 'qingclaw-preview-'))
const version = '0.4.0-rc.1.20261228.3'
const client = 'a'.repeat(40)
const builder = 'b'.repeat(40)
const env = {
  GITHUB_REF: 'refs/heads/' + branch, GITHUB_REPOSITORY: 'qinglion/yuejuan-builder',
  GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_SHA: builder, GITHUB_RUN_ID: '123', GITHUB_RUN_ATTEMPT: '1',
  QINGCLAW_VERSION: version, QINGCLAW_DSH_REF: client, DEVELOP_PREVIEW: 'true', REQUESTED_PUBLISH: 'false',
  QINGCLAW_DEPLOYMENT: 'production', QINGCLAW_CHANNEL: 'stable', PREVIEW_DIRECTORY: dir,
  HEAD_SHA: client, TIP_SHA: client, PATH: dir + ':/usr/bin:/bin',
}
try {
  await writeFile(join(dir, 'git'), `#!/bin/bash
case "$*" in
  'fetch --no-tags origin refs/heads/beta:refs/remotes/origin/beta') exit 0 ;;
  'rev-parse HEAD') echo "$HEAD_SHA" ;;
  'rev-parse origin/beta') echo "$TIP_SHA" ;;
  *) exit 2 ;;
esac
`, { mode: 0o700 })
  function guard(change) {
    return spawnSync('bash', ['scripts/qingclaw/check-preview.sh'], { env: { ...env, ...change } }).status
  }
  assert.equal(guard({}), 0)
  for (const bad of [{ GITHUB_REF: 'refs/heads/main' }, { GITHUB_REPOSITORY: 'other/repo' },
    { REQUESTED_PUBLISH: 'true' }, { DEVELOP_PREVIEW: 'false' }, { GITHUB_EVENT_NAME: 'push' },
    { QINGCLAW_DEPLOYMENT: 'test' }, { QINGCLAW_CHANNEL: 'nightly' }, { QINGCLAW_DSH_REF: 'beta' },
    { TIP_SHA: builder }, { HEAD_SHA: builder }, { QINGCLAW_VERSION: version + '+same' }]) {
    assert.equal(guard(bad), 1)
  }
  for (const target of targets) {
    const names = payloads(version, target)
    const out = join(dir, target)
    for (const name of names) await writeFile(join(dir, name), name)
    await retain({ ...env, PREVIEW_TARGET: target }, client, builder, out)
    const receipt = JSON.parse(await readFile(join(out, 'receipt.json')))
    assert.equal(receipt.client, client)
    assert.equal(receipt.builder, builder)
    for (const name of names) assert.equal(receipt.files[name], await checksum(join(out, name)))
  }
  await assert.rejects(retain(env, builder, builder, 'unused'), /Expected values/)
  console.log('Preview source guard, three retained targets and commit binding passed')
} finally {
  await rm(dir, { recursive: true, force: true })
}
