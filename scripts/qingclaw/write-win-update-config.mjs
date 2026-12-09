#!/usr/bin/env node
/** Write the updater feed configuration the unsigned DSH Windows build omits. */
import { mkdir, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const unpacked = process.env.QINGCLAW_WIN_UNPACKED
const updateUrl = process.env.QINGCLAW_WIN_UPDATE_URL
const channel = process.env.QINGCLAW_CHANNEL || 'nightly'
const dshRoot = process.env.QINGCLAW_DSH_ROOT
const certificate = process.env.QINGCLAW_SIGNING_CERT_FILE
if (!unpacked || !updateUrl || !dshRoot || !certificate) {
  throw new Error('QINGCLAW_WIN_UNPACKED, QINGCLAW_WIN_UPDATE_URL, QINGCLAW_DSH_ROOT and QINGCLAW_SIGNING_CERT_FILE are required')
}
if (!['nightly', 'stable'].includes(channel)) throw new Error('QINGCLAW_CHANNEL must be nightly or stable')
const { resolveWindowsUpdatePublisher } = await import(pathToFileURL(join(dshRoot, 'apps/desktop/scripts/windows-sign.mjs')))
const publisher = resolveWindowsUpdatePublisher(certificate)

const resources = join(unpacked, 'resources')
await mkdir(resources, { recursive: true })
await writeFile(join(resources, 'app-update.yml'), [
  'provider: generic',
  `url: ${updateUrl}`,
  `channel: ${channel}`,
  'updaterCacheDirName: qingclaw-updater',
  `publisherName: ${JSON.stringify([publisher])}`,
  '',
].join('\n'))
process.stdout.write(`Wrote ${join(resources, 'app-update.yml')}\n`)
