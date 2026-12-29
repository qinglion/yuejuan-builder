/** Check the two update configurations inside the final Windows x64 installer. */
import assert from 'node:assert/strict'
import { verifyPackagedIdentity } from './verify-preview-identity.mjs'
import { execFileSync } from 'node:child_process'
import { mkdtemp, readFile, rm } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const [installer] = process.argv.slice(2)
const { QINGCLAW_DSH_ROOT, QINGCLAW_CHANNEL, QINGCLAW_WIN_UPDATE_URL, QINGCLAW_SIGNING_CERT_FILE } = process.env
if (!installer || !QINGCLAW_DSH_ROOT || !QINGCLAW_WIN_UPDATE_URL || !QINGCLAW_SIGNING_CERT_FILE || !['nightly', 'stable'].includes(QINGCLAW_CHANNEL)) {
  throw new Error('Installer path, QINGCLAW_DSH_ROOT, QINGCLAW_WIN_UPDATE_URL, QINGCLAW_CHANNEL and QINGCLAW_SIGNING_CERT_FILE are required')
}
const { resolveWindowsUpdatePublisher } = await import(pathToFileURL(join(QINGCLAW_DSH_ROOT, 'apps/desktop/scripts/windows-sign.mjs')))
const desktopRequire = createRequire(resolve(QINGCLAW_DSH_ROOT, 'apps/desktop/package.json'))
const { readAsar } = desktopRequire('app-builder-lib/out/asar/asar.js')
const yaml = desktopRequire('js-yaml')

const directory = await mkdtemp(join(tmpdir(), 'qingclaw-win-updater-'))
try {
  // Extract only the nested x64 payload and the two resource files. Read package.json in place inside ASAR.
  const extract = (archive, entries) => execFileSync('7z', ['e', '-y', '-bso0', '-bsp0', `-o${directory}`, '--', archive, ...entries])
  extract(resolve(installer), [join('$PLUGINSDIR', 'app-64.7z')])
  extract(join(directory, 'app-64.7z'), [join('resources', 'app.asar'), join('resources', 'app-update.yml')])

  const archive = await readAsar(join(directory, 'app.asar'))
  const feed = yaml.load(await readFile(join(directory, 'app-update.yml'), 'utf8'))
  const manifest = process.env.DEVELOP_PREVIEW === 'true'
    ? await verifyPackagedIdentity(archive, feed, process.env.QINGCLAW_VERSION, 'win-x64', desktopRequire('../cli/package.json').version)
    : await archive.readJson('package.json')
  assert.equal(manifest.dshDesktopUpdateChannel, QINGCLAW_CHANNEL, 'app.asar/package.json dshDesktopUpdateChannel')
  assert.equal(feed.channel, QINGCLAW_CHANNEL, 'app-update.yml channel')
  assert.equal(feed.url, QINGCLAW_WIN_UPDATE_URL, 'app-update.yml url')
  assert.deepEqual(feed.publisherName, [resolveWindowsUpdatePublisher(QINGCLAW_SIGNING_CERT_FILE)], 'app-update.yml publisherName')
  console.log(`Verified Windows installer update channel ${QINGCLAW_CHANNEL} at ${feed.url}`)
} finally {
  await rm(directory, { recursive: true, force: true })
}
