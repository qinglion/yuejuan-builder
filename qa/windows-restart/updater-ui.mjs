// The caller starts the signed app and the loopback feed, then times the new process independently.
import { execFileSync } from 'node:child_process'
import { writeFileSync } from 'node:fs'
import { setTimeout as wait } from 'node:timers/promises'
import { startHelper } from './helper.mjs'

const [, , target, output] = process.argv
if (!output || !/^\d+\.\d+\.\d+(?:-[\w.-]+)?$/.test(target)) {
  throw new Error('Usage: node updater-ui.mjs <target-version> <output.json>')
}
const origin = 'http://127.0.0.1:18392'
const report = { target, startMs: Date.now(), phases: {}, staged: false, clickMs: null }
const save = () => writeFileSync(output, JSON.stringify(report, null, 2) + '\n')
const knownPhases = ['idle', 'checking', 'available', 'downloading', 'verifying', 'ready', 'installing', 'error']

async function evaluate(page, expression) {
  const url = new URL(page.webSocketDebuggerUrl)
  if (url.origin !== 'ws://127.0.0.1:18392') throw new Error('Unexpected debugger')
  const ws = new WebSocket(url)
  let timer
  try {
    return await new Promise((resolve, reject) => {
      timer = setTimeout(() => reject(new Error('Renderer timeout')), 5000)
      ws.onopen = () => ws.send(JSON.stringify({
        id: 1, method: 'Runtime.evaluate', params: { expression, returnByValue: true, awaitPromise: true },
      }))
      ws.onmessage = ({ data }) => {
        const message = JSON.parse(data)
        if (message.id !== 1) return
        if (message.error || message.result.exceptionDetails) reject(new Error('Renderer evaluation failed'))
        else resolve(message.result.result.value)
      }
      ws.onerror = ws.onclose = () => reject(new Error('Renderer disconnected'))
    })
  } finally {
    clearTimeout(timer)
    ws.close()
  }
}

// The command is encoded so the process query cannot match its own command line.
// Persist only PIDs and counts, never command lines, user paths or renderer content.
function inspectStage() {
  const script = String.raw`
    $ErrorActionPreference = 'Stop'
    $folder = Split-Path -LiteralPath $env:QC_EXE
    $exe = [IO.Path]::GetFileName($env:QC_EXE)
    $prefix = [IO.Path]::GetFileName($folder) + '.new-'
    $dirs = @(Get-ChildItem -LiteralPath (Split-Path -LiteralPath $folder) -Directory -Force |
      Where-Object { $_.Name.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    $prepared = @($dirs | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName $exe) -PathType Leaf })
    $pids = @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%/DSH_STAGE_V1%'" |
      Where-Object { $_.CommandLine -match '(?:^|\s)/DSH_STAGE_V1(?:\s|$)' } |
      Select-Object -ExpandProperty ProcessId)
    [ordered]@{
      stagePids = $pids
      stageDirectories = $dirs.Count
      stageExecutables = $prepared.Count
      installedExe = Test-Path -LiteralPath $env:QC_EXE -PathType Leaf
      observedMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    } | ConvertTo-Json -Compress
  `
  return JSON.parse(execFileSync('pwsh.exe', [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', Buffer.from(script, 'utf16le').toString('base64'),
  ], { encoding: 'utf8', timeout: 30000, stdio: ['ignore', 'pipe', 'pipe'] }))
}

// Recheck the exact confirmation after taking the process snapshot. Ignore all other actions.
function restart(version, click) {
  const button = document.querySelector('body.visible #actions button.primary:not(:disabled)')
  if (!['Install and Restart', '安装并重启'].includes(button?.textContent)) return null
  if (!document.querySelector('#title')?.textContent.includes(version)) return null
  const ms = Date.now()
  if (click) button.click()
  return ms
}

async function run() {
  if (process.platform !== 'win32' || process.env.GITHUB_ACTIONS !== 'true' || !process.env.QC_EXE) {
    throw new Error('Disposable Windows runner required')
  }
  save()
  let helper
  while (Date.now() < report.startMs + 13 * 60_000) {
    await wait(200)
    const pages = await fetch(origin + '/json/list', { signal: AbortSignal.timeout(1500) })
      .then(response => response.json()).catch(() => [])
    const app = pages.find(page => page.url.startsWith('dsh-app://app/'))
    const dialog = pages.find(page => page.url === 'dsh-app://shell/update-dialog.html')
    const welcome = pages.find(page => page.url.endsWith('/renderer/welcome.html'))
    if (welcome && !report.skipMs) {
      report.skipMs = await evaluate(welcome, `(() => {
        if (!window.dshWelcome?.skip || document.readyState !== 'complete') return null
        void window.dshWelcome.skip()
        return Date.now()
      })()`).catch(() => null)
      continue
    }
    if (!app) continue
    report.appMs ??= Date.now()
    const state = await evaluate(app, 'window.dshDesktop?.updates?.status()').catch(() => null)
    if (!state) continue
    if (!knownPhases.includes(state.phase)) throw new Error('Unexpected updater state')
    if (state.phase !== report.phase) {
      report.phase = state.phase
      report.phases[state.phase] ??= Date.now()
      console.log('Updater:', state.phase, Date.now() - report.startMs, 'ms')
      save()
    }
    if (state.phase === 'error') {
      if (/^[a-z-]{1,32}$/.test(state.failure ?? '')) report.failure = state.failure
      throw new Error('Update failed')
    }
    if (state.version && state.version !== target) throw new Error('Unexpected candidate')
    if (!helper && process.env.QC_HELPER) {
      helper = await startHelper(process.env.QC_HELPER_MODE, process.env.QC_HELPER, process.env.QC_OWNER)
      report.helper = helper.evidence
      save()
    }
    if (!report.openMs && ['idle', 'available', 'ready'].includes(state.phase)) {
      // The product IPC calls openUpdatePrompt(false), which downloads automatically.
      // Its promise resolves only after the restart prompt has been answered.
      report.openMs = await evaluate(app, '(() => { const ms = Date.now(); void window.dshDesktop.updates.open(); return ms })()')
      continue
    }
    // install() enters "installing" before awaiting the user's confirmation.
    if (!report.openMs || state.version !== target || !dialog || !['ready', 'installing'].includes(state.phase)) continue
    const confirm = click => evaluate(dialog, '(' + restart + ')(' + JSON.stringify(target) + ',' + click + ')')
    report.promptMs = await confirm(false).catch(() => null)
    if (!report.promptMs) continue
    report.stage = inspectStage()
    report.staged = report.stage.stagePids.length > 0 && report.stage.stageExecutables > 0
    await helper?.atRestart()
    save()
    report.clickMs = await confirm(true)
    if (!Number.isSafeInteger(report.clickMs)) throw new Error('Confirmation disappeared')
    report.openToPromptMs = report.promptMs - report.openMs
    report.promptToClickMs = report.clickMs - report.promptMs
    save()
    await helper?.untilExit()
    save()
    return
  }
  throw new Error('Timed out waiting for restart confirmation')
}

try {
  await run()
} catch (error) {
  // Native PowerShell and CDP errors may include diagnostics from outside this test.
  report.error = error.message?.match(/^[a-zA-Z ]{1,64}$/)?.[0] ?? 'Updater inspection failed'
  save()
  console.error(report.error, 'Last phase:', report.phase ?? 'unavailable')
  process.exit(1)
}
