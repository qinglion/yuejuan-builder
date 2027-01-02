/** OSS adapter for immutable signed objects and the three mutable preview manifests only. */
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdtemp, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { checksum } from './retain-preview.mjs'

export const root = 'qingclaw/stable/desktop/'
export const origin = 'https://d.qinglion.com/' + root

export function ossStore(env = process.env, execute = spawnSync, request = fetch) {
  const { OSS_ENDPOINT: endpoint, OSS_ACCESS_KEY_ID: id, OSS_ACCESS_KEY_SECRET: secret,
    OSS_BUCKET_NAME: bucket, OSS_REGION: region } = env
  assert.ok(endpoint && id && secret && bucket, 'OSS configuration missing')
  const call = (args, optional = false) => {
    const result = execute('ossutil', [...args, '--endpoint', 'https://' + endpoint,
      '--region', region || 'oss-cn-hangzhou', '--access-key-id', id, '--access-key-secret', secret],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
    if (result.status === 0) return result.stdout
    // Do not surface command arguments, provider payloads or credentials.
    if (optional && /\bNoSuchKey\b/.test([result.stderr, result.stdout].join(' '))) return null
    throw new Error('OSS ' + (args[0] === 'api' ? args[1] : 'download') + ' failed, publication halted')
  }
  async function read(key, hash) {
    const temp = await mkdtemp(join(tmpdir(), 'preview-object-'))
    try {
      const file = join(temp, 'object')
      // A direct object GET distinguishes an absent key from a denied read or a prefix.
      if (call(['api', 'get-object', '--bucket', bucket, '--key', root + key, '--range', 'bytes=0-0'], true) === null) return null
      call(['cp', 'oss://' + bucket + '/' + root + key, file, '-f'])
      return hash ? await checksum(file) : await readFile(file, 'utf8')
    } finally {
      await rm(temp, { recursive: true, force: true })
    }
  }
  const put = (key, body, type, cache, flags = []) => call(['api', 'put-object', '--bucket', bucket,
    '--key', root + key, '--body', body, '--object-acl', 'public-read', '--content-type', type,
    '--cache-control', cache, ...flags])
  return {
    checkBucket() {
      // ossutil otherwise appends an elapsed-time line to JSON on stdout.
    const info = JSON.parse(call(['api', 'get-bucket-versioning', '--bucket', bucket, '--output-format', 'json', '--quiet']))
      // OSS forbid-overwrite requires an unversioned bucket. Never change its policy.
      assert.ok(info && typeof info === 'object' && !Array.isArray(info) &&
        !/enabled|suspended/i.test(JSON.stringify(info)), 'Preview requires an unversioned OSS bucket')
    },
    readFeed: key => read(key, false),
    existingHash: key => read(key, true),
    create({ key, file, type }) {
      assert.match(key, /\.(?:dmg|zip|exe|blockmap)$/)
      put(key, 'file://' + resolve(file), type, 'public, max-age=31536000, immutable', ['--forbid-overwrite', 'true'])
    },
    setFeed(key, text) {
      assert.ok(['arm64/develop-mac.yml', 'x64/develop-mac.yml', 'win-x64/develop.yml'].includes(key))
      put(key, text, 'application/x-yaml', 'no-store, no-cache, must-revalidate')
    },
    async publicHash(key, feed) {
      for (let retry = 0; ; retry++) {
        try {
          const response = await request(origin + key, {
            redirect: 'error', signal: AbortSignal.timeout(600_000), headers: { connection: 'close' },
          })
          assert.equal(response.status, 200, key)
          if (feed) assert.match(response.headers.get('cache-control') || '', /no-(store|cache)/i)
          const hash = createHash('sha256')
          for await (const chunk of response.body) hash.update(chunk)
          return hash.digest('hex')
        } catch (error) {
          if (retry >= 3 || !['UND_ERR_SOCKET', 'UND_ERR_RES_CONTENT_LENGTH_MISMATCH'].includes(error.cause?.code)) throw error
          console.warn('Connection closed while verifying', key, 'restarting download', retry + 1)
        }
      }
    },
  }
}
