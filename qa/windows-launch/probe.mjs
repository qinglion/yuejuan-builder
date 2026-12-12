import { spawnSync } from 'node:child_process'

export function sample(t) {
  const cmd = [
    '$result = @(Get-CimInstance Win32_Process -Filter "Name = \'青狮龙虾.exe\'" | ForEach-Object {',
    '$role = if ($_.CommandLine -match "dsh-desktop-host") {"host"} elseif ($_.CommandLine -match "--type=([a-z-]+)") {$Matches[1]} else {"main"}',
    '[PSCustomObject]@{role=$role; start=([DateTimeOffset]$_.CreationDate).ToUnixTimeMilliseconds()-'+t+'; cpuMs=[int](($_.KernelModeTime+$_.UserModeTime)/10000); reads=$_.ReadOperationCount; readMB=[math]::Round($_.ReadTransferCount/1mb,1)}',
    '}); $result | ConvertTo-Json -Compress'
  ].join('\n')
  const r = spawnSync('pwsh.exe',['-NoProfile','-NonInteractive','-Command',cmd],{encoding:'utf8',timeout:9000})
  if (r.status===0) console.log('SAMPLE',r.stdout.trim())
}

export async function profile(page, t, rate) {
  const ws = new WebSocket(page.webSocketDebuggerUrl)
  const batch = new Map()
  let external = 0
  const responses = new Map()
  const request = (method,params={})=>new Promise((resolve,reject)=>{
    const id = responses.size+1
    responses.set(id, m=>m.error ? reject(Error(method)) : resolve(m.result))
    ws.send(JSON.stringify({method,params,id}))
  })
  await new Promise((resolve,reject)=>{ ws.onopen=resolve;ws.onerror=reject })
  ws.onmessage = e=>{
    const m = JSON.parse(e.data)
    if (m.id) {responses.get(m.id)?.(m);return}
    const p=m.params
    if (m.method==='Network.requestWillBeSent') {
      const u = new URL(p.request.url)
      const local = ['localhost','127.0.0.1','app'].includes(u.hostname)
      if (!local && /^https?:$/.test(u.protocol)) external++
      if (local && (u.pathname.startsWith('/plugins/') || p.type==='Script')) {
        batch.set(p.requestId,{type:u.pathname.startsWith('/plugins/')?'plugin':'script',at:Math.round(p.wallTime*1000-t),start:p.timestamp,bytes:0})
      }
    } else if (p?.requestId && batch.has(p.requestId)) {
      const row = batch.get(p.requestId)
      if (m.method==='Network.responseReceived') row.ttfb=Math.round(1000*(p.timestamp-row.start))
      if (m.method==='Network.dataReceived') row.bytes+=p.dataLength
      if (m.method==='Network.loadingFinished') row.ms=Math.round(1000*(p.timestamp-row.start))
    }
  }
  await request('Network.enable')
  await request('Performance.enable')
  if (rate!==1) await request('Emulation.setCPUThrottlingRate',{rate})
  const baseline = await request('Performance.getMetrics')
  const prep = Date.now()-t
  const durations = raw=>Object.fromEntries(raw.metrics.filter(x=>['ScriptDuration','TaskDuration','LayoutDuration','RecalcStyleDuration'].includes(x.name)).map(x=>[x.name,Math.round(x.value*1000)]))
  return async()=>{
    const end = durations(await request('Performance.getMetrics'))
    const initial = durations(baseline)
    for (const key in end) end[key]-=initial[key]
    const values=Array.from(batch.values())
    const largest=values.sort((a,b)=>b.bytes-a.bytes).slice(0,5).map(({start,...publicStats})=>publicStats)
    console.log('PROBE',JSON.stringify({prep,rate,external,localScripts:values.length,largest,end}))
    ws.close()
  }
}
