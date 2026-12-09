'use strict'

const assert = require('node:assert/strict')
const childProcess = require('node:child_process')
const { EventEmitter } = require('node:events')
const fs = require('node:fs')
const { tmpdir } = require('node:os')
const path = require('node:path')
const { PassThrough } = require('node:stream')
const { test } = require('node:test')

test('batch signing scans each input, reports the number submitted and fails before signing on a scan error', async t => {
  const root = fs.mkdtempSync(path.join(tmpdir(), 'qingclaw-batch-'))
  t.after(() => fs.rmSync(root, { recursive: true, force: true }))
  const input = path.join(root, '输入 文件')
  const output = path.join(root, 'output')
  const tool = path.join(root, 'codesign')
  fs.mkdirSync(input)
  fs.mkdirSync(path.join(tool, 'jar'), { recursive: true })
  fs.writeFileSync(path.join(tool, 'jar', 'code_sign_tool-1.3.0.jar'), '')
  const env = { ES_USERNAME: 'fixture-user', ES_PASSWORD: 'fixture! test', CREDENTIAL_ID: 'credential', ES_TOTP_SECRET: 'test-totp',
    CODE_SIGN_TOOL_PATH: tool, ESIGNER_AUDIT_LOG: path.join(root, 'audit.jsonl') }
  for (const [key, value] of Object.entries(env)) {
    const previous = process.env[key]
    t.after(() => { if (previous === undefined) delete process.env[key]; else process.env[key] = previous })
    process.env[key] = value
  }
  const calls = []
  const clean = 'code object is not a malware. You can proceed signing this code object'
  let scanOutput = clean
  let omitOutput = false
  t.mock.method(childProcess, 'spawn', (binary, args, options) => {
    assert.equal(path.basename(binary), 'java.exe')
    assert.equal(options.shell, false)
    assert.equal(options.cwd, tool)
    for (const key of ['ES_USERNAME', 'ES_PASSWORD', 'CREDENTIAL_ID', 'ES_TOTP_SECRET']) assert.equal(options.env[key], undefined)
    const operation = args[3]
    const flags = args.slice(4)
    assert.ok(flags.includes('-username=fixture-user') && flags.includes('-password=fixture! test') && flags.includes('-credential_id=credential'))
    assert.equal(flags.includes('-totp_secret=test-totp'), operation === 'batch_sign')
    for (const flag of flags) assert.doesNotMatch(flag, /^-(?:malware_block|override)=/)
    calls.push(operation)
    if (operation === 'scan_code') {
      const file = flags.find(flag => flag.startsWith('-input_file_path=')).slice('-input_file_path='.length)
      assert.notEqual(path.dirname(file), input)
      assert.equal(fs.readFileSync(file, 'utf8'), 'fixture')
      // The real PE reader calls PEFile.pad(8), which modifies unaligned inputs.
      fs.appendFileSync(file, Buffer.alloc(1))
    } else {
      assert.equal(operation, 'batch_sign')
      const scanned = flags.find(flag => flag.startsWith('-input_dir_path=')).slice('-input_dir_path='.length)
      assert.notEqual(scanned, input)
      assert.ok(flags.includes(`-output_dir_path=${output}`))
      if (!omitOutput) for (const file of fs.readdirSync(scanned)) fs.copyFileSync(path.join(scanned, file), path.join(output, file))
    }
    const child = new EventEmitter()
    child.stdout = new PassThrough()
    child.stderr = new PassThrough()
    queueMicrotask(() => {
      if (operation === 'scan_code') child.stdout.write(scanOutput)
      child.stdout.end(); child.stderr.end(); child.emit('close', 0)
    })
    return child
  })
  const { submitBatch } = require('../scripts/esigner-windows.cjs')
  assert.equal(await submitBatch(input, output), 0)
  for (let i = 0; i < 101; i++) fs.writeFileSync(path.join(input, `${i}.dll`), 'fixture')
  await assert.rejects(submitBatch(input, output), /exceeds 100/)
  assert.deepEqual(calls, [])
  fs.rmSync(input, { recursive: true }); fs.mkdirSync(input)
  for (const name of ['one.dll', 'two.exe']) fs.writeFileSync(path.join(input, name), 'fixture')
  scanOutput = `Error: ${env.ES_PASSWORD} ${env.ES_USERNAME} ${env.CREDENTIAL_ID} ${env.ES_TOTP_SECRET}`
  await assert.rejects(submitBatch(input, output), error => {
    assert.match(error.message, /Error:/)
    assert.doesNotMatch(error.message, /fixture|credential|test-totp/)
    return true
  })
  assert.deepEqual(calls.splice(0), ['scan_code'])
  const blocked = 'code object is a malware. This code object cannot be signed using eSigner'
  for (const verdict of [blocked, '', 'unrecognized', `${blocked}\n${clean}`]) {
    scanOutput = verdict
    await assert.rejects(submitBatch(input, output), /clean malware scan verdict/)
    assert.deepEqual(calls.splice(0), ['scan_code'])
    assert.ok(!fs.readdirSync(root).some(file => file.startsWith('.esigner-input-')))
  }
  scanOutput = clean
  omitOutput = true
  await assert.rejects(submitBatch(input, output), /Incomplete eSigner batch output/)
  assert.deepEqual(calls.splice(0), ['scan_code', 'scan_code', 'batch_sign'])
  omitOutput = false
  assert.equal(await submitBatch(input, output), 2)
  assert.deepEqual(calls.splice(0), ['scan_code', 'scan_code', 'batch_sign'])
  for (const name of fs.readdirSync(input)) {
    assert.equal(fs.readFileSync(path.join(input, name), 'utf8'), 'fixture')
    assert.deepEqual(fs.readFileSync(path.join(output, name)), Buffer.from('fixture\0'))
  }
  assert.ok(!fs.readdirSync(root).some(file => file.startsWith('.esigner-input-')))
  const audit = fs.readFileSync(env.ESIGNER_AUDIT_LOG, 'utf8').trim().split('\n').map(JSON.parse)
  assert.deepEqual(audit.map(row => [row.status, row.count]), [['requested', 2], ['requested', 2], ['received', 2]])
  await assert.rejects(submitBatch(input, output), /must be empty/)
  assert.deepEqual(calls, [])
})
