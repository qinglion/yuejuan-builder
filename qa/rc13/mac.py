"""Install two signed update ZIPs in a disposable macOS user's Applications directory."""
import hashlib, json, os, platform, plistlib, subprocess as sp, sys, time
from pathlib import Path

def sha(path, method='sha256'):
    h=hashlib.new(method)
    with path.open('rb') as f:
        for chunk in iter(lambda:f.read(1024**2),b''):
            h.update(chunk)
    return h.hexdigest()

def check(test, why):
    if not test: raise RuntimeError(why)
    print('OK',why,flush=True)

check(os.getenv('GITHUB_ACTIONS')=='true' and os.getenv('RUNNER_ENVIRONMENT')=='github-hosted'
      and os.getenv('GITHUB_REPOSITORY')=='qinglion/yuejuan-builder' and sys.platform=='darwin',
      'disposable GitHub macOS runner')
arch=sys.argv[1]
check(arch in ('arm64','x64') and platform.machine()=={'arm64':'arm64','x64':'x86_64'}[arch],'native arch '+arch)
old='0.3.0-rc.5'
target=json.loads(Path('qa/rc13/target.json').read_text())
new=target['version']
evidence=Path('evidence')
evidence.mkdir()
report={'arch':arch,'tests':[]}
def save(**details):
    report.update(details)
    (evidence/'result.json').write_text(json.dumps(report,indent=2))
def package(base,version):
    return Path(base)/('qingclaw-'+version+'-mac-'+arch+'.zip')
first=package('old',old)
last=package('candidate',new)
import base64
expected={'arm64':'Ec+IUZO2EBAFZF2/CWtcXg3sgv1d5xWerjWiBp4JGqKDqddL5yez1ZLaitZSbDvIJmcZgSSZK4krIsygT1Sshg==',
          'x64':'SBbwFBsa9VEaRs3sUHx9H8EHYn5nqIVbOUPkyKkxDtIKx9eOOnUJ31XgIa60rCwfYmxzS1AMxoPPsRo5jsKSPA=='}
check(sha(first,'sha512')==base64.b64decode(expected[arch]).hex(),'installed baseline matches public feed')
receipt=json.loads(Path('candidate/acceptance.json').read_text())
for k,v in dict(version=new,target='mac-'+arch,run=target['macos'],client=target['client'],
                builder=target['builder'],ocr=target['ocr']).items():
    check(receipt[k]==v,'receipt '+k+' '+v)
check(sha(last)==receipt['files'][last.name],'candidate digest')
dmg=last.with_suffix('.dmg')
check(sha(dmg)==receipt['files'][dmg.name],'candidate installer digest')
sp.run(['codesign','--verify','--strict',dmg],check=True)
sp.run(['xcrun','stapler','validate',dmg],check=True)
save(receipt=receipt,dmgChecked=True)
app=Path.home()/'Applications/青狮龙虾.app'
data=Path.home()/'Library/Application Support/QingClaw'
profile=data/'dsh-home'
storage=profile/'storages'
temp=Path(os.environ['RUNNER_TEMP'])/'mac-smoke'
temp.mkdir()
app.parent.mkdir(exist_ok=True)
check(not app.exists() and not data.exists(),'clean account')
seed=(temp/'test-projects').resolve()
for p in ['草拟-副本','案件📁','案卷 A','未加入的项目']:
    (seed/p).mkdir(parents=True)
marker=seed/'案卷 A'/'笔记.txt'
marker.write_text('offline fixture')
units=['workspace','schedule']
def seed_legacy():
    storage.mkdir(parents=True,exist_ok=True)
    for name in units:
        f=name+'.json'
        (storage/f).write_text((Path('qa/rc13/fixtures')/f).read_text().replace('@@ROOT@@',str(seed)))
    sp.run([sys.executable,'-IB','qa/rc13/sessions/install.py',seed,profile,'--zstd'],check=True)
    logs=list((profile/'sessions').glob('*/sess-*/session.v4.jsonl.zstd'))
    check(len(logs)==9,'nine synthetic legacy sessions')
    return {f:f.read_bytes() for f in logs}
