// One-time withdrawal, limited to the exact manifests validated before the operation.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { pathToFileURL } from 'node:url'
import { ossStore } from './preview-oss.mjs'

const before = {
  "arm64/stable-mac.yml": "d8ffec68b842a5b8ca66154236a4b8bb2d7d85db5b5d259347be2be5239262bf",
  "arm64/develop-mac.yml": "4c98d648bf755e78bbfa03f58dc717d005ddadec4983ef77281ca939bfb8f3f9",
  "x64/stable-mac.yml": "f3d3ddeea89cc5c5d164d447e3e169645d0932d36ebeed5bb4d09461f927b636",
  "x64/develop-mac.yml": "c5f60e0ea1fc4fe914ab2c0a4f1888e4f8f8cc6d79843958b8b48682b4553deb",
  "win-x64/stable.yml": "b2dbe92776adfc333a3fdad0a248fe4b19d028fab470c5e68b399e8c91d5694c",
  "win-x64/nightly.yml": "b2dbe92776adfc333a3fdad0a248fe4b19d028fab470c5e68b399e8c91d5694c",
  "win-x64/develop.yml": "c0fba5bf636735cf0d8063f10f56cf1e74e1ea19a2aa5148f67ad8ba8490c0c6"
}
const digest = text => createHash('sha256').update(text).digest('hex')
const targets = Object.keys(before).filter(key => key.includes('/develop'))
const fallback = key => key.replace('/develop', '/stable')

export async function withdraw(store) {
  async function check(key, final = false) {
    const body = await store.readFeed(key)
    const actual = digest(body)
    assert.ok(actual === before[fallback(key)] || (!final && actual === before[key]), key)
    assert.equal(await store.publicHash(key, true), actual, key)
    return body
  }
  assert.equal(targets.length, 3)
  for (const key of Object.keys(before)) await check(key)
  for (const key of targets) {
    const stable = await check(fallback(key))
    if (await check(key) !== stable) await store.setFeed(key, stable)
    await check(key, true)
    console.log('Verified', key, 'at 0.3.0-rc.5')
  }
  for (const key of Object.keys(before)) await check(key, true)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  assert.equal(process.env.GITHUB_REPOSITORY, 'qinglion/yuejuan-builder')
  assert.equal(process.env.GITHUB_REF, 'refs/heads/ci/qingclaw-develop-1228')
  assert.equal(process.env.GITHUB_EVENT_NAME, 'workflow_dispatch')
  await withdraw(ossStore())
}
