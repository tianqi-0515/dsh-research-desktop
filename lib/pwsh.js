import { spawn } from 'node:child_process'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const moduleDir = path.dirname(fileURLToPath(import.meta.url))
const SCRIPT = path.join(moduleDir, '..', 'scripts', 'desktop.ps1')

export const STATE_DIR = path.join(os.tmpdir(), 'dsh-research-desk')

const POWERSHELL = process.env.SystemRoot
  ? path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
  : 'powershell.exe'

function spawnPowershell(action, inputFile, outFile, timeoutMs) {
  return new Promise((resolve, reject) => {
    let child
    try {
      child = spawn(
        POWERSHELL,
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          SCRIPT,
          '-Action',
          action,
          '-InputFile',
          inputFile,
          '-OutFile',
          outFile,
          '-StateDir',
          STATE_DIR,
        ],
        { windowsHide: true, stdio: 'ignore' },
      )
    } catch (error) {
      reject(error)
      return
    }

    let settled = false
    const timer = setTimeout(() => {
      if (settled) return
      settled = true
      try {
        child.kill()
      } catch {}
      reject(new Error(`桌面操作超时（${timeoutMs} 毫秒）`))
    }, timeoutMs)

    child.on('error', (error) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      reject(error)
    })

    child.on('exit', (code) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      resolve(code)
    })
  })
}

/**
 * 调用 desktop.ps1 的一个动作。参数经临时文件传递，结果也从临时文件读回，
 * 避免命令行转义与 stdio 管道限制。返回解析后的对象；脚本内部报错会抛出。
 */
export async function runDesktop(action, params = {}, options = {}) {
  const timeoutMs = options.timeoutMs ?? 25000
  const dir = await mkdtemp(path.join(os.tmpdir(), 'rd-desk-'))
  const inputFile = path.join(dir, 'input.json')
  const outFile = path.join(dir, 'output.json')
  try {
    await writeFile(inputFile, JSON.stringify(params ?? {}), 'utf8')
    const code = await spawnPowershell(action, inputFile, outFile, timeoutMs)
    let raw = ''
    try {
      raw = await readFile(outFile, 'utf8')
    } catch {
      raw = ''
    }
    if (!raw || !raw.trim()) {
      throw new Error(`桌面操作没有返回结果（退出码 ${code}）；请确认当前是 Windows 桌面会话`)
    }
    let parsed
    try {
      parsed = JSON.parse(raw)
    } catch {
      throw new Error(`桌面操作返回了无法解析的结果：${raw.slice(0, 200)}`)
    }
    if (parsed && parsed.ok === false) throw new Error(parsed.error || '桌面操作失败')
    return parsed
  } finally {
    await rm(dir, { recursive: true, force: true }).catch(() => {})
  }
}
