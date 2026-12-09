/** Sign a materialized Windows packaging stage through bounded, sequential eSigner batches. */
import { X509Certificate } from 'node:crypto'
import { appendFile, readFile } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { planSigning, checkpointSigning, applySigning } from './windows-runtime-signing.mjs'
import eSigner from '../esigner-windows.cjs'

export async function signStage(stage, submitBatch) {
  const { QINGCLAW_DSH_ROOT: root, QINGCLAW_SIGNING_CERT_FILE: certificate,
    QINGCLAW_SIGNING_CACHE: cache, RUNNER_TEMP: temporary } = process.env
  const desktop = join(root, 'apps', 'desktop')
  const load = file => import(pathToFileURL(join(desktop, 'scripts', file)))
  const { desktopTargetBuildPaths } = await load('desktop-build-paths.mjs')
  const { windowsRuntimeCode, verifyWindowsCode } = await load('windows-runtime-signature.mjs')
  const { inspectSignaturesBatched } = await load('windows-signature-batch.mjs')
  const { QINGCLAW_DISTRIBUTION } = await import(pathToFileURL(join(root, 'distribution/qingclaw.mjs')))
  const paths = desktopTargetBuildPaths('win-x64')
  const options = { cache, work: join(temporary, 'qingclaw-sign-' + stage),
    thumbprint: new X509Certificate(await readFile(certificate)).fingerprint.replaceAll(':', '') }
  switch (stage) {
    case 'primary':
      options.runtime = [join(paths.runtime, 'primary-runtime')]
      break
    case 'dependencies':
      options.runtime = [paths.dsh, join(desktop, 'lib', 'native', 'win32-x64')]
      break
    case 'assembled':
      options.runtime = [resolve(process.env.WIN_UNPACKED)]
      options.main = join(options.runtime[0], QINGCLAW_DISTRIBUTION.productName + '.exe')
      options.frame = resolve(process.env.QINGCLAW_INSTALLER_FRAME)
      break
    default:
      throw new Error('Expected primary, dependencies or assembled')
  }
  const upstream = { windowsRuntimeCode, inspectSignaturesBatched, verifyWindowsCode }
  const plan = await planSigning(options, upstream)
  const summary = plan.summary
  if (process.env.GITHUB_STEP_SUMMARY) {
    await appendFile(process.env.GITHUB_STEP_SUMMARY, `\n**Windows signing · ${stage}**\n\n${summary.inventory} PE files, ${summary.preserved} existing signatures, ${summary.uniqueUnsigned} distinct unsigned inputs, ${summary.cacheHits} cache hits. Requesting ${summary.signaturesRequested} signatures in batches of [${summary.batches.map(batch => batch.count).join(', ')}].\n`)
  }
  for (const batch of plan.batches) {
    await submitBatch(join(options.work, 'input', batch), join(options.work, 'output', batch))
    await checkpointSigning({ ...options, batch }, upstream)
    if (process.env.GITHUB_ENV) await appendFile(process.env.GITHUB_ENV, 'QINGCLAW_SIGNING_CACHE_UPDATED=1\n')
  }
  await applySigning(options, upstream)
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await signStage(process.argv[2], eSigner.submitBatch)
}
