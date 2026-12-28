/** Bind only the signed payloads and their original stable feeds to this Actions attempt. */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { link, lstat, mkdir, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

export const branch = 'ci/qingclaw-develop-1228'
export const versionPattern = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)-rc\.(0|[1-9]\d*)\.(\d{8})\.([1-9]\d*)$/
export const targets = ['mac-arm64', 'mac-x64', 'win-x64']

export function payloads(version, target) {
  assert.match(version, versionPattern)
  assert.ok(targets.includes(target))
  const win = target === 'win-x64'
  const name = `qingclaw-${version}-${win ? 'windows-x64' : target}`
  const file = name + (win ? '.exe' : '.zip')
  return win ? [file, file + '.blockmap', 'stable.yml']
    : [file, file + '.blockmap', 'stable-mac.yml', name + '.dmg']
}

export async function checksum(path, algorithm = 'sha256', encoding = 'hex') {
  const stat = await lstat(path)
  assert.ok(stat.isFile() && stat.size > 0, 'Expected a non-empty regular file')
  const hash = createHash(algorithm)
  for await (const chunk of createReadStream(path)) hash.update(chunk)
  return hash.digest(encoding)
}

export async function retain(env, client, builder, dest) {
  const { PREVIEW_DIRECTORY: source, PREVIEW_TARGET: target, QINGCLAW_VERSION: version } = env
  assert.equal(env.GITHUB_REF, 'refs/heads/' + branch)
  assert.equal(env.DEVELOP_PREVIEW, 'true')
  assert.equal(env.REQUESTED_PUBLISH, 'false')
  assert.equal(env.QINGCLAW_DEPLOYMENT, 'production')
  assert.equal(env.QINGCLAW_CHANNEL, 'stable')
  assert.match(client, /^[a-f0-9]{40}$/)
  assert.equal(client, env.QINGCLAW_DSH_REF)
  assert.equal(builder, env.GITHUB_SHA)
  const files = {}
  await mkdir(dest)
  for (const name of payloads(version, target)) {
    const path = join(source, name)
    files[name] = await checksum(path)
    // The target artifacts and staging directory share the runner workspace volume.
    await link(path, join(dest, name))
  }
  const receipt = { version, target, client, builder, run: env.GITHUB_RUN_ID, attempt: env.GITHUB_RUN_ATTEMPT, files }
  await writeFile(join(dest, 'receipt.json'), JSON.stringify(receipt, null, 2) + '\n', { flag: 'wx' })
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const head = cwd => execFileSync('git', ['rev-parse', 'HEAD'], { cwd, encoding: 'utf8' }).trim()
  await retain(process.env, head('qingclaw-dsh'), head('.'), 'develop-archive')
}
