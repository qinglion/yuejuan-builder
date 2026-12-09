/** Run upstream Windows runtime checks around the cloud signer's three packaging stages. Run with tsx. */
import { createHash } from 'node:crypto'
import { readFile, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const stage = process.argv[2]
const desktop = join(process.env.QINGCLAW_DSH_ROOT, 'apps', 'desktop')
const load = file => import(pathToFileURL(join(desktop, file)))
const { resolveDesktopTargetBuildPaths } = await load('scripts/desktop-build-paths.mjs')
const paths = resolveDesktopTargetBuildPaths()
const version = JSON.parse(await readFile(join(desktop, 'package.json'), 'utf8')).version
const target = { platform: 'win32', arch: 'x64' }
const { readDesktopRuntime, verifyDesktopRuntime, writeDesktopRuntimeAsync } = await load('src/runtime-tree.ts')
const { sharedTextureAddonNames, verifySharedTextureAddons } = await load('scripts/verify-shared-texture.mjs')
const { smokePreparedRuntime } = await load('scripts/smoke-prepared-runtime.ts')

switch (stage) {
  case 'primary': {
    const { smokePrimaryRuntime } = await load('scripts/prepare-primary-runtime.ts')
    smokePrimaryRuntime(join(paths.runtime, 'primary-runtime'))
    break
  }
  case 'before-dependencies':
    await verifySharedTextureAddons(desktop, target)
    await verifyDesktopRuntime(paths.dsh, version, target)
    break
  case 'dependencies': {
    const descriptor = readDesktopRuntime(paths.dsh)
    await writeDesktopRuntimeAsync(paths.dsh, descriptor.release, descriptor.sharedPackages.map(entry => entry.name), target)
    // Native build records must describe the exact bytes that will enter ASAR.
    const addons = join(desktop, 'lib', 'native', 'win32-x64')
    for (const name of sharedTextureAddonNames('win32')) {
      const recordFile = join(addons, name + '.json')
      const record = JSON.parse(await readFile(recordFile, 'utf8'))
      record.sha256 = createHash('sha256').update(await readFile(join(addons, name + '.node'))).digest('hex')
      await writeFile(recordFile, JSON.stringify(record, null, 2) + '\n')
    }
    await verifySharedTextureAddons(desktop, target)
    const signed = await verifyDesktopRuntime(paths.dsh, version, target)
    await smokePreparedRuntime(paths.dsh, join(paths.electron, 'electron.exe'), paths.runtime, signed)
    await verifyDesktopRuntime(paths.dsh, version, target)
    break
  }
  case 'assembled': {
    // --unsigned selects the win-unpacked directory used by our two-stage build.
    // The signing step has already verified every PE in that directory.
    process.argv = [process.execPath, join(desktop, 'scripts/smoke-packaged-runtime.ts'), '--unsigned']
    await load('scripts/smoke-packaged-runtime.ts')
    break
  }
  default:
    throw new Error('Expected primary, before-dependencies, dependencies or assembled')
}
