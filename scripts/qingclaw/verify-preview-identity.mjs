/** Check production settings in the actual signed Mac update and Windows installer. */
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

export function verifyIdentity(manifest, feed, version, directory) {
  assert.ok(['arm64', 'x64', 'win-x64'].includes(directory))
  assert.ok(version)
  const expected = {
    version,
    dshDesktopAppId: 'com.qinglion.qingclaw',
    dshDesktopUpdateChannel: 'stable',
    qingclawDesktopDeployment: 'production',
    qingclawPlatformOrigin: 'https://qingclaw.com',
    qingclawInferenceOrigin: 'https://api.qingclaw.com',
  }
  for (const [field, value] of Object.entries(expected)) assert.equal(manifest[field], value, field)
  assert.equal(feed.provider, 'generic')
  assert.equal(feed.channel, 'stable')
  assert.equal(feed.url, `https://d.qinglion.com/qingclaw/stable/desktop/${directory}/`)
}

// Check the emitted values at their consumers. The same archive legitimately
// contains the upstream RC in the runtime and library package manifests.
export async function verifyPackagedIdentity(archive, feed, version, directory, productVersion) {
  const manifest = await archive.readJson('package.json')
  verifyIdentity(manifest, feed, version, directory)
  assert.ok(productVersion, 'Missing upstream CLI version')
  const runtime = await archive.readJson(join('dsh', 'package.json'))
  const metadata = await archive.readJson(join('dsh', 'desktop-runtime.json'))
  assert.equal(runtime.version, productVersion, 'Bundled DSH package version')
  assert.equal(metadata.release.version, productVersion, 'Bundled DSH release version')

  const ui = name => join('dsh', 'node_modules', '@deepseek-ai', 'dsh-client-ui-settings-' + name, 'lib', 'client.js')
  const feedback = join('dsh', 'node_modules', '@qinglion', 'dsh-client-ui-qingclaw-feedback', 'lib', 'index.js')
  const mismatches = []
  async function check(path, fields) {
    const code = (await archive.readFile(path)).toString('utf8')
    for (const [label, before, after] of fields) {
      const literal = /(["'\x60])([0-9A-Za-z.+-]+)\1/u
      const pattern = new RegExp(before.source + literal.source + after.source, 'gu')
      const matches = Array.from(code.matchAll(pattern), match => match[2])
      if (matches.length !== 1 || matches[0] !== version) {
        mismatches.push(label + ' (' + path + '): ' + JSON.stringify(matches))
      }
    }
  }
  await check(join('lib', 'main.js'), [
    ['desktop account', /\bfunction\s+desktopClientVersion\(\)\s*\{\s*return\s+/, /\s*;?\s*\}/],
  ])
  await check(ui('general'), [
    ['settings', /\bconst\s+version\s*=\s*/, /(?=[^{}]{0,100}\bconst\s+canUnlock\s*=)/],
  ])
  await check(ui('account'), [
    ['profile', /\baccountClientMetadata\(locale,\s*/, /\s*\)/],
    ['contact form', /\bversion:\s*/, /\s*,\s*width:\s*window\.screen\.width\b/],
  ])
  await check(feedback, [
    ['feedback', /\bversion:\s*version\.safeParse\(\s*/, /\s*\)\.data\b/],
  ])
  assert.equal(mismatches.length, 0, 'Expected exactly one ' + version + ' per client field. Found ' + mismatches.join(', '))
  console.log('Verified production identity, updater and client versions in', directory, version, 'DSH', productVersion)
  return manifest
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const resources = process.argv[2]
  const desktop = createRequire(resolve('apps/desktop/package.json'))
  const { readAsar } = desktop('app-builder-lib/out/asar/asar.js')
  const archive = await readAsar(join(resources, 'app.asar'))
  const feed = desktop('js-yaml').load(await readFile(join(resources, 'app-update.yml'), 'utf8'))
  await verifyPackagedIdentity(archive, feed, process.env.QINGCLAW_VERSION, process.env.QINGCLAW_ARCH,
    desktop('../cli/package.json').version)
}
