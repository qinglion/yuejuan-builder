/** Distribute a checked production-identity preview without moving any stable/nightly feed. */
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFile, readdir, stat } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { dirname, join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { branch, checksum, payloads, targets } from './retain-preview.mjs'
import { origin, ossStore } from './preview-oss.mjs'

// The Linux distribution job uses the semver library bundled with setup-node's npm.
const semver = createRequire(resolve(dirname(process.execPath), '../lib/node_modules/npm/package.json'))('semver')
const types = { zip: 'application/zip', dmg: 'application/x-apple-diskimage', blockmap: 'application/octet-stream',
  exe: 'application/vnd.microsoft.portable-executable' }

export async function plan(directory, expected) {
  const { version, client, builder, runs } = expected
  const files = [], feeds = []
  for (const target of targets) {
    const win = target === 'win-x64'
    const dir = target.replace(/^mac-/, '')
    const folder = join(directory, dir)
    const names = payloads(version, target)
    const receipt = JSON.parse(await readFile(join(folder, 'receipt.json'), 'utf8'))
    assert.deepEqual((await readdir(folder)).sort(), [...names, 'receipt.json'].sort())
    const hashes = {}
    for (const name of names) {
      const file = join(folder, name)
      hashes[name] = await checksum(file)
      if (name.endsWith('.yml')) continue
      const key = win ? name : name.endsWith('.dmg') ? name.replace('-mac-', '-macos-') : dir + '/' + name
      files.push({ key, file, digest: hashes[name], type: types[name.split('.').at(-1)] })
    }
    assert.deepEqual(receipt, { version, target, client, builder, ...runs[win ? 'windows' : 'macos'], files: hashes },
      `Wrong build, attempt or package digest for ${target}`)
    // Only the eight payloads are copied. Generate the three public manifests from those bytes.
    const binary = join(folder, names[0])
    const sha = await checksum(binary, 'sha512', 'base64')
    const url = win ? origin + names[0] : names[0]
    const size = (await stat(binary)).size
    const text = `version: ${version}\nfiles:\n  - url: ${url}\n    sha512: ${sha}\n    size: ${size}\npath: ${url}\nsha512: ${sha}\n`
    feeds.push({ key: win ? 'win-x64/develop.yml' : dir + '/develop-mac.yml', text })
  }
  assert.equal(new Set(files.map(item => item.key)).size, 8)
  return { version, files, feeds }
}

const live = ['arm64/stable-mac.yml', 'x64/stable-mac.yml', 'win-x64/stable.yml', 'win-x64/nightly.yml']
const writable = ['arm64/develop-mac.yml', 'x64/develop-mac.yml', 'win-x64/develop.yml']

async function readHeads(candidate, store) {
  const heads = new Map()
  for (const key of [...live, ...writable]) {
    const text = await store.readFeed(key)
    const feed = candidate.feeds.find(f => f.key === key)
    if (text === null) {
      assert.ok(feed, 'Missing production feed ' + key)
    } else if (text !== feed?.text) {
      const fields = text.split(/\r?\n/).filter(line => /^version:/.test(line))
      assert.equal(fields.length, 1, 'Invalid version in ' + key)
      const previous = fields[0].slice(8).trim().replace(/^(['"])(.+)\1$/, '$2')
      assert.ok(semver.valid(previous) && semver.gt(candidate.version, previous), 'Version must increase over ' + key)
    }
    heads.set(key, text)
  }
  return heads
}

export async function distribute(candidate, store) {
  assert.deepEqual(candidate.feeds.map(item => item.key), writable)
  await store.checkBucket()
  const heads = await readHeads(candidate, store)
  const missing = []
  for (const item of candidate.files) {
    const existing = await store.existingHash(item.key)
    if (existing === null) missing.push(item)
    else assert.equal(existing, item.digest, 'Refuse to replace ' + item.key)
  }
  for (const item of missing) await store.create(item)
  // No feed moves before every public file, including blockmaps, matches the build.
  for (const item of candidate.files) {
    assert.equal(await store.publicHash(item.key), item.digest, 'Published bytes differ: ' + item.key)
  }
  assert.deepEqual(await readHeads(candidate, store), heads, 'Feed changed during upload')
  for (const { key, text } of candidate.feeds) {
    if (heads.get(key) !== text) await store.setFeed(key, text)
    const digest = createHash('sha256').update(text).digest('hex')
    assert.equal(await store.publicHash(key, true), digest, 'Published feed differs: ' + key)
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  assert.equal(process.env.GITHUB_REF, 'refs/heads/' + branch)
  assert.equal(process.env.QINGCLAW_CHANNEL, 'develop')
  assert.equal(process.env.QINGCLAW_QUALITY, 'stable')
  assert.ok(['--check', '--publish'].includes(process.argv[2]))
  const expected = JSON.parse(await readFile('expected.json', 'utf8'))
  assert.equal(expected.client, process.env.QINGCLAW_DSH_SHA)
  assert.equal(expected.version, process.env.QINGCLAW_VERSION)
  const candidate = await plan('artifacts', expected)
  console.log('Verified preview objects:', candidate.files.map(({ key, digest }) => ({ key, digest })))
  console.log('Only writable feeds:', candidate.feeds.map(item => item.key))
  if (process.argv[2] === '--publish') {
    assert.equal(process.env.REQUESTED_PUBLISH, 'true')
    await distribute(candidate, ossStore())
  }
}
