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

function inspectHost() {
  const script = String.raw`
    $ErrorActionPreference = 'Stop'
    $hosts = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$env:QC_OWNER" |
      Where-Object { $_.ExecutablePath -eq $env:QC_EXE -and $_.CommandLine -match '[\\/]dsh-desktop-host[\\/]lib[\\/]index\.js' })
    if ($hosts.Count -ne 1) { throw 'Expected exactly one Desktop Host' }
    $hosts[0].ProcessId
  `
  const pid = Number(execFileSync('pwsh.exe', [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', Buffer.from(script, 'utf16le').toString('base64'),
  ], { encoding: 'utf8', timeout: 30000, stdio: ['ignore', 'pipe', 'pipe'] }))
  if (!Number.isSafeInteger(pid) || pid < 1) throw new Error('Expected one running Desktop Host')
  return pid
}

// The command is encoded so the process query cannot match its own command line.
// Persist only PIDs and counts, never command lines, user paths or renderer content.
function inspectStage() {
  const script = String.raw`
    $ErrorActionPreference = 'Stop'
    . ./qa/windows-restart/process-role.ps1
    $folder = Split-Path -LiteralPath $env:QC_EXE
    $exe = [IO.Path]::GetFileName($env:QC_EXE)
    $prefix = [IO.Path]::GetFileName($folder) + '.new-'
    $dirs = @(Get-ChildItem -LiteralPath (Split-Path -LiteralPath $folder) -Directory -Force |
      Where-Object { $_.Name.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    $prepared = @($dirs | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName $exe) -PathType Leaf })
    $pids = @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%/DSH_STAGE_V1%'" |
      Where-Object { $_.CommandLine -match '(?:^|\s)/DSH_STAGE_V1(?:\s|$)' } |
      Select-Object -ExpandProperty ProcessId)
    $stageAdmin = if ($pids.Count -eq 1) { Get-ProcessAdminFlag $pids[0] }
    $stageIntegrity = if ($pids.Count -eq 1) { Get-ProcessIntegrity $pids[0] }
    [ordered]@{
      appIntegrity = Get-ProcessIntegrity $env:QC_OWNER
      stageIntegrity = $stageIntegrity
      stageAdmin = $stageAdmin
      appAdmin = Get-ProcessAdminFlag $env:QC_OWNER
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

// Collect relative timestamps only. The original working app has a local
// debugging port, but the automatically restarted app must be observed via UIA.
function measureBoot(probe) {
  if (!window.__restartTiming) {
    const marks = {}
    const busy = []
    const spans = []
    performance.setResourceTimingBufferSize(2500)
    const tasks = new PerformanceObserver(list => {
      for (const task of list.getEntries()) {
        busy.push(Math.round(task.duration))
        if (spans.length < 50) spans.push([Math.round(task.startTime), Math.round(task.duration)])
      }
    })
    tasks.observe({ type: 'longtask', buffered: true })
    // The app's custom scheme can omit PerformanceResourceTiming entries.
    // Capture DOM script completion as a separate measurement, without retaining URLs.
    const loaded = new Map()
    const loadedScript = event => {
      if (event.target instanceof HTMLScriptElement && event.target.src) {
        loaded.set(event.target.src, Math.round(performance.now()))
      }
    }
    document.addEventListener('load', loadedScript, true)
    const mark = key => { marks[key] ??= Math.round(performance.now()) }
    const requests = []
    const originalFetch = window.fetch
    if (probe === 'timeline') {
      // Timer data only from local RPCs. Never record query strings, bodies or headers.
      window.fetch = function (input, init) {
        const response = originalFetch.call(this, input, init)
        if (typeof input === 'string' && /^\/?api\/[A-Za-z-]+\/[A-Za-z]+$/.test(input) && requests.length < 160) {
          const timing = [input.split('/').slice(-2).join('/'), Math.round(performance.now())]
          requests.push(timing)
          const done = () => timing.push(Math.round(performance.now()))
          response.then(done, done)
        }
        return response
      }
    }
    if (probe) {
      // Both arms observe the same readiness promise. Only the experimental arm
      // issues preload hints, and only for script rows owned by this app origin.
      void window.dshDesktopBoot.ready().then(({ injections }) => {
        mark('handoff')
        const rows = injections.filter(row => row.kind === 'script-preload')
        marks.hintCount = rows.length
        if (probe !== 'preload') return
        for (const row of rows) {
          const url = new URL(row.src, location.href)
          if (url.protocol !== 'dsh-app:' || url.hostname !== 'app') throw new Error('Unexpected origin')
          const link = document.createElement('link')
          link.rel = 'preload'
          link.as = 'script'
          link.href = url.href
          document.head.append(link)
        }
        mark('preloaded')
      }).catch(() => mark('probeError'))
    }
    const take = () => {
      if (document.querySelector('[data-dsh-boot]')) mark('boot')
      if (document.getElementById('qingclaw-boot')) mark('brand')
      const spinner = document.querySelector('[data-dsh-boot-spinner]')
      if (spinner) {
        const arc = Number.parseFloat(spinner.style.getPropertyValue('--dsh-boot-arc'))
        if (arc >= 180) mark('halfActivated')
        if (arc >= 285) mark('activated')
      }
      if (marks.boot && !document.querySelector('[data-dsh-boot]')) mark('mounted')
      if (document.querySelector('[data-composer-input]')) mark('inertOrActive')
      const composer = document.querySelector('[data-composer-input][contenteditable="true"]')
      if (composer?.getClientRects().length) {
        mark('composer')
        const rect = composer.getBoundingClientRect()
        if (composer.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2))) mark('uncovered')
      }
    }
    mark('observed')
    const observer = new MutationObserver(take)
    observer.observe(document.body, { childList: true, subtree: true, attributeFilter: ['contenteditable'] })
    window.__restartTiming = { marks, busy, take, observer, loaded, loadedScript, tasks, spans, originalFetch, requests }
  }
  const { marks, busy, take, observer, loaded, loadedScript, tasks } = window.__restartTiming
  take()
  if (!marks.uncovered && performance.now() - marks.observed < 30000) return null
  observer.disconnect()
  tasks.disconnect()
  if (probe === 'timeline') window.fetch = window.__restartTiming.originalFetch
  document.removeEventListener('load', loadedScript, true)
  const scripts = performance.getEntriesByType('resource').filter(entry => entry.initiatorType === 'script')
  const batches = window.__DSH_BOOT__?.batches || []
  const stats = phase => {
    const urls = new Set(batches.filter(batch => batch.phase === phase).map(batch => new URL(batch.url, location.href).href))
    const entries = scripts.filter(entry => urls.has(entry.name))
    const completions = Array.from(urls, url => loaded.get(url)).filter(Number.isFinite)
    return { expected: urls.size, loaded: completions.length,
      firstLoaded: completions.length ? Math.min(...completions) : null,
      lastLoaded: completions.length ? Math.max(...completions) : null,
      resources: entries.length, bytes: entries.reduce((n, e) => n + e.decodedBodySize, 0) }
  }
  return { marks, originMs: Math.round(performance.timeOrigin),
    requests: window.__restartTiming.requests,
    scriptLoadTimes: Array.from(loaded.values()).slice(0, 50), taskTimes: window.__restartTiming.spans,
    bootstrap: stats('bootstrap'), application: stats('application'), scriptCount: loaded.size,
    longTaskCount: busy.length, longestTaskMs: Math.max(0, ...busy), longTaskTotalMs: busy.reduce((x, y) => x + y, 0) }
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
    if (!report.boot && Date.now() - report.appMs < 35000) {
      report.boot = await evaluate(app, '(' + measureBoot + ')(' + JSON.stringify(process.env.QC_BOOT_PROBE || '') + ')').catch(() => null)
      if (!report.boot) continue
      save()
    }
    if (process.env.QC_BOOT_PROBE) {
      const marks = report.boot?.marks
      if (!marks?.uncovered || !marks.handoff || !marks.hintCount || marks.probeError ||
        (process.env.QC_BOOT_PROBE === 'preload' && !marks.preloaded)) throw new Error('Invalid boot probe')
      return
    }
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
      const owner = process.env.QC_HELPER_MODE === 'legacy' ? undefined : inspectHost()
      helper = await startHelper(process.env.QC_HELPER_MODE, process.env.QC_HELPER, owner)
      helper.evidence.host = owner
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
