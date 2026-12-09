'use strict'

const fs = require('fs')
const path = require('path')
const { spawn } = require('child_process')

let signingQueue = Promise.resolve()
let stagingCounter = 0

// CodeSignTool v1.3.0 prints both verdicts on stdout and exits successfully in either case.
const cleanScan = 'code object is not a malware. You can proceed signing this code object'
const blockedScan = 'code object is a malware. This code object cannot be signed using eSigner'

function run(command, args, options = {}, timeoutMs = 10 * 60 * 1000) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      windowsHide: true,
      shell: false,
      ...options
    })
    let stdout = ''
    let stderr = ''

    child.stdout.on('data', chunk => { stdout += chunk.toString() })
    child.stderr.on('data', chunk => { stderr += chunk.toString() })

    const timer = setTimeout(() => {
      child.kill()
      reject(new Error(`Command timed out: ${path.basename(command)}`))
    }, timeoutMs)

    child.on('error', error => {
      clearTimeout(timer)
      reject(error)
    })
    child.on('close', code => {
      clearTimeout(timer)
      if (code !== 0) {
        reject(new Error(`Command failed with exit code ${code}:\n${stdout}\n${stderr}`))
        return
      }
      resolve({ stdout, stderr })
    })
  })
}

function redact(value, secrets) {
  return secrets.reduce((text, secret) => {
    return secret ? text.split(secret).join('***') : text
  }, String(value))
}

