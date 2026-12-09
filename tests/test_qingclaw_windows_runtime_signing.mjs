import assert from 'node:assert/strict'
import { copyFile, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { applySigning, checkpointSigning, planSigning } from '../scripts/qingclaw/windows-runtime-signing.mjs'

const own = 'A'.repeat(40)
const vendor = 'B'.repeat(40)
const security = 128 + 24 + 112 + 32

// Small PE32+ fixtures exercise the PE image comparison. The injected public-key verifier
// handles statuses only; the Windows smoke uses real Get-AuthenticodeSignature.
function image(text, dll = true) {
  const header = Buffer.alloc(512)
  header.write('MZ')
  header.writeUInt32LE(128, 60)
  header.write('PE\0\0', 128)
  header.writeUInt16LE(240, 148)
  header.writeUInt16LE(dll ? 0x2000 : 2, 150)
  header.writeUInt16LE(0x20b, 152)
  header.writeUInt32LE(16, 152 + 108)
  return Buffer.concat([header, Buffer.from(text)])
}

function sign(bytes, who = 1) {
  const offset = Math.ceil(bytes.length / 8) * 8
  const output = Buffer.alloc(offset + 16)
  bytes.copy(output)
  output.writeUInt32LE(1234, 152 + 64)
  output.writeUInt32LE(offset, security)
  output.writeUInt32LE(16, security + 4)
  output.writeUInt32LE(16, offset)
  output.writeUInt16LE(0x200, offset + 4)
  output.writeUInt16LE(2, offset + 6)
  output[offset + 8] = who
  return output
}

async function inspectSignaturesBatched(paths) {
  return Promise.all(paths.map(async path => {
    const bytes = await readFile(path)
    const offset = bytes.readUInt32LE(security)
    if (!offset) return { status: 'NotSigned', timestamped: false, thumbprint: null }
    const who = bytes[offset + 8]
    return { status: who === 3 ? 'HashMismatch' : 'Valid', timestamped: who !== 4, thumbprint: who === 2 ? vendor : own }
  }))
}

async function windowsRuntimeCode(root) {
  const files = []
  for (const entry of await readdir(root, { withFileTypes: true })) {
    const path = join(root, entry.name)
    if (entry.isDirectory()) files.push(...await windowsRuntimeCode(path))
    else if ((await readFile(path)).subarray(0, 2).toString() === 'MZ') files.push(path)
  }
  return files
}

const upstream = { inspectSignaturesBatched, windowsRuntimeCode, async verifyWindowsCode(root) {
  for (const signature of await inspectSignaturesBatched(await windowsRuntimeCode(root))) assert.equal(signature.status, 'Valid')
} }

async function setup(t) {
  const dir = await mkdtemp(join(tmpdir(), 'qingclaw-runtime-signing-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const runtime = join(dir, 'runtime')
  const duplicateRoot = join(runtime, 'libs')
  const emptyRoot = join(dir, 'empty')
  await mkdir(duplicateRoot, { recursive: true })
  await mkdir(emptyRoot)
  const main = join(runtime, '青狮.exe')
  const frame = join(dir, 'window-frame.dll')
  const native = join(duplicateRoot, 'native.node')
  const pyd = join(duplicateRoot, 'fast.pyd')
  const executable = join(runtime, 'helper')
  const supplier = join(runtime, 'vendor.dll')
  await writeFile(main, image('main', false))
  await writeFile(frame, image('frame'))
  await writeFile(native, image('library'))
  await writeFile(pyd, image('library'))
  await writeFile(executable, image('console', false))
  await writeFile(supplier, sign(image('vendor'), 2))
  const options = { runtime: [runtime, duplicateRoot, emptyRoot], main, frame, work: join(dir, 'work'), cache: join(dir, 'cache'), thumbprint: own }
  return { dir, options, main, frame, native, pyd, supplier }
}

async function fakeCloud(options, plan) {
  for (const group of plan.groups.filter(group => group.batch)) {
    const input = join(options.work, 'input', group.batch, group.name)
    const output = join(options.work, 'output', group.batch, group.name)
    await mkdir(dirname(output), { recursive: true })
    await writeFile(output, sign(await readFile(input)))
  }
}

test('complete sign, preserve and reuse flow, including nested roots and extensionless code', async t => {
  const { options, native, pyd, supplier, dir } = await setup(t)
  const original = await readFile(supplier)
  const plan = await planSigning(options, upstream)
  assert.deepEqual(plan.summary, { inventory: 6, preserved: 1, unsignedCopies: 5, uniqueUnsigned: 4,
    cacheHits: 0, signaturesRequested: 4, batches: [{ id: '001', count: 4 }] })
  assert.equal(plan.groups.filter(group => group.name.endsWith('.exe')).length, 2)
  assert.equal(plan.groups.filter(group => group.name.endsWith('.dll')).length, 2)
  await fakeCloud(options, plan)
  await applySigning(options, upstream)
  await applySigning(options, upstream)
  assert.deepEqual(await readFile(native), await readFile(pyd))
  assert.deepEqual(await readFile(supplier), original)
  await writeFile(pyd, image('library'))
  const second = { ...options, work: join(dir, 'second'), main: undefined, frame: undefined }
  const cached = await planSigning(second, upstream)
  assert.equal(cached.summary.cacheHits, 1)
  assert.deepEqual(cached.batches, [])
  await applySigning(second, upstream)
  assert.deepEqual(await readFile(pyd), await readFile(native))
})

test('refuse a swapped signed PE in cloud output or persistent cache before replacing any target', async t => {
  const { options, native, main, dir } = await setup(t)
  const original = await readFile(native)
  const plan = await planSigning(options, upstream)
  await fakeCloud(options, plan)
  const group = plan.groups[0]
  const output = join(options.work, 'output', group.batch, group.name)
  await writeFile(output, sign(image('other')))
  await assert.rejects(applySigning(options, upstream), /PE content differs/)
  assert.deepEqual(await readFile(native), original)
  await fakeCloud(options, plan)
  await applySigning(options, upstream)
  await writeFile(native, original)
  const libraryGroup = plan.groups.find(group => plan.entries.find(entry => entry.path === native).digest === group.digest)
  await copyFile(main, join(options.cache, own, libraryGroup.name))
  await assert.rejects(planSigning({ ...options, work: join(dir, 'again') }, upstream), /PE content differs/)
})

test('reject invalid signatures, wrong owned identity, missing timestamp and a changed input', async t => {
  const { options, native, main, frame } = await setup(t)
  await writeFile(native, sign(image('bad'), 3))
  await assert.rejects(planSigning(options, upstream), /Refusing HashMismatch/)
  await writeFile(native, image('library'))
  await writeFile(main, sign(image('main', false), 2))
  await assert.rejects(planSigning(options, upstream), /Expected a valid timestamped signature/)
  await writeFile(main, image('main', false))
  await writeFile(frame, sign(image('frame'), 4))
  await assert.rejects(planSigning(options, upstream), /Expected a valid timestamped signature/)
  await writeFile(frame, image('frame'))
  const plan = await planSigning(options, upstream)
  await fakeCloud(options, plan)
  await writeFile(native, image('unexpected change'))
  await assert.rejects(applySigning(options, upstream), /changed since planning/)
  assert.deepEqual(await readFile(frame), image('frame'))
})

test('split sign requests at 100 unique images', async t => {
  const { options } = await setup(t)
  await Promise.all(Array.from({ length: 97 }, (_, i) => writeFile(join(options.runtime[0], `part-${i}.pyd`), image(`part${i}`))))
  const plan = await planSigning(options, upstream)
  assert.deepEqual(plan.batches, ['001', '002'])
  assert.deepEqual(plan.summary.batches.map(batch => batch.count), [100, 1])
})


test('checkpoint persists a completed batch without changing the inputs; fresh plans reuse it', async t => {
  const { options, dir, native } = await setup(t)
  const original = await readFile(native)
  const plan = await planSigning(options, upstream)
  await fakeCloud(options, plan)
  const checkpoint = { ...options, batch: plan.batches[0] }
  await assert.rejects(checkpointSigning({ ...options, batch: '404' }, upstream), /planned --batch/)
  const group = plan.groups.at(-1)
  const output = join(options.work, 'output', group.batch, group.name)
  await writeFile(output, sign(image('swap')))
  await assert.rejects(checkpointSigning(checkpoint, upstream), /PE content differs/)
  await assert.rejects(readdir(options.cache), { code: 'ENOENT' })
  await fakeCloud(options, plan)
  await checkpointSigning(checkpoint, upstream)
  assert.deepEqual(await readFile(native), original)
  const next = { ...options, work: join(dir, 'next') }
  const retry = await planSigning(next, upstream)
  assert.equal(retry.summary.cacheHits, 4)
  assert.deepEqual(retry.batches, [])
  await applySigning(next, upstream)
})
