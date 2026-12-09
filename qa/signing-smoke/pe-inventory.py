import json, hashlib, os, struct
from pathlib import Path
items=[]
qa=Path('C:/qa')
def is_pe(stream, start, size):
    if size < 64: return False
    stream.seek(start)
    head=stream.read(64)
    if head[:2] != b'MZ': return False
    offset=struct.unpack_from('<I',head,0x3c)[0]
    if offset<64 or offset+4>size: return False
    stream.seek(start+offset)
    return stream.read(4)==b'PE\0\0'
def record(scope, label, path):
    with path.open('rb') as f:
        digest=hashlib.file_digest(f,'sha256').hexdigest()
    items.append(dict(scope=scope,path=label,extension=Path(label).suffix.lower() or '(none)',size=path.stat().st_size,sha256=digest,actual=str(path.resolve())))
def archived_members(stream, directory, prefix, offset, archive, label):
    for name, info in directory.items():
        member=f'{prefix}/{name}'
        if 'files' in info:
            archived_members(stream,info['files'],member,offset,archive,label)
        elif 'offset' in info and not info.get('unpacked'):
            start=offset+int(info['offset']); size=info['size']
            if is_pe(stream,start,size):
                stream.seek(start)
                target=qa/'packed'/f'{len(items)}{Path(name).suffix}'
                target.write_bytes(stream.read(size))
                record('runtime-asar-packed',label+'!'+member, target)
(qa/'packed').mkdir(exist_ok=True)
for scope,root in [('runtime',qa/'app'),('installer-members',qa/'outer'),('uninstaller-members',qa/'inner'),('installer-exe',Path('original'))]:
    for a,b,files in os.walk(root):
        for name in files:
            path=Path(a)/name
            label=path.relative_to(root).as_posix()
            with path.open('rb') as f:
                if is_pe(f,0,path.stat().st_size): record(scope,label,path)
                if scope=='runtime' and name.lower().endswith('.asar'):
                    f.seek(0)
                    _,header_size,_,json_len=struct.unpack('<4I',f.read(16))
                    archived_members(f,json.loads(f.read(json_len))['files'],'',8+header_size,path,label)
Path('pe-raw.json').write_text(json.dumps(items,ensure_ascii=False),encoding='utf-8')
print('PE inventory sizes', [(key,len([x for x in items if x['scope']==key])) for key in sorted(set(x['scope'] for x in items))])
