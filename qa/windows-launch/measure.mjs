import { sample, profile } from './probe.mjs'
import { spawn, spawnSync } from 'node:child_process'
import { mkdirSync, readdirSync, readFileSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { randomBytes } from 'node:crypto'

if (process.platform !== 'win32' || process.env.GITHUB_ACTIONS !== 'true') throw Error('Use disposable Windows runner')
const scenario = process.argv[2]
const root = () => join(process.env.RUNNER_TEMP, 'dsh-update-qualification', randomBytes(12).toString('hex'))
const first = root()
let port = 18573

// Executed in a pristine, logged-out renderer. Do not collect page text or URLs.
function observe() {
  if (!globalThis.__bench) {
    performance.setResourceTimingBufferSize(3500)
    const points = {}
    const long = []
    const bench = globalThis.__bench = {points, long}
    const stamp = key => { points[key] ??= Date.now() }
    new PerformanceObserver(list => {
      for (const e of list.getEntries()) long.push([Math.round(performance.timeOrigin + e.startTime), Math.round(e.duration)])
    }).observe({type:'longtask', buffered:true})
    stamp('observer')
    const take = () => {
      if (document.visibilityState === 'visible') stamp('visible')
      const boot = document.querySelector('[data-dsh-boot]')
      const splash = document.getElementById('qingclaw-boot')
      if (splash) {
        stamp('brand')
        if (splash.classList.contains('qcb-out')) stamp('fade')
      } else if (points.brand) stamp('gone')
      if (boot) {
        stamp('spinner')
        const arc = parseFloat(boot.querySelector('[data-dsh-boot-spinner]')?.style.getPropertyValue('--dsh-boot-arc'))
        for (const n of [1,25,50,75,90,99,100]) if ((arc-72)/2.16 >= n-0.01) stamp('active'+n)
      }
      if (!boot && document.getElementById('root')?.childElementCount) stamp('root')
      if (!points.input && document.querySelector('[contenteditable="true"],textarea:not(:disabled)')) stamp('input')
      if (!splash && points.root) stamp('clear')
    }
    bench.take = take
    new MutationObserver(take).observe(document.body,{childList:true,subtree:true})
    document.addEventListener('visibilitychange',take)
  }
  const b = globalThis.__bench
  b.take()
  const out = {points:b.points}
  if (b.points.clear && Date.now() - b.points.clear > 500 || Date.now() - b.points.observer > 65000) {
    const rows = performance.getEntriesByType('resource')
    const plugins = rows.filter(r=>new URL(r.name).pathname.startsWith('/plugins/'))
    const stamp = e => Math.round(performance.timeOrigin + e)
    const stats = list => list.length ? {
      count:list.length, first:stamp(Math.min(...list.map(r=>r.startTime))), last:stamp(Math.max(...list.map(r=>r.responseEnd))),
      bytes:list.reduce((s,e)=>s+e.decodedBodySize,0), slowest:Math.round(Math.max(...list.map(r=>r.duration)))
    } : {count:0}
    out.done = true
    out.plugins = stats(plugins)
    out.scripts = stats(rows.filter(e=>e.initiatorType==='script'))
    out.external = stats(rows.filter(e=>/^https?:/.test(e.name) && !['localhost','127.0.0.1'].includes(new URL(e.name).hostname)))
    out.longTasks = b.long.sort((a,c)=>c[1]-a[1]).slice(0,5)
    out.longTotal = b.long.reduce((s,e)=>s+e[1],0)
  }
  return out
}

async function evaluate(page, expression) {
  const ws = new WebSocket(page.webSocketDebuggerUrl)
  try {
    return await Promise.race([new Promise((resolve,reject)=>{
      ws.onopen = ()=>ws.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{expression,returnByValue:true}}))
      ws.onmessage = e=>{
        const m = JSON.parse(e.data)
        if (m.id === 1) resolve(m.result?.result?.value)
      }
      ws.onerror = ws.onclose = ()=>reject(Error('disconnected'))
    }),delay(3500,null,{ref:false})])
  } catch { return null } finally { ws.close() }
}

