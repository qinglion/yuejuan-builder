/** Prepare unsigned Windows runtime code for eSigner, then verify and install its signed copies. */
import { createHash, randomUUID } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { copyFile, link, lstat, mkdir, readFile, readdir, rename, rm, writeFile } from 'node:fs/promises'
import { dirname, extname, join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { parseArgs } from 'node:util'

const batchSize = 100
const pathKey = path => process.platform === 'win32' ? resolve(path).toLowerCase() : resolve(path)

async function regularFile(path) {
  if (!(await lstat(path)).isFile()) throw new Error(`Expected a regular signing file: ${path}`)
}

async function fileHash(path) {
  await regularFile(path)
  const hash = createHash('sha256')
  for await (const chunk of createReadStream(path)) hash.update(chunk)
  return hash.digest('hex')
}

// Bind the signed artifact to its exact unsigned image. Only the PE checksum and security
// directory, zero alignment padding, and a trailing WIN_CERTIFICATE may change when signing.
async function peImage(path, signed) {
  await regularFile(path)
  const bytes = await readFile(path)
  const fail = () => { throw new Error(`Unexpected PE or Authenticode layout: ${path}`) }
  if (bytes.length < 64 || bytes.readUInt16LE(0) !== 0x5a4d) fail()
  const header = bytes.readUInt32LE(60)
  const optional = header + 24
  if (header < 64 || optional + 2 > bytes.length || bytes.readUInt32LE(header) !== 0x4550) fail()
  const magic = bytes.readUInt16LE(optional)
  const directories = magic === 0x10b ? optional + 96 : magic === 0x20b ? optional + 112 : 0
  const security = directories + 4 * 8
  const headerEnd = optional + bytes.readUInt16LE(header + 20)
  if (!directories || headerEnd > bytes.length || security + 8 > headerEnd || bytes.readUInt32LE(directories - 4) < 5) fail()
  const suffix = bytes.readUInt16LE(header + 22) & 0x2000 ? '.dll' : '.exe'
  const offset = bytes.readUInt32LE(security)
  const size = bytes.readUInt32LE(security + 4)
  let end = bytes.length
  if (signed) {
    if (offset < headerEnd || offset % 8 || size < 8 || offset + size !== end) fail()
    const length = bytes.readUInt32LE(offset)
    if (length < 8 || Math.ceil(length / 8) * 8 !== size || bytes.readUInt16LE(offset + 4) !== 0x200 || bytes.readUInt16LE(offset + 6) !== 2) fail()
    end = offset
  } else if (offset && size && offset + size <= end) {
    // An occupied certificate table on a NotSigned input needs investigation. An upstream
    // generated PE can instead contain a dangling directory, which signing legitimately clears.
    fail()
  }
  bytes.fill(0, optional + 64, optional + 68)
  bytes.fill(0, security, security + 8)
  const aligned = Math.ceil(end / 8) * 8
  const hash = createHash('sha256').update(bytes.subarray(0, end)).update(Buffer.alloc(aligned - end)).digest('hex')
  return { hash, aligned, suffix }
}

function requireSigner(signature, thumbprint, path) {
  if (signature.status !== 'Valid' || !signature.timestamped || signature.thumbprint?.toUpperCase() !== thumbprint) {
    throw new Error(`Expected a valid timestamped signature from ${thumbprint}: ${path} (${signature.status})`)
  }
}

async function inventory(options, upstream) {
  const unique = new Map()
  const rootsWithCode = []
  for (const root of options.runtime) {
    const scan = await upstream.windowsRuntimeCode(root)
    for (const file of scan) unique.set(pathKey(file), file)
    if (scan.length) rootsWithCode.push(root)
  }
  if (options.main && (!options.runtime.some(root => pathKey(root) === pathKey(dirname(options.main)))
    || extname(options.main).toLowerCase() !== '.exe' || !unique.has(pathKey(options.main)))) {
    throw new Error(`Main executable missing from runtime: ${options.main}`)
  }
  if (options.frame) {
    await regularFile(options.frame)
    unique.set(pathKey(options.frame), options.frame)
  }
  if (!unique.size) throw new Error('No Windows code found')
  return { files: [...unique.values()].sort(), rootsWithCode }
}

async function verifyImage(path, group, signed) {
  const image = await peImage(path, signed)
  if (image.hash !== group.image.hash || image.aligned !== group.image.aligned || image.suffix !== group.image.suffix) {
    throw new Error(`Signed PE content differs from its unsigned input: ${path}`)
  }
}

function payloadPath(options, group) {
  return group.batch ? join(options.work, 'output', group.batch, group.name) : join(options.work, 'cached', group.name)
}

async function cacheHit(path) {
  try { await regularFile(path); return true }
  catch (error) { if (error.code === 'ENOENT') return false; throw error }
}

function context({ runtime, main, frame, thumbprint }) {
  return { runtime: runtime.map(pathKey), main: main && pathKey(main), frame: frame && pathKey(frame), thumbprint }
}

export async function planSigning(options, upstream) {
  const { files } = await inventory(options, upstream)
  const signatures = await upstream.inspectSignaturesBatched(files)
  const owned = new Set([options.main, options.frame].filter(Boolean).map(pathKey))
  const entries = []
  const pending = new Map()
  for (const [index, path] of files.entries()) {
    const signature = signatures[index]
    if (!['Valid', 'NotSigned'].includes(signature.status)) throw new Error(`Refusing ${signature.status} signature: ${path}`)
    if (signature.status === 'Valid' && owned.has(pathKey(path))) requireSigner(signature, options.thumbprint, path)
    const digest = await fileHash(path)
    entries.push({ path, digest, unsigned: signature.status === 'NotSigned' })
    if (signature.status === 'NotSigned' && !pending.has(digest)) pending.set(digest, path)
  }
  await mkdir(options.work, { recursive: true })
  if ((await readdir(options.work)).length) throw new Error(`Plan requires an empty work directory: ${options.work}`)
  const batches = []
  const groups = []
  const hits = []
  let requested = 0
  for (const [digest, path] of pending) {
    const image = await peImage(path, false)
    const name = digest + image.suffix
    const group = { digest, image, name, batch: null }
    const cached = options.cache && join(options.cache, options.thumbprint, name)
    if (cached && await cacheHit(cached)) {
      const local = payloadPath(options, group)
      await mkdir(dirname(local), { recursive: true })
      await copyFile(cached, local)
      await verifyImage(local, group, true)
      hits.push(local)
    } else {
      if (requested % batchSize === 0) batches.push(String(batches.length + 1).padStart(3, '0'))
      group.batch = batches.at(-1)
      const input = join(options.work, 'input', group.batch, name)
      await mkdir(dirname(input), { recursive: true })
      await copyFile(path, input)
      if (await fileHash(input) !== digest) throw new Error(`Input changed during staging: ${path}`)
      requested++
    }
    groups.push(group)
  }
  const restored = await upstream.inspectSignaturesBatched(hits)
  hits.forEach((path, index) => requireSigner(restored[index], options.thumbprint, path))
  const unsignedCopies = entries.filter(entry => entry.unsigned).length
  const summary = { inventory: files.length, preserved: files.length - unsignedCopies, unsignedCopies, uniqueUnsigned: groups.length,
    cacheHits: hits.length, signaturesRequested: requested,
    batches: batches.map(id => ({ id, count: groups.filter(group => group.batch === id).length })) }
  const plan = { version: 1, context: context(options), entries, groups, batches, summary }
  await writeFile(join(options.work, 'plan.json'), JSON.stringify(plan), { flag: 'wx' })
  console.log(`Windows PE signing plan: ${JSON.stringify(summary)}`)
  return plan
}

async function replaceWithVerifiedCopy(source, destination, expected) {
  const temporary = join(dirname(destination), `.signing-${randomUUID()}`)
  try {
    await copyFile(source, temporary)
    if (await fileHash(temporary) !== expected) throw new Error(`Signed payload changed during copy: ${source}`)
    await rename(temporary, destination)
  } finally { await rm(temporary, { force: true }) }
}

async function publishCache(source, destination, expected) {
  if (await cacheHit(destination) && await fileHash(destination) === expected) return
  await mkdir(dirname(destination), { recursive: true })
  const temporary = join(dirname(destination), `.signing-${randomUUID()}`)
  try {
    await copyFile(source, temporary)
    if (await fileHash(temporary) !== expected) throw new Error(`Signed payload changed before caching: ${source}`)
    // Same-directory hard link atomically publishes a complete, immutable entry. Other runs may win.
    try { await link(temporary, destination) }
    catch (error) { if (error.code !== 'EEXIST') throw error }
  } finally { await rm(temporary, { force: true }) }
}

async function readPlan(options) {
  const plan = JSON.parse(await readFile(join(options.work, 'plan.json'), 'utf8'))
  if (plan.version !== 1 || JSON.stringify(plan.context) !== JSON.stringify(context(options))) throw new Error('Signing plan context changed')
  return plan
}

async function verifiedOutputs(options, upstream, groups) {
  const signed = new Map()
  const candidates = groups.map(group => payloadPath(options, group))
  const signatures = await upstream.inspectSignaturesBatched(candidates)
  for (const [index, group] of groups.entries()) {
    const path = candidates[index]
    requireSigner(signatures[index], options.thumbprint, path)
    await verifyImage(path, group, true)
    signed.set(group.digest, { path, hash: await fileHash(path) })
  }
  return signed
}

async function cacheOutputs(options, signed, groups) {
  for (const group of groups) {
    const candidate = signed.get(group.digest)
    await publishCache(candidate.path, join(options.cache, options.thumbprint, group.name), candidate.hash)
  }
}

// Persist a completed batch immediately so a later cloud failure can resume from cached
// outputs. Verify both the original staged inputs and every output before publishing any.
export async function checkpointSigning(options, upstream) {
  const plan = await readPlan(options)
  if (!options.cache || !plan.batches.includes(options.batch)) throw new Error('Checkpoint requires --cache and a planned --batch')
  const groups = plan.groups.filter(group => group.batch === options.batch)
  for (const group of groups) {
    const path = join(options.work, 'input', group.batch, group.name)
    if (await fileHash(path) !== group.digest) throw new Error(`Unsigned batch input changed: ${path}`)
    await verifyImage(path, group, false)
  }
  const signed = await verifiedOutputs(options, upstream, groups)
  await cacheOutputs(options, signed, groups)
  console.log(`Cached ${groups.length} verified signed PE files from batch ${options.batch}`)
}

export async function applySigning(options, upstream) {
  const plan = await readPlan(options)
  const { files, rootsWithCode } = await inventory(options, upstream)
  if (files.length !== plan.entries.length || files.some((file, index) => pathKey(file) !== pathKey(plan.entries[index].path))) {
    throw new Error('PE inventory changed after signing was planned')
  }
  const signed = await verifiedOutputs(options, upstream, plan.groups)
  // Check all inputs before changing any of them. An interrupted apply may have already
  // installed this exact signed output at a subset of destinations; those are safe to keep.
  const copies = []
  for (const entry of plan.entries) {
    const current = await fileHash(entry.path)
    const candidate = entry.unsigned && signed.get(entry.digest)
    if (candidate && current === candidate.hash) continue
    if (current !== entry.digest) throw new Error(`Signing target changed since planning: ${entry.path}`)
    if (entry.unsigned) {
      if (!candidate) throw new Error(`Missing signed payload: ${entry.path}`)
      copies.push({ ...candidate, destination: entry.path })
    }
  }
  for (const copy of copies) await replaceWithVerifiedCopy(copy.path, copy.destination, copy.hash)
  for (const root of rootsWithCode) await upstream.verifyWindowsCode(root)
  const owned = [options.main, options.frame].filter(Boolean)
  const checked = await upstream.inspectSignaturesBatched(owned)
  owned.forEach((path, index) => requireSigner(checked[index], options.thumbprint, path))
  if (options.cache) await cacheOutputs(options, signed, plan.groups.filter(group => group.batch))
  console.log(`Verified ${files.length} PE files (${owned.length} with explicit signer checks)`)
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const [mode, ...args] = process.argv.slice(2)
  const keys = ['desktop', 'runtime', 'main', 'frame', 'work', 'thumbprint', 'cache', 'batch']
  const { values } = parseArgs({ args, options: Object.fromEntries(keys.map(key => [key, { type: 'string', multiple: key === 'runtime' }])) })
  for (const key of ['desktop', 'runtime', 'work', 'thumbprint']) if (!values[key]) throw new Error(`Missing --${key}`)
  values.runtime = [...new Set(values.runtime.map(path => resolve(path)))]
  for (const key of ['desktop', 'main', 'frame', 'work', 'cache']) if (values[key]) values[key] = resolve(values[key])
  values.thumbprint = values.thumbprint.toUpperCase()
  if (!/^[A-F\d]{40}$/u.test(values.thumbprint)) throw new Error('Expected 40 hex digits for --thumbprint')
  const scripts = join(values.desktop, 'scripts')
  const { windowsRuntimeCode, verifyWindowsCode } = await import(pathToFileURL(join(scripts, 'windows-runtime-signature.mjs')))
  const { inspectSignaturesBatched } = await import(pathToFileURL(join(scripts, 'windows-signature-batch.mjs')))
  const operations = { plan: planSigning, checkpoint: checkpointSigning, apply: applySigning }
  if (!Object.hasOwn(operations, mode)) throw new Error('Expected plan, checkpoint or apply')
  await operations[mode](values, { windowsRuntimeCode, inspectSignaturesBatched, verifyWindowsCode })
}
