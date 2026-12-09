/** Exercise actual ASAR and PE resources using the desktop checkout's pinned dependencies. */
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { cp, mkdir, mkdtemp, readFile, rename, rm, symlink, writeFile } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const desktop = resolve(process.argv[2], 'apps/desktop')
const requireDesktop = createRequire(join(desktop, 'package.json'))
const requireBuilder = createRequire(requireDesktop.resolve('app-builder-lib/package.json'))
const asar = requireBuilder('@electron/asar')
const { readAsarHeader } = requireDesktop('app-builder-lib/out/asar/asar.js')
const resedit = requireBuilder('resedit')
const verify = fileURLToPath(new URL('../scripts/qingclaw/verify-windows-payload.mjs', import.meta.url))
const temporary = await mkdtemp(join(tmpdir(), 'qc-payload-test-'))
const fixture = name => join(temporary, name)
function run(error) {
  const result = spawnSync(process.execPath, [verify, fixture('reference'), fixture('actual'), fixture('installer')], {
    encoding: 'utf8', env: { ...process.env, QINGCLAW_DSH_ROOT: temporary },
  })
  if (error) {
    assert.notEqual(result.status, 0)
    assert.match(result.stderr, error)
  } else assert.equal(result.status, 0, result.stderr)
}

try {
  for (const dir of ['apps/desktop/scripts', 'distribution', 'reference/resources', 'app', 'installer/resources']) {
    await mkdir(fixture(dir), { recursive: true })
  }
  await symlink(join(desktop, 'node_modules'), fixture('apps/desktop/node_modules'), 'junction')
  await writeFile(fixture('distribution/qingclaw.mjs'), 'export const QINGCLAW_DISTRIBUTION = { productName: "QingClaw" }')
  // Authenticode is exercised by the full Windows workflow. Keep this archive test runnable on macOS/Linux.
  await writeFile(fixture('apps/desktop/scripts/windows-runtime-signature.mjs'),
    'export const windowsRuntimeCode = async () => []; export const verifyWindowsCode = async () => {}')
  await writeFile(fixture('app/addon.node'), 'placeholder for signed native bytes')
  await writeFile(fixture('app/package.json'), '{"name":"fixture","version":"1.0.0"}')
  const archive = fixture('reference/resources/app.asar')
  await asar.createPackageWithOptions(fixture('app'), archive, { unpack: '**/*.node' })
  await writeFile(fixture('reference/resources/movie.mp4'), 'video')
  const exe = resedit.NtExecutable.createEmpty()
  const resources = resedit.NtExecutableResource.from(exe)
  const header = (await readAsarHeader(archive)).header
  resources.entries.push({ type: 'INTEGRITY', id: 'ELECTRONASAR', lang: 1033, codepage: 65001,
    bin: Buffer.from(JSON.stringify([{ file: 'resources\\app.asar', alg: 'SHA256', value: createHash('sha256').update(header).digest('hex') }])) })
  resources.outputResource(exe)
  await writeFile(fixture('reference/QingClaw.exe'), Buffer.from(exe.generate()))
  await cp(fixture('reference'), fixture('actual'), { recursive: true })
  await rename(fixture('actual/resources/movie.mp4'), fixture('installer/resources/movie.mp4'))
  run()
  const launch = fixture('actual/QingClaw.exe')
  const original = await readFile(launch)
  const broken = Buffer.from(original)
  const hash = createHash('sha256').update(header).digest('hex')
  const offset = broken.indexOf(hash)
  assert.notEqual(offset, -1)
  broken[offset] = broken[offset] === 48 ? 49 : 48
  await writeFile(launch, broken)
  run(/Electron ASAR header digest/)
  await writeFile(launch, original)
  await writeFile(fixture('installer/resources/movie.mp4'), 'modified media')
  run(/NSIS changed application bytes:.*movie\.mp4/)
  await rm(fixture('installer/resources/movie.mp4'))
  run(/Missing NSIS application file:.*movie\.mp4/)
  await rm(fixture('reference/resources/movie.mp4'))
  const addon = 'resources/app.asar.unpacked/addon.node'
  const modified = Buffer.alloc((await readFile(fixture('actual/' + addon))).length)
  for (const dir of ['reference', 'actual']) await writeFile(fixture(dir + '/' + addon), modified)
  run(/ASAR unpacked integrity:.*addon\.node/)
  console.log('PASS: packaged file bytes, external media, launcher and unpacked ASAR integrity')
} finally {
  await rm(temporary, { recursive: true, force: true })
}