function requiredEnvironment(name) {
  const value = process.env[name]
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`)
  }
  return value
}

function publicEnvironment() {
  return Object.fromEntries(Object.entries(process.env).filter(([name]) =>
    !/PASSWORD|TOKEN|SECRET|CREDENTIAL|(?:^|_)KEY(?:_|$)|^ES_USERNAME$/i.test(name)))
}

function codeSignTool() {
  const toolRoot = requiredEnvironment('CODE_SIGN_TOOL_PATH')
  const username = requiredEnvironment('ES_USERNAME')
  const password = requiredEnvironment('ES_PASSWORD')
  const credentialId = requiredEnvironment('CREDENTIAL_ID')
  const totpSecret = requiredEnvironment('ES_TOTP_SECRET')
  const secrets = [username, password, credentialId, totpSecret].sort((a, b) => b.length - a.length)

  const jarDirectory = path.join(toolRoot, 'jar')
  const jarName = fs.readdirSync(jarDirectory)
    .find(name => /^code_sign_tool-.*\.jar$/i.test(name))
  if (!jarName) {
    throw new Error(`SSL.com CodeSignTool jar was not found in: ${jarDirectory}`)
  }

  const javaHome = process.env.JAVA_HOME
  const javaExecutable = javaHome
    ? path.join(javaHome, 'bin', 'java.exe')
    : 'java.exe'
  return async function invoke(operation, paths) {
    const options = [`-username=${username}`, `-password=${password}`, `-credential_id=${credentialId}`]
    if (operation !== 'scan_code') options.push(`-totp_secret=${totpSecret}`)
    const args = [`-Xmx${process.env.ESIGNER_JVM_MAX_MEMORY || '1024M'}`, '-jar', path.join(jarDirectory, jarName), operation, ...options, ...paths]
    try {
      const result = await run(javaExecutable, args, { cwd: toolRoot, env: publicEnvironment() },
        operation === 'batch_sign' ? 60 * 60 * 1000 : undefined)
      const output = `${result.stdout}\n${result.stderr}`
      if (/(Error|Exception|Missing required option|Unmatched argument)/.test(output)) throw new Error(output)
      if (operation === 'scan_code') {
        const verdicts = result.stdout.split(/\r?\n/u).map(line => line.trim()).filter(line => line === cleanScan || line === blockedScan)
        if (verdicts.length !== 1 || verdicts[0] !== cleanScan) throw new Error('CodeSignTool did not return a clean malware scan verdict')
      }
    } catch (error) {
      throw new Error(redact(error.message ?? error, secrets))
    }
  }
}

function record(entry) {
  if (process.env.ESIGNER_AUDIT_LOG) fs.appendFileSync(process.env.ESIGNER_AUDIT_LOG, `${JSON.stringify(entry)}\n`)
}

async function submitBatch(inputDirectory, outputDirectory) {
  const input = path.resolve(inputDirectory)
  const output = path.resolve(outputDirectory)
  const entries = fs.readdirSync(input, { withFileTypes: true })
  if (!entries.length) return 0
  if (entries.length > 100) throw new Error(`eSigner batch exceeds 100 files: ${entries.length}`)
  const names = entries.map(entry => {
    if (!entry.isFile() || !/\.(exe|dll)$/i.test(entry.name)) throw new Error(`Unexpected eSigner batch entry: ${entry.name}`)
    return entry.name
  }).sort()
  const suffix = path.relative(input, output)
  if (suffix !== '..' && !suffix.startsWith(`..${path.sep}`) && !path.isAbsolute(suffix)) throw new Error('Batch output must be outside its input directory')
  fs.mkdirSync(output, { recursive: true })
  if (fs.readdirSync(output).length) throw new Error(`Batch output directory must be empty: ${output}`)
  const invoke = codeSignTool()
  // Match sslcom/esigner-codesign v1: malware_block on a batch is a scan per file.
  // CodeSignTool accepts -override and -malware_block only for the single-file sign command.
  // Its PE hash implementation pads the file in place. Keep the bytes in the signing
  // plan intact for checkpoint verification and future cache lookups.
  const scratch = fs.mkdtempSync(path.join(path.dirname(output), '.esigner-input-'))
  try {
    for (const name of names) {
      const copy = path.join(scratch, name)
      fs.copyFileSync(path.join(input, name), copy, fs.constants.COPYFILE_FICLONE)
      await invoke('scan_code', [`-input_file_path=${copy}`])
    }
    record({ operation: 'batch_sign', status: 'requested', files: names, count: names.length })
    console.log(`Submitting ${names.length} scanned files to eSigner`)
    await invoke('batch_sign', [`-input_dir_path=${scratch}`, `-output_dir_path=${output}`])
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true })
  }
  const received = fs.readdirSync(output, { withFileTypes: true })
  if (received.length !== names.length || received.some(entry => !entry.isFile() || !names.includes(entry.name))) {
    throw new Error(`Incomplete eSigner batch output: ${output}`)
  }
  record({ operation: 'batch_sign', status: 'received', count: names.length })
  return names.length
}

async function signOne(configuration) {
  if (configuration.hash !== 'sha256') {
    throw new Error(`Unexpected signing hash algorithm: ${configuration.hash}`)
  }

  const target = path.resolve(configuration.path)
  if (!fs.existsSync(target)) {
    throw new Error(`Signing target is missing: ${target}`)
  }

  const invoke = codeSignTool()
  const extension = path.extname(target) || '.exe'
  const stagingPath = path.join(
    path.dirname(target),
    `.esigner-${process.pid}-${Date.now()}-${stagingCounter++}${extension}`
  )
  fs.copyFileSync(target, stagingPath)

  try {
    await invoke('sign', [`-input_file_path=${stagingPath}`, '-override=true', '-malware_block=true'])
    const verificationCommand = [
      "$ErrorActionPreference='Stop'",
      '$signature=Get-AuthenticodeSignature -LiteralPath $env:YUEJUAN_SIGN_TARGET',
      "if ($signature.Status -ne 'Valid') { throw ('Invalid Authenticode status: '+$signature.Status+' '+$signature.StatusMessage) }",
      "if ($null -eq $signature.SignerCertificate) { throw 'Signer certificate is missing' }",
      "if ($null -eq $signature.TimeStamperCertificate) { throw 'Timestamp certificate is missing' }",
      '[pscustomobject]@{subject=$signature.SignerCertificate.Subject;timestampSubject=$signature.TimeStamperCertificate.Subject}|ConvertTo-Json -Compress'
    ].join(';')
    const verification = await run(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', verificationCommand],
      {
        env: { ...publicEnvironment(), YUEJUAN_SIGN_TARGET: stagingPath }
      }
    )
    const certificate = JSON.parse(verification.stdout.trim())
    fs.renameSync(stagingPath, target)
    record({ path: target, subject: certificate.subject, timestampSubject: certificate.timestampSubject })
    console.log(`Signed and verified ${path.basename(target)} (${certificate.subject})`)
  } finally {
    fs.rmSync(stagingPath, { force: true })
  }
}

function sign(configuration) {
  const task = signingQueue.then(() => signOne(configuration))
  signingQueue = task.catch(() => {})
  return task
}

module.exports = sign
module.exports.sign = sign
module.exports.default = sign
module.exports.submitBatch = submitBatch
