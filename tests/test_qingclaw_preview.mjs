/** Offline workflow guard and receipt tests. Use an isolated, local-only Git fixture. */
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdir, mkdtemp, writeFile, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { verifyIdentity, verifyPackagedIdentity } from '../scripts/qingclaw/verify-preview-identity.mjs'
import { branch, checksum, payloads, retain, targets } from '../scripts/qingclaw/retain-preview.mjs'

const dir = await mkdtemp(join(tmpdir(), 'qingclaw-preview-'))
const version = '0.4.0-rc.1'
const git = (...args) => execFileSync('git', args, { cwd: dir, encoding: 'utf8' }).trim()
git('init', '-q', '-b', 'release')
git('remote', 'add', 'origin', dir)
const commit = message => {
  git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', '-c', 'commit.gpgSign=false',
    'commit', '-q', '--allow-empty', '-m', message)
  return git('rev-parse', 'HEAD')
}
await mkdir(join(dir, 'apps/desktop'), { recursive: true })
const manifest = join(dir, 'apps/desktop/package.json')
await writeFile(manifest, JSON.stringify({ version: '0.3.0-rc.5' }))
git('add', 'apps/desktop/package.json')
const previous = commit('previous')
git('tag', 'dsh-v0.3.0', previous)
await writeFile(manifest, JSON.stringify({ version }))
git('add', 'apps/desktop/package.json')
const client = commit('current')
git('tag', 'dsh-v0.4.0', client)
const builder = 'b'.repeat(40)
const env = {
  GITHUB_REF: 'refs/heads/' + branch, GITHUB_REPOSITORY: 'qinglion/yuejuan-builder',
  GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_SHA: builder, GITHUB_RUN_ID: '123', GITHUB_RUN_ATTEMPT: '1',
  QINGCLAW_VERSION: version, QINGCLAW_DSH_REF: 'release', QINGCLAW_DSH_SHA: client, DEVELOP_PREVIEW: 'true', REQUESTED_PUBLISH: 'false',
  QINGCLAW_DEPLOYMENT: 'production', QINGCLAW_CHANNEL: 'stable', PREVIEW_DIRECTORY: dir,
  PATH: process.env.PATH, GIT_ALLOW_PROTOCOL: 'file', HOME: dir,
}
try {
  function guard(change, valid = false) {
    const result = spawnSync('bash', [resolve('scripts/qingclaw/check-preview.sh')], {
      env: { ...env, ...change }, cwd: dir, encoding: 'utf8',
    })
    assert.equal(result.status === 0, valid, JSON.stringify(change) + ' ' + result.stderr)
  }
  guard({}, true)
  for (const suffix of ['.1', '.2', '.10']) {
    guard({ QINGCLAW_VERSION: version + suffix }, true)
    assert.ok(payloads(version + suffix, 'mac-arm64')[0].includes(version + suffix))
  }
  for (const suffix of ['.0', '.01', '.1.2', '.20261228.3', '-build.1', '+metadata']) {
    guard({ QINGCLAW_VERSION: version + suffix })
    assert.throws(() => payloads(version + suffix, 'mac-arm64'))
  }
  for (const other of ['0.4.0-rc.2', '0.4.0-rc.2.1', '0.4.1-rc.1', '0.4.0', '0.3.0-rc.5']) {
    guard({ QINGCLAW_VERSION: other })
  }
  guard({ QINGCLAW_DSH_REF: 'dsh-v0.4.0' }, true)
  for (const bad of [{ GITHUB_REF: 'refs/heads/main' }, { GITHUB_REPOSITORY: 'other/repo' },
    { REQUESTED_PUBLISH: 'true' }, { DEVELOP_PREVIEW: 'false' }, { GITHUB_EVENT_NAME: 'push' },
    { QINGCLAW_DEPLOYMENT: 'test' }, { QINGCLAW_CHANNEL: 'nightly' }, { QINGCLAW_DSH_REF: 'beta' },
    { QINGCLAW_DSH_REF: client }, { QINGCLAW_DSH_REF: 'dsh-v0.3.0' }, { QINGCLAW_DSH_REF: 'dsh-vmissing' },
    { QINGCLAW_DSH_SHA: builder }, { QINGCLAW_DSH_SHA: '' }, { QINGCLAW_VERSION: version + '+same' }]) guard(bad)
  git('checkout', '-q', '--detach', previous)
  guard({ QINGCLAW_DSH_SHA: previous })
  guard({ QINGCLAW_DSH_REF: 'dsh-v0.3.0', QINGCLAW_DSH_SHA: previous })
  guard({ QINGCLAW_DSH_REF: 'dsh-v0.3.0', QINGCLAW_DSH_SHA: previous, QINGCLAW_VERSION: '0.3.0-rc.5' }, true)
  const outside = commit('not on release')
  git('tag', 'dsh-voutside', outside)
  guard({ QINGCLAW_DSH_REF: 'dsh-voutside', QINGCLAW_DSH_SHA: outside })
  const identity = {
    version, dshDesktopAppId: 'com.qinglion.qingclaw', dshDesktopUpdateChannel: 'stable',
    qingclawDesktopDeployment: 'production', qingclawPlatformOrigin: 'https://qingclaw.com',
    qingclawInferenceOrigin: 'https://api.qingclaw.com',
  }
  // The upstream runtime remains at rc.1 while every desktop consumer uses rc.1.2.
  const revision = version + '.2'
  const packaged = { ...identity, version: revision }
  const main = join('lib', 'main.js')
  const modules = join('dsh', 'node_modules')
  const settings = join(modules, '@deepseek-ai', 'dsh-client-ui-settings-general', 'lib', 'client.js')
  const account = join(modules, '@deepseek-ai', 'dsh-client-ui-settings-account', 'lib', 'client.js')
  const feedback = join(modules, '@qinglion', 'dsh-client-ui-qingclaw-feedback', 'lib', 'index.js')
  const runtime = join('dsh', 'package.json')
  const release = join('dsh', 'desktop-runtime.json')
  const files = {
    'package.json': packaged, [runtime]: { version }, [release]: { release: { version } },
    [main]: 'function desktopClientVersion() { return "' + revision + '"; }',
    [settings]: 'const version=`' + revision + '`;const state=snapshot.state;const canUnlock=true;',
    [account]: 'accountClientMetadata(locale,`' + revision + '`);const contact={version:"' + revision + '",width:window.screen.width}',
    [feedback]: 'const info={version: version.safeParse("' + revision + '").data}',
  }
  for (const directory of ['arm64', 'x64', 'win-x64']) {
    const feed = { channel: 'stable', provider: 'generic',
      url: 'https://d.qinglion.com/qingclaw/stable/desktop/' + directory + '/' }
    verifyIdentity(identity, feed, version, directory)
    const verify = (overrides = {}) => {
      const fixture = { ...files, ...overrides }
      const archive = {
        readJson: path => fixture[path],
        readFile: path => Buffer.from(fixture[path]),
      }
      return verifyPackagedIdentity(archive, feed, revision, directory, version)
    }
    assert.equal(await verify(), packaged)
    await assert.rejects(verify({ 'package.json': identity }), /version/)
    await assert.rejects(verify({ [runtime]: { version: revision } }), /DSH package/)
    await assert.rejects(verify({ [release]: { release: { version: revision } } }), /DSH release/)
    for (const [path, reason] of [[main, /desktop account/], [settings, /settings/], [account, /profile/], [feedback, /feedback/]]) {
      await assert.rejects(verify({ [path]: files[path].replace(revision, version) }), reason)
    }
    await assert.rejects(verify({ [account]: files[account].replace('"' + revision + '"', '"' + version + '"') }), /contact form/)
    await assert.rejects(verify({ [main]: files[main].repeat(2) }), /desktop account/)
    await assert.rejects(verify({ [settings]: 'const other="' + revision + '"' }), /settings/)
    for (const field of Object.keys(identity)) {
      assert.throws(() => verifyIdentity({ ...identity, [field]: 'test' }, feed, version, directory))
    }
    for (const field of Object.keys(feed)) {
      assert.throws(() => verifyIdentity(identity, { ...feed, [field]: 'test' }, version, directory))
    }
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
