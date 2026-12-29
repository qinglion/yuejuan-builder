"""Install nine synthetic logs from templates/ into a fresh isolated DSH home. Python 3.9+."""
import json,re,sys
from pathlib import Path
def project_key(cwd):
    # packages/session/session-persistence-jsonl/src/format.ts projectKey (JavaScript UTF-16).
    encoded=cwd.encode('utf-16-be','surrogatepass')
    out=''
    sep=False
    for i in range(0,len(encoded),2):
        unit=int.from_bytes(encoded[i:i+2],'big')
        ch=chr(unit)
        if ch in ('/',chr(92),':'):
            if not sep:out+='-'
            sep=True
        else:
            out+=ch if re.fullmatch('[A-Za-z0-9._-]',ch) else '~%04X'%unit
            sep=False
    return '--'+(out.lstrip('-') or 'root')[:251]+'--'
def zstd_frame(raw):
    """Single-segment Zstandard frame containing one raw block for a small synthetic log."""
    if not 0<len(raw)<131072:raise ValueError('synthetic frame size')
    return bytes.fromhex('28b52ffda0')+len(raw).to_bytes(4,'little')+((len(raw)<<3)|1).to_bytes(3,'little')+raw
def install(root,home,zstd=False):
    if not root.is_absolute() or not home.is_absolute():raise ValueError('Absolute root and isolated DSH home required')
    source=Path(__file__).parent/'templates'
    prepared=[]
    for i,name in enumerate(('案卷 A','案件📁','草拟-副本')):
        cwd=root/name
        for j in range(3):
            sid=f'sess-{i}-{j}'
            raw=(source/sid/'session.v4.jsonl').read_text(encoding='utf-8')
            if raw.count('@@ROOT@@')!=1:raise ValueError(sid)
            lines=raw.splitlines()
            header=json.loads(lines[0])
            if len(lines)!=4 or header['id']!=sid or header['cwd']!='@@ROOT@@/'+name:raise ValueError(sid)
            header['cwd']=str(cwd)
            lines[0]=json.dumps(header,ensure_ascii=False,separators=(',',':'))
            text=chr(10).join(lines)+chr(10)
            data=text.encode('utf-8')
            if zstd:
                header,sep,events=data.partition(bytes([10]))
                data=zstd_frame(header+sep)+zstd_frame(events)
            target=home/'sessions'/project_key(str(cwd))/sid/('session.v4.jsonl.zstd' if zstd else 'session.v4.jsonl')
            if target.parent.exists():raise FileExistsError('Refusing to overwrite an existing session: '+sid)
            prepared.append((cwd,target,data))
    for cwd,target,data in prepared:
        cwd.mkdir(parents=True,exist_ok=True)
        target.parent.mkdir(parents=True,exist_ok=False)
        with target.open('xb') as f:f.write(data)
        target.chmod(0o600)
    print('Seeded 9 synthetic v4 sessions', 'zstd' if zstd else 'none')
if __name__=='__main__':
    if sys.argv[3:] not in ([],['--zstd']) or len(sys.argv)<3:raise SystemExit('usage: python3 install.py ROOT DSH_HOME [--zstd]')
    install(Path(sys.argv[1]),Path(sys.argv[2]),len(sys.argv)==4)