async function launch(tag, dir, rate=1, wait=0) {
  const journal = join(dir,'journals')
  const data = join(dir,'user-data')
  const home = join(dir,'dsh-home')
  const fresh = !existsSync(data)
  for (const folder of [journal,data,home]) mkdirSync(folder,{recursive:true})
  const env = {...process.env, DSH_DESKTOP_UPDATE_JOURNAL_DIR:journal, DSH_HOME:home}
  if (scenario === 'workspace') env.OPENCLACKY_API_KEY = 'offline-ui-test-only'
  const origin = 'http://127.0.0.1:'+ ++port
  const t = Date.now()
  const child = spawn(env.QC_EXE,['--user-data-dir='+data,'--remote-debugging-address=127.0.0.1','--remote-debugging-port='+port],{env,stdio:'ignore'})
  const at = {}
  const mark = name => { at[name] ??= Date.now() }
  let result, finish, previous = '', clean = false
  try {
    while (Date.now()-t < 80000 && child.exitCode === null) {
      const pages = await fetch(origin+'/json/list',{signal:AbortSignal.timeout(650)}).then(r=>r.json()).catch(()=>[])
      if (pages.length) mark('cdp')
      const welcome = pages.find(p=>p.url.includes('welcome.html'))
      if (welcome) {
        mark('welcome')
        if (!at.skip && Date.now()-at.welcome >= wait && await evaluate(welcome, '!!(window.dshWelcome?.skip && document.readyState === "complete")')) {
          mark('skip')
          await evaluate(welcome,'void window.dshWelcome.skip()')
        }
      }
      const main = pages.find(p=>p.url.startsWith('dsh-app://app/'))
      if (main) {
        mark('document')
        finish ??= await profile(main,t,rate)
        const read = await evaluate(main, '('+observe+')()')
        if (read) {
          result = read
          const status = Object.keys(read.points).join(' ')
          if (status !== previous) { console.log(tag,Date.now()-t,status); previous=status }
          if (read.done && (!at.welcome || at.skip)) break
        }
      }
      await delay(75)
    }
    for (const path of readdirSync(journal).filter(n=>n.endsWith('.jsonl'))) {
      for (const line of readFileSync(join(journal,path),'utf8').trim().split('\n').filter(Boolean)) {
        const row = JSON.parse(line)
        if (row.pid === child.pid && row.event !== 'state') at[row.event]=Date.parse(row.time)
      }
    }
    if (finish) await finish()
    sample(t)
    const isolated = readdirSync(home).length > 0
    const out = {tag,scenario,fresh,isolated,at,...result}
    console.log('TIMINGS',JSON.stringify(out,(_,v)=>typeof v === 'number' && v>1e12 ? v-t : v))
    if (!isolated) throw Error('Isolation check failed')
    if (!result?.points?.clear || (at.welcome && !at.skip)) throw Error('Application not ready')
    await delay(1300)
    const browser = await fetch(origin+'/json/version').then(r=>r.json()).catch(()=>null)
    if (browser?.webSocketDebuggerUrl) {
      const ws = new WebSocket(browser.webSocketDebuggerUrl)
      ws.onopen = ()=>ws.send(JSON.stringify({id:2,method:'Browser.close'}))
      ws.onerror = ()=>{}
      for (let i=0;i<25 && child.exitCode===null;i++) await delay(100)
      ws.close()
    }
    clean = child.exitCode!==null
  } finally {
    if (child.exitCode===null) spawnSync('taskkill.exe',['/PID',String(child.pid),'/T','/F'],{stdio:'ignore'})
    await delay(1500)
    console.log(tag,'normalExit',clean,'exited',child.exitCode!==null)
    if (child.exitCode===null) throw Error('Main process did not exit')
  }
}

await launch('first',first)
await launch('same-profile',first)
if (scenario==='welcome') {
  await launch('welcome-dwell',root(),1,12000)
  await launch('welcome-dwell-warm',first,1,12000)
} else {
  await launch('slow4',root(),4)
  await launch('slow8',root(),8)
  await launch('control',root())
}
