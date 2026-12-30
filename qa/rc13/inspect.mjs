/** Verify the signed installed application and actual packaged OCR entry, without executing it. */
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { closeSync, fstatSync, openSync, readFileSync, readSync } from 'node:fs'
import { join } from 'node:path'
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
  return manifest
}

function readArchive(path) {
  const fd = openSync(path, 'r')
  const size = fstatSync(fd).size
  function bytes(position, length) {
    assert.ok(Number.isSafeInteger(position) && position >= 0 && Number.isSafeInteger(length)
      && length > 0 && length <= 64 * 1024 * 1024 && position + length <= size, 'Archive range')
    const data = Buffer.alloc(length)
    let offset = 0
    while (offset < length) {
      const n = readSync(fd, data, offset, length - offset, position + offset)
      assert.ok(n > 0)
      offset += n
    }
    return data
  }
  const prefix = bytes(0, 16)
  const header = prefix.readUInt32LE(4)
  const length = prefix.readUInt32LE(12)
  assert.ok(prefix.readUInt32LE(0) === 4 && prefix.readUInt32LE(8) + 4 === header
    && length <= header - 8 && header - 8 < length + 4, 'Invalid ASAR header')
  const tree = JSON.parse(bytes(16, length).toString('utf8'))
  function readFile(member) {
    let node = tree
    for (const key of member.split(/[\\/]/)) node = node.files[key]
    assert.ok(!node.unpacked && !node.link && /^\d+$/.test(node.offset), member)
    const data = bytes(8 + header + Number(node.offset), node.size)
    assert.equal(node.integrity.algorithm, 'SHA256')
    assert.equal(createHash('sha256').update(data).digest('hex'), node.integrity.hash, member)
    return data
  }
  return { readFile, readJson: member => JSON.parse(readFile(member).toString('utf8')), close: () => closeSync(fd) }
}

export async function inspect(resources, arch, expected) {
  const lines = readFileSync(join(resources, 'app-update.yml'), 'utf8').split(/\r?\n/)
  const feed = {}
  for (const field of ['url', 'provider', 'channel']) {
    const found = lines.filter(line => line.startsWith(field + ':'))
    assert.equal(found.length, 1, field)
    feed[field] = found[0].slice(field.length + 1).trim().replace(/^(['"])(.+)\1$/, '$2')
  }
  const archive = readArchive(join(resources, 'app.asar'))
  try {
    const app = await verifyPackagedIdentity(archive, feed, expected.version, arch, '0.4.0-rc.1')
    assert.equal(app.name, 'qingclaw')
    assert.equal(app.dshBuildCommit, expected.client)
    const plugin = '@qinglion/dsh-llm-qingclaw-account'
    const dir = 'dsh/node_modules/' + plugin + '/'
    const metadata = archive.readJson(dir + 'package.json')
    assert.equal(metadata.name, plugin)
    assert.equal(metadata.main, 'lib/index.js')
    assert.equal(metadata.exports['.'].default, './lib/index.js')
    const js = archive.readFile(dir + metadata.main)
    const digest = createHash('sha256').update(js).digest('hex')
    assert.equal(digest, expected.ocr, 'OCR implementation differs from the accepted entry')
    return { version: app.version, client: app.dshBuildCommit, entry: dir + metadata.main, sha256: digest,
      bytes: js.length, deployment: app.qingclawDesktopDeployment, channel: feed.channel, url: feed.url,
      platform: app.qingclawPlatformOrigin, inference: app.qingclawInferenceOrigin }
  } finally { archive.close() }
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const expected = JSON.parse(readFileSync(new URL('./target.json', import.meta.url)))
  console.log(JSON.stringify(await inspect(process.argv[2], process.argv[3], expected)))
}
