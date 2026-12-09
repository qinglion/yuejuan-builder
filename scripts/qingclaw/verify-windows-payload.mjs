/** Compare the application shipped inside NSIS with its signed build directory. */
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { createReadStream, lstatSync } from 'node:fs'
import { readFile, readdir, stat } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

async function indexFiles(root, directory = '', result = new Map()) {
  for (const entry of await readdir(join(root, directory), { withFileTypes: true })) {
    const path = join(directory, entry.name)
    if (entry.isDirectory()) await indexFiles(root, path, result)
    else if (entry.isFile()) result.set(path, join(root, path))
    else throw new Error(`Expected a regular file or directory in ${root}: ${path}`)
  }
  return result
}

async function digest(path) {
  const hash = createHash('sha256')
  for await (const chunk of createReadStream(path)) hash.update(chunk)
  return hash.digest('hex')
}

function indexUnpacked(entries, directory, result) {
  for (const [name, node] of Object.entries(entries)) {
    const path = join(directory, name)
    if (node.files) indexUnpacked(node.files, path, result)
    else if (node.unpacked) {
      assert.ok(!node.link && node.integrity, `Missing unpacked ASAR file integrity: ${path}`)
      result.set(path, node)
    }
  }
}

// Electron checks the ASAR header against this resource in the signed launcher.
function verifyLauncherIntegrity(executableBytes, header, resedit) {
  const executable = resedit.NtExecutable.from(executableBytes, { ignoreCert: true })
  const resources = resedit.NtExecutableResource.from(executable)
  const entries = resources.entries.filter(entry => entry.type === 'INTEGRITY' && entry.id === 'ELECTRONASAR')
  assert.equal(entries.length, 1, 'Missing or ambiguous Electron ASAR integrity resource')
  const rows = JSON.parse(Buffer.from(entries[0].bin).toString('utf8'))
  const appRows = rows.filter(row => row.file === 'resources\\app.asar')
  assert.equal(appRows.length, 1, 'Missing or ambiguous resources/app.asar in Electron integrity resource')
  assert.equal(appRows[0].alg, 'SHA256', 'Electron ASAR integrity algorithm')
  assert.equal(appRows[0].value, createHash('sha256').update(header).digest('hex'), 'Electron ASAR header digest')
}

const [source, payload, installer] = process.argv.slice(2)
const checkout = process.env.QINGCLAW_DSH_ROOT
if (!source || !payload || !installer || !checkout) {
  throw new Error('Signed application directory, extracted payload, NSIS members and QINGCLAW_DSH_ROOT are required')
}
const desktopRequire = createRequire(resolve(checkout, 'apps/desktop/package.json'))
const builderRequire = createRequire(desktopRequire.resolve('app-builder-lib/package.json'))
const { readAsarHeader } = desktopRequire('app-builder-lib/out/asar/asar.js')
const { getFileIntegrity } = builderRequire('@electron/asar/lib/integrity.js')
const { QINGCLAW_DISTRIBUTION } = await import(pathToFileURL(join(checkout, 'distribution/qingclaw.mjs')))
const { verifyWindowsCode, windowsRuntimeCode } = await import(pathToFileURL(join(checkout, 'apps/desktop/scripts/windows-runtime-signature.mjs')))
const asar = join('resources', 'app.asar')
const { header } = await readAsarHeader(join(payload, asar))
verifyLauncherIntegrity(await readFile(join(payload, QINGCLAW_DISTRIBUTION.productName + '.exe')), header, builderRequire('resedit'))
const unpacked = new Map()
indexUnpacked(JSON.parse(header).files, asar + '.unpacked', unpacked)

const [reference, actual] = await Promise.all([indexFiles(source), indexFiles(payload)])
// electron-builder can place pre-compressed media under $INSTDIR outside app-64.7z.
// Some 7-Zip NSIS versions strip that directory variable when extracting members.
for (const parent of [installer, join(installer, '$INSTDIR')]) {
  const resources = join(parent, 'resources')
  const directory = lstatSync(resources, { throwIfNoEntry: false })
  if (!directory) continue
  assert.ok(directory.isDirectory(), `Unexpected NSIS resources directory: ${resources}`)
  if ((await windowsRuntimeCode(resources)).length) throw new Error('Found executable code outside the application archive')
  for (const [name, file] of await indexFiles(parent, 'resources')) {
    assert.ok(!actual.has(name), `Duplicate NSIS application member: ${name}`)
    actual.set(name, file)
  }
}
for (const path of reference.keys()) assert.ok(actual.has(path), `Missing NSIS application file: ${path}`)
for (const path of actual.keys()) assert.ok(reference.has(path), `Unexpected NSIS application file: ${path}`)
for (const path of unpacked.keys()) assert.ok(actual.has(path), `Missing unpacked ASAR file: ${path}`)

// Keep disk I/O bounded even for the many small files in the Python and Node runtimes.
const entries = actual.entries()
async function compareFiles() {
  for (const [name, file] of entries) {
    let actualHash
    if (name.startsWith(join('resources', 'app.asar.unpacked', '/'))) {
      const entry = unpacked.get(name)
      assert.ok(entry, `Unlisted file in app.asar.unpacked: ${name}`)
      assert.equal((await stat(file)).size, entry.size, `ASAR unpacked size: ${name}`)
      const integrity = await getFileIntegrity(createReadStream(file))
      assert.deepEqual(integrity, entry.integrity, `ASAR unpacked integrity: ${name}`)
      actualHash = integrity.hash
    } else {
      actualHash = await digest(file)
    }
    assert.equal(actualHash, await digest(reference.get(name)), `NSIS changed application bytes: ${name}`)
  }
}
await Promise.all(Array.from({ length: 8 }, compareFiles))
await verifyWindowsCode(payload)
console.log(`Verified ${actual.size} application files, ${unpacked.size} ASAR unpacked entries, and all Windows PE signatures`)
