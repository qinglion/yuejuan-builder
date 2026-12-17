// An isolated connector uses the actual signed helper and the desktop's lifetime.
// No keyboard, mouse, screen or file operations are requested from the helper.
import { spawn } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { readFile } from 'node:fs/promises'
import { createConnection } from 'node:net'
import { createInterface } from 'node:readline'
import { setTimeout as delay } from 'node:timers/promises'

function reader(stream) {
  const input = createInterface({ input: stream })[Symbol.asyncIterator]()
  return async () => {
    const line = await input.next()
    if (line.done) throw Error('Helper stopped')
    return JSON.parse(line.value)
  }
}

export async function startHelper(mode, executable, owner) {
  if (process.env.GITHUB_ACTIONS !== 'true' || !['legacy', 'idle', 'busy'].includes(mode)) throw Error('Invalid helper scenario')
  const runtimeKey = createHash('sha256').update(await readFile(executable)).digest('hex')
  const args = mode === 'legacy' ? [] : ['--host-pid', String(owner)]
  const child = spawn(executable, ['--serve', ...args,
    '--instance-id', randomUUID().replaceAll('-', ''), '--runtime-key', runtimeKey,
    '--connect-timeout-ms', '600000', '--grace-ms', '3000'], { windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'] })
  const exited = once(child, 'exit')
  const ready = await reader(child.stdout)()
  child.stdin.end()
  if ((await exited)[0] !== 0 || ready.type !== 'ready' || ready.runtimeKey !== runtimeKey ||
    !Number.isSafeInteger(ready.pid) || ready.pid <= 0 || !ready.endpoint.startsWith('\\\\.\\pipe\\')) {
    throw Error('Helper identity check failed')
  }
  const evidence = { mode, pid: ready.pid, runtimeKey, calls: 0 }
  let socket
  let read
  const probe = async () => {
    socket.write(JSON.stringify({ id: String(evidence.calls + 1), method: 'getCapabilities', params: {} }) + '\n')
    const reply = await read()
    if (reply.error || !reply.result || reply.id !== String(evidence.calls + 1)) throw Error('Helper query failed')
    evidence.calls++
    evidence.lastCallMs = Date.now()
  }
  if (mode === 'busy') {
    socket = createConnection(ready.endpoint)
    await once(socket, 'connect')
    socket.on('error', () => { evidence.disconnected = true })
    read = reader(socket)
    const inputGap = { show: 'off', activate: { quietForMs: 1000, maxWaitMs: 4000, events: 'keyboard' },
      useSystemInput: { quietForMs: 500, maxWaitMs: 1000, events: 'all' } }
    socket.write(JSON.stringify({ type: 'hello', protocol: 1, runtimeKey, config: {
      maxRequestBytes: 1048576, maxResponseBytes: 33554432, axTimeoutMs: 5000, textEventIntervalMs: 0,
      screenshotTimeoutMs: 10000, timeoutMs: 15000, graceMs: 3000, pollIntervalMs: 25, maxClickHoldMs: 1000, inputGap,
    } }) + '\n')
    if ((await read()).instanceId !== ready.instanceId) throw Error('Unexpected helper session')
    await probe()
  }
  return {
    evidence,
    async atRestart() {
      process.kill(ready.pid, 0)
      if (socket) await probe()
    },
    async untilExit() {
      if (!socket) return
      const end = Date.now() + 1200
      try {
        while (Date.now() < end) {
          await probe()
          await delay(50)
        }
      } catch {
        evidence.disconnected = true
      } finally {
        socket.destroy()
      }
    },
  }
}
