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
  console.log('Verified production identity, service origins and updater in', directory, version)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const resources = process.argv[2]
  const desktop = createRequire(resolve('apps/desktop/package.json'))
  const { readAsarJson } = desktop('app-builder-lib/out/asar/asar.js')
  const manifest = await readAsarJson(join(resources, 'app.asar'), 'package.json')
  const feed = desktop('js-yaml').load(await readFile(join(resources, 'app-update.yml'), 'utf8'))
  verifyIdentity(manifest, feed, process.env.QINGCLAW_VERSION, process.env.QINGCLAW_ARCH)
}