def snapshots():
    return {n:(storage/(n+'.json')).read_bytes() for n in units}
def inspect():
    state={k:json.loads(b) for k,b in snapshots().items()}
    workspace=state['workspace']
    tasks=state['schedule']['tables']['tasks']
    rows=workspace['tables']['workspaces']
    print('Stored rows',len(rows),'session counts',[len(row['sessionIds']) for row in rows.values()],
          'fixture matches',[k in rows for k in original['workspace']['tables']['workspaces']],flush=True)
    legacy=original['workspace']['tables']['workspaces']
    ids={sid for v in legacy.values() for sid in v['sessionIds']}
    current=[sid for row in rows.values() for sid in row['sessionIds']]
    check(len(ids)==9 and all(current.count(k)==1 for k in ids),'nine distinct original links, each exactly once')
    check(all(k in rows and v['sessionIds']==[i for i in rows[k]['sessionIds'] if i in ids]
              for k,v in legacy.items()),'all original workspaces, associations and relative order')
    check([k for k in workspace['global']['workspaceIds'] if k in legacy]==original['workspace']['global']['workspaceIds'],'workspace order')
    extras=[]
    for sid in current:
        if sid in ids: continue
        log=[f for f in (profile/'sessions').glob('*/*/session.v4.jsonl.zstd') if f.parent.name==sid]
        info={'schedule':sid.startswith('session-schedule-'),'hasLog':bool(log),
              'reserved':any(t['target'].get('sessionId')==sid for t in tasks.values())}
        if log:
            probe='''const b=require("node:fs").readFileSync(process.argv[1]);
const [h,...events]=require("node:zlib").zstdDecompressSync(b).toString().trim().split(/\\r?\\n/).map(x=>JSON.parse(x))
console.log(JSON.stringify({seeded:h.isSeeded,scheduleInbox:events.some(e=>e.type==='agent/inbox/spliced' && (e.data?.inserted||[]).some(i=>i.source?.kind==='schedule')),types:events.map(x=>x.type),headerKeys:Object.keys(h)}))'''
            info.update(json.loads(sp.check_output(['node','-e',probe,str(log[0])])))
        extras.append(info)
    print('Additional sessions',json.dumps(extras),flush=True)
    report['tests'][-1].update({'extras':extras,'originalMessages':9})
    save()
    check(all(not x.get('scheduleInbox') and not {'turn/start','user/message','assistant/message'}.intersection(x.get('types',[])) for x in extras),
          'no extra turns or messages')
    for key,t in original['schedule']['tables']['tasks'].items():
        check(all(t.get(f)==tasks[key].get(f) for f in ('lastDelivery','pendingDelivery','involvedSessionIds'))
              and t['deliveryHistory']['records']==tasks[key]['deliveryHistory']['records'],'no new delivery for '+key)
    check(all(t['record']['scheduledAt'].startswith('2099-') for k,t in tasks.items() if k in original['schedule']['tables']['tasks']),
          'future dates retained')
    for key in ('pinnedSessionIds','archivedSessionIds'):
        check(workspace['global'][key]==original['workspace']['global'][key],key)
    check(all(k in tasks and tasks[k]['status']==v['status'] and tasks[k]['record']['title']==v['record']['title'] for k,v in original['schedule']['tables']['tasks'].items()),'4 scheduled tasks with statuses')
    check(all(f.read_bytes().startswith(b) for f,b in sessions.items()),'all original messages retained')
    check(marker.read_text()=='offline fixture','file preserved')
    versions={k:v['unit']['version'] for k,v in state.items()}
    print('Storage versions',versions,flush=True)
    return versions
