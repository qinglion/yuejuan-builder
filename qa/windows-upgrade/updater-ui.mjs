import { setTimeout as wait } from 'node:timers/promises'
const origin = 'http://127.0.0.1:18392'
const finish = Date.now() + 5 * 60_000
const targetVersion = '0.2.3-alpha.4.1'
const deadline = (fn, ms) => Promise.race([fn, wait(ms, undefined, {ref: false}).then(() => {throw new Error('Timed out reading renderer')})])
async function read(page, expression) {
  const ws = new WebSocket(page.webSocketDebuggerUrl)
  try {
    await deadline(new Promise((resolve, reject) => {ws.onopen = resolve; ws.onerror = reject}), 3000)
    const result = new Promise((resolve, reject) => {
      ws.onmessage = ({data}) => {
        const response = JSON.parse(data)
        if (response.id !== 1) return
        if (response.error || response.result?.exceptionDetails) reject(new Error('Renderer evaluation failed'))
        else resolve(response.result.result.value)
      }
      ws.onerror = reject
    })
    ws.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{expression,returnByValue:true,awaitPromise:true}}))
    return await deadline(result, 5000)
  } finally { ws.close() }
}
let started = false
let sawTarget = false
let lastStatus = ''
let lastPages = ''
while (Date.now() < finish) {
  const pages = await fetch(origin + '/json/list').then(r => r.json()).catch(() => [])
  const names = pages.map(page => page.url.split('?')[0]).filter(url => url.startsWith('dsh-app://')).sort().join(' ')
  if (names !== lastPages) { console.log('Desktop pages:', names); lastPages = names }
  const app = pages.find(page => page.url.startsWith('dsh-app://app/'))
  if (app) {
    const state = await read(app, 'window.dshDesktop?.updates?.status()').catch(() => undefined)
    if (state) {
      const status = [state.phase, state.version ?? '', state.failure ?? ''].join(' ')
      if (status !== lastStatus) { console.log('Updater:', status); lastStatus = status }
      if (state.phase === 'error') throw new Error('Old app updater entered error: ' + status)
      if (state.version) {
        if (state.version !== targetVersion) throw new Error('Unexpected candidate ' + state.version)
        sawTarget = true
      }
      if (!started) {
        await read(app, 'void window.dshDesktop.updates.open()')
        started = true
      }
    }
  }
  for (const page of pages.filter(page => page.url.startsWith('dsh-app://shell/update-dialog.html'))) {
    const label = await read(page, "document.querySelector('#actions button.primary:not(:disabled)')?.textContent").catch(() => '')
    if (sawTarget && started && (label === 'Install and Restart' || label === '安装并重启')) {
      await read(page, "document.querySelector('#actions button.primary:not(:disabled)').click()").catch(() => {})
      console.log('Accepted signed update in install dialog:', label)
      process.exit(0)
    }
  }
  await wait(400)
}
throw new Error('No successful application updater handoff: ' + lastStatus + '; ' + lastPages)
