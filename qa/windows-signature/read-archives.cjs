const fs = require('node:fs');
const path = require('node:path');
const [root,out,report] = process.argv.slice(2);
const entries = [];
function walkAsar(archive) {
  const fd = fs.openSync(archive, 'r');
  try {
    const pre = Buffer.alloc(16);
    fs.readSync(fd, pre, 0, 16, 0);
    const base = 8 + pre.readUInt32LE(4);
    const size = pre.readUInt32LE(12);
    if (base < size + 16 || size > 100_000_000) throw Error('Invalid asar header: '+archive);
    const buf = Buffer.alloc(size);
    fs.readSync(fd, buf, 0, size, 16);
    const identity = path.relative(root,archive);
    function members(files, prefix) {
      for(const [name,entry] of Object.entries(files)){
        if(!name || name==='..' || /[\\/:]/.test(name))throw Error('Invalid archive name');
        const member = path.join(prefix,name);
        if(entry.files){ members(entry.files,member); continue; }
        if(!/\.(exe|dll|node|whl|zip|7z|asar|cat)$/i.test(name))continue;
        entries.push({archive:identity, member, unpacked:!!entry.unpacked, size:entry.size});
        if(!entry.unpacked && /\.(exe|dll|node)$/i.test(name) && entry.offset!==undefined){
          const dest=path.join(out,identity,member);
          const payload=Buffer.alloc(entry.size);
          const n=fs.readSync(fd,payload,0,entry.size,base+Number(entry.offset));
          if(n!==entry.size)throw Error('Truncated archive member');
          fs.mkdirSync(path.dirname(dest),{recursive:true});
          fs.writeFileSync(dest,payload);
        }
      }
    }
    members(JSON.parse(buf.toString('utf8')).files,'');
  }finally{fs.closeSync(fd);}
}
function walk(dir){for(const e of fs.readdirSync(dir,{withFileTypes:true})){const p=path.join(dir,e.name);if(e.isDirectory())walk(p);else if(e.name.endsWith('.asar'))walkAsar(p);}}
walk(root);
fs.writeFileSync(report,JSON.stringify(entries,null,2));