def install(archive,version):
    dest=temp/version
    dest.mkdir()
    sp.run(['ditto','-x','-k',archive,dest],check=True)
    src=dest/app.name
    sp.run(['codesign','--verify','--deep','--strict',src],check=True)
    plist=plistlib.loads((src/'Contents/Info.plist').read_bytes())
    check(plist['CFBundleIdentifier']=='com.qinglion.qingclaw' and plist['CFBundleShortVersionString']==version,
          'signed bundle '+version)
    if version==new:
        sp.run(['xcrun','stapler','validate',src],check=True)
    if app.exists(): app.rename(temp/'previous.app')
    src.rename(app)
    if version==new:
        installed=json.loads(sp.check_output(['node','qa/rc13/inspect.mjs',app/'Contents/Resources',arch]))
        check(installed['sha256']==target['ocr'],'verified installed OCR plugin '+installed['sha256'])
        save(installed=installed)
    return app/'Contents/MacOS'/plist['CFBundleExecutable']
def exercise(exe,phase):
    print('Launching',phase,flush=True)
    env={k:os.environ[k] for k in ('HOME','USER','TMPDIR','LOGNAME','LANG','PATH','SHELL') if k in os.environ}
    env['DSH_TELEMETRY_DISABLED']='1'
    env['QINGCLAW_AUTO_DIAGNOSTICS']='0'
    env['NO_PROXY']='localhost,127.0.0.1,::1'
    env['HTTP_PROXY']=env['HTTPS_PROXY']='http://127.0.0.1:1'
    journal=temp/(phase+'-journals')
    env['DSH_DESKTOP_UPDATE_JOURNAL_DIR']=str(journal)
    with (temp/(phase+'.log')).open('wb') as logfile:
        proc=sp.Popen([exe],cwd=temp,env=env,stdout=logfile,stderr=sp.STDOUT)
        try:
            deadline=time.monotonic()+95
            window=None
            ready=False
            while time.monotonic()<deadline and proc.poll() is None:
                time.sleep(2)
                visible=sp.run(['./check-window',str(proc.pid)],capture_output=True,text=True,timeout=8)
                entries=[json.loads(line) for path in journal.glob('*.jsonl') for line in path.read_bytes().splitlines() if line.endswith(b'}')]
                ready=any(e.get('pid')==proc.pid and e['version']==(old if phase in ('init','old') else new) and e['event']=='workspace-ready' for e in entries)
                if any(e['event']=='workspace-failed' for e in entries):
                    break
                if ready and visible.returncode==0:
                    window=visible.stdout.strip()
                    break
            time.sleep(8)
            check(proc.poll() is None,'process still running '+phase)
            report['tests'].append({'phase':phase,'window':window,'ready':ready})
            print('Observed',phase,window,ready,flush=True)
            save()
            if phase!='init':
                report['tests'][-1]['storage']=inspect()
            save()
            check(ready,'workspace ready '+phase)
            check(window and sp.run(['./check-window',str(proc.pid)]).returncode==0,'visible native window '+phase)
        finally:
            if proc.poll() is None:
                stop='appkit'
                try:
                    sp.run(['./check-window',str(proc.pid),'quit'],timeout=8)
                    proc.wait(timeout=35)
                except sp.TimeoutExpired:
                    stop='termination-signal'
                    proc.terminate()
                    try:
                        proc.wait(timeout=20)
                    except sp.TimeoutExpired:
                        stop='forced-stop'
                        proc.kill()
                        proc.wait(timeout=15)
                print('Shutdown',phase,stop,proc.returncode,flush=True)
                report.setdefault('shutdown',{})[phase]=[stop,proc.returncode]
                save()
            time.sleep(3)
exe=install(first,old)
exercise(exe,'init')
sessions=seed_legacy()
original={k:json.loads(b) for k,b in snapshots().items()}
exercise(exe,'old')
baseline=snapshots()
check(all(v==2 for v in inspect().values()),'legacy input')
exe=install(last,new)
exercise(exe,'upgrade')
for key,data in baseline.items():
    filename=key+'-'+hashlib.sha256(data).hexdigest()+'.json'
    copy=profile/'pre-v3-backups'/filename
    check(copy.read_bytes()==data and (copy.stat().st_mode&0o777)==0o600,'verified backup '+key)
save(backups=True)
exercise(exe,'restart')
for key,data in baseline.items():
    copy=profile/'pre-v3-backups'/(key+'-'+hashlib.sha256(data).hexdigest()+'.json')
    check(copy.read_bytes()==data,'backup after relaunch '+key)
save(passed=True)
