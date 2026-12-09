import { execFileSync } from 'node:child_process'
import { cp, mkdir, readdir } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
const { signStage } = await import(pathToFileURL(resolve('scripts/qingclaw/sign-windows-stage.mjs')))
await signStage(process.argv[2], async (input,output)=>{
  const names = await readdir(input)
  if (!names.length || names.length > 100) throw new Error('Unexpected batch size: '+names.length)
  await mkdir(output, {recursive:true})
  const copies = []
  for(const name of names) {
    const target=join(output,name)
    await cp(join(input,name),target)
    copies.push(target)
  }
  const env=process.env
  execFileSync(env.QA_PYTHON,[env.QA_TSA_SCRIPT,env.QA_OPENSSL,env.QA_TS_AREA,...copies],{stdio:'inherit'})
  console.log('Local Authenticode batch returned '+copies.length+' signed files')
})
