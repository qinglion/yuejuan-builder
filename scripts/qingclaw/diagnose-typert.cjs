const fs = require('node:fs')
const path = require('node:path')
const crypto = require('node:crypto')
const ts = require('typescript')
const digest = bytes => crypto.createHash('sha256').update(bytes).digest('hex')
let seen = false

exports.examine = function (program, host, checker, site, target) {
  if (seen || site.getText() !== 'ZodType<Details>' || !site.getSourceFile().fileName.includes('action-cards')) return
  seen = true
  const file = site.getSourceFile()
  const sourcePath = file.fileName
  const matches = name => /(?:^|[\\/])zod[\\/](?:index\.d\.cts|v4[\\/]classic[\\/](?:external|schemas)\.d\.cts)$/.test(name)
  const srcFiles = program.getSourceFiles()
  const selected = srcFiles.filter(f => matches(f.fileName))
  console.log('TARGET', JSON.stringify({ file: sourcePath, target: target.name, declarations: target.declarations?.map(d => d.getSourceFile().fileName), ts: ts.version, fileCount: srcFiles.length }))
  console.log('IN_PROGRAM', JSON.stringify(selected.map(f => ({ file: f.fileName, length: f.text.length, sha: digest(f.text) }))))
  const root = path.resolve('packages/interaction/action-cards/node_modules/zod')
  for (const name of ['package.json','index.d.cts','v4/classic/external.d.cts','v4/classic/schemas.d.cts']) {
    const logical = path.join(root, name)
    try {
      console.log('ON_DISK', JSON.stringify({ file: logical, real: fs.realpathSync.native(logical), sha: digest(fs.readFileSync(logical)), host: host.fileExists(logical) }))
    } catch (e) { console.log('DISK_ERROR', logical, e.code) }
  }
  for (const f of [file, ...selected]) {
    for (const spec of f.imports ?? []) {
      if (f === file ? spec.text !== 'zod' : !/(schemas|external)\.cjs$/.test(spec.text)) continue
      const cached = program.getResolvedModuleFromModuleSpecifier(spec,f)
      const resolution = ts.resolveModuleName(spec.text, f.fileName, program.getCompilerOptions(), host)
      console.log('RESOLUTION', JSON.stringify({ from: f.fileName, import: spec.text, cached: cached?.resolvedModule, fresh: resolution.resolvedModule, failed: resolution.resolvedModule ? [] : resolution.failedLookupLocations?.slice(-16) }))
    }
  }
  if (target.declarations?.length) return
  const diags = ts.getPreEmitDiagnostics(program)
  console.log('FULL_DIAGNOSTIC_COUNT', diags.length)
  for (const d of diags) {
    const message = ts.flattenDiagnosticMessageText(d.messageText, '\n')
    if (/action-cards|[\\/]zod[\\/]|\bzod\b|ZodType/i.test((d.file?.fileName ?? '') + ' ' + message)) {
      console.log('TS_DIAGNOSTIC', d.code, d.file?.fileName, message.slice(0, 1500))
    }
  }
}
if (require.main === module) {
  const file = 'packages/typert/generator/src/analyzer.ts'
  const source = fs.readFileSync(file, 'utf8')
  const hook = '    if (declaration === undefined) this.fail(site, `type symbol ${symbol.name} has no declaration`)'
  if (!source.includes(hook)) throw new Error('Unrecognized Typert source')
  const adjusted = "import { examine } from '../../../../diagnose-typert.cjs'\n" + source.replace(hook, '    examine(this.program, this.host, this.checker, site, symbol)\n'+hook)
  fs.writeFileSync(file, adjusted)
}
