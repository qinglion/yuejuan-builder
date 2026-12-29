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
def install(root,home):
    if not root.is_absolute() or not home.is_absolute():raise ValueError('Absolute root and isolated DSH home required')
    source=Path(__file__).parent/'templates'
    prepared=[]
    for i,name in enumerate(('案卷 A','案件📁','草拟-副本')):
        cwd=root/name
        for j in range(3):
            sid=f'sess-{i}-{j}'
            raw=(source/sid/'session.v4.jsonl').read_text(encoding='utf-8')
            if raw.count('@@ROOT@@')!=1:raise ValueError(sid)
            text=raw.replace('@@ROOT@@',json.dumps(str(root),ensure_ascii=False)[1:-1])
            rows=[json.loads(line) for line in text.splitlines()]
            if len(rows)!=4 or sid not in text or str(cwd) not in json.dumps(rows[0],ensure_ascii=False).replace(chr(92)*2,chr(92)):raise ValueError(sid)
            target=home/'sessions'/project_key(str(cwd))/sid/'session.v4.jsonl'
            if target.parent.exists():raise FileExistsError('Refusing to overwrite an existing session: '+sid)
            prepared.append((cwd,target,text))
    for cwd,target,text in prepared:
        cwd.mkdir(parents=True,exist_ok=True)
        target.parent.mkdir(parents=True,exist_ok=False)
        with target.open('x',encoding='utf-8') as f:f.write(text)
        target.chmod(0o600)
    print('Seeded 9 uncompressed v4 synthetic sessions')
if __name__=='__main__':
    if len(sys.argv)!=3:raise SystemExit('usage: python3 install.py ROOT DSH_HOME')
    install(Path(sys.argv[1]),Path(sys.argv[2]))
