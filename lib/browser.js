import { spawn } from 'node:child_process'
import { mkdir, writeFile } from 'node:fs/promises'
import path from 'node:path'
import { LIBRARY_DIR } from './store.js'

export const DEFAULT_PORT = 9222
const PROFILE_DIR = path.join(LIBRARY_DIR, 'browser-profile')

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

function candidateExecutables() {
  const roots = [
    process.env['PROGRAMFILES(X86)'],
    process.env.PROGRAMFILES,
    process.env.LOCALAPPDATA,
  ].filter(Boolean)
  const relatives = [
    path.join('Microsoft', 'Edge', 'Application', 'msedge.exe'),
    path.join('Google', 'Chrome', 'Application', 'chrome.exe'),
  ]
  const found = []
  for (const root of roots) {
    for (const relative of relatives) {
      found.push(path.join(root, relative))
    }
  }
  return found
}

async function findExisting(port) {
  try {
    const response = await fetch(`http://127.0.0.1:${port}/json/version`, {
      signal: AbortSignal.timeout(1200),
    })
    if (response.ok) {
      const info = await response.json()
      return { started: false, port, browser: info.Browser ?? 'unknown' }
    }
  } catch {}
  return null
}

/** 确保有一个带调试端口的浏览器实例在跑；没有就启动一个（登录态保存在插件数据目录）。 */
export async function ensureBrowser(port = DEFAULT_PORT) {
  const existing = await findExisting(port)
  if (existing) return existing

  let executable = null
  for (const candidate of candidateExecutables()) {
    try {
      const { access } = await import('node:fs/promises')
      await access(candidate)
      executable = candidate
      break
    } catch {}
  }
  if (!executable) throw new Error('没有找到 Edge 或 Chrome，无法启动受控浏览器')

  await mkdir(PROFILE_DIR, { recursive: true })
  const child = spawn(
    executable,
    [
      `--remote-debugging-port=${port}`,
      `--user-data-dir=${PROFILE_DIR}`,
      '--remote-allow-origins=*',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-features=Translate',
      'about:blank',
    ],
    { detached: true, stdio: 'ignore' },
  )
  child.unref()

  for (let attempt = 0; attempt < 50; attempt += 1) {
    await sleep(300)
    const info = await findExisting(port)
    if (info) return { ...info, started: true, executable }
  }
  throw new Error('浏览器已启动，但调试端口一直无法连接')
}

async function listTargets(port) {
  const response = await fetch(`http://127.0.0.1:${port}/json/list`, {
    signal: AbortSignal.timeout(4000),
  })
  if (!response.ok) throw new Error(`读取浏览器页面列表失败（HTTP ${response.status}）`)
  return response.json()
}

async function openTarget(port, url) {
  const response = await fetch(`http://127.0.0.1:${port}/json/new?${encodeURIComponent(url)}`, {
    method: 'PUT',
    signal: AbortSignal.timeout(6000),
  })
  if (response.ok) return response.json()
  return null
}

async function withPage(port, url, fn) {
  let pages = (await listTargets(port)).filter((target) => target.type === 'page')
  if (url) {
    const created = await openTarget(port, url)
    if (created?.webSocketDebuggerUrl) {
      return runOnSocket(created.webSocketDebuggerUrl, fn)
    }
    pages = (await listTargets(port)).filter((target) => target.type === 'page')
  }
  if (!pages.length) {
    const created = await openTarget(port, 'about:blank')
    if (created?.webSocketDebuggerUrl) return runOnSocket(created.webSocketDebuggerUrl, fn)
    throw new Error('浏览器里没有可用页面')
  }
  const page = pages[pages.length - 1]
  if (!page.webSocketDebuggerUrl) throw new Error('页面缺少调试地址')
  return runOnSocket(page.webSocketDebuggerUrl, fn)
}

async function runOnSocket(wsUrl, fn) {
  const socket = new WebSocket(wsUrl)
  const pending = new Map()
  let nextId = 0

  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('连接浏览器调试通道超时')), 8000)
    socket.onopen = () => {
      clearTimeout(timer)
      resolve()
    }
    socket.onerror = () => {
      clearTimeout(timer)
      reject(new Error('连接浏览器调试通道失败'))
    }
  })

  socket.onmessage = (event) => {
    let message
    try {
      message = JSON.parse(event.data)
    } catch {
      return
    }
    if (message.id && pending.has(message.id)) {
      const entry = pending.get(message.id)
      pending.delete(message.id)
      if (message.error) entry.reject(new Error(message.error.message || '浏览器返回错误'))
      else entry.resolve(message.result)
    }
  }

  const send = (method, params = {}, timeoutMs = 30000) =>
    new Promise((resolve, reject) => {
      const id = ++nextId
      const timer = setTimeout(() => {
        pending.delete(id)
        reject(new Error(`浏览器操作超时：${method}`))
      }, timeoutMs)
      pending.set(id, {
        resolve: (value) => {
          clearTimeout(timer)
          resolve(value)
        },
        reject: (error) => {
          clearTimeout(timer)
          reject(error)
        },
      })
      socket.send(JSON.stringify({ id, method, params }))
    })

  try {
    return await fn(send)
  } finally {
    try {
      socket.close()
    } catch {}
  }
}

async function evaluate(send, expression) {
  const result = await send('Runtime.evaluate', {
    expression,
    returnByValue: true,
    awaitPromise: true,
  })
  if (result?.exceptionDetails) {
    throw new Error(result.exceptionDetails.text || '页面脚本执行失败')
  }
  return result?.result?.value
}

const READ_PAGE_JS = `(() => {
  const body = document.body;
  const text = body ? body.innerText : '';
  const links = Array.from(document.querySelectorAll('a[href]')).slice(0, 40).map((a) => ({ text: (a.innerText || '').trim().slice(0, 100), url: a.href }));
  return JSON.stringify({
    title: document.title,
    url: location.href,
    text: text,
    links: links,
  });
})()`

/** 打开网址并读取渲染后的正文（适用于需要登录或依赖脚本渲染的站点）。 */
export async function browse(url, options = {}) {
  const port = options.port ?? DEFAULT_PORT
  const maxChars = options.maxChars ?? 12000
  const waitMs = options.waitMs ?? 1800
  await ensureBrowser(port)

  return withPage(port, null, async (send) => {
    await send('Page.enable')
    await send('Runtime.enable')
    await send('Page.navigate', { url })
    await sleep(waitMs)

    const raw = await evaluate(send, READ_PAGE_JS)
    const data = raw ? JSON.parse(raw) : { title: '', url, text: '', links: [] }
    const text = String(data.text ?? '')
    const truncated = text.length > maxChars
    let screenshot = null
    if (options.screenshot) {
      try {
        const shot = await send('Page.captureScreenshot', { format: 'png' })
        await writeFile(options.screenshot, Buffer.from(shot.data, 'base64'))
        screenshot = options.screenshot
      } catch {}
    }
    return {
      title: data.title || '',
      url: data.url || url,
      text: truncated ? text.slice(0, maxChars) : text,
      chars: text.length,
      truncated,
      links: Array.isArray(data.links) ? data.links.slice(0, 30) : [],
      screenshot,
    }
  })
}

/** 在受控浏览器当前页面执行任意操作（点击、输入、滚动、读取）。 */
export async function act(options = {}) {
  const port = options.port ?? DEFAULT_PORT
  await ensureBrowser(port)
  return withPage(port, null, async (send) => {
    await send('Runtime.enable')
    if (options.action === 'screenshot') {
      const shot = await send('Page.captureScreenshot', { format: 'png' })
      if (!options.out) throw new Error('screenshot 需要 out 参数（保存路径）')
      await writeFile(options.out, Buffer.from(shot.data, 'base64'))
      return { screenshot: options.out }
    }
    if (options.action === 'click') {
      if (!options.selector) throw new Error('click 需要 selector 参数')
      const value = await evaluate(
        send,
        `(() => { const el = document.querySelector(${JSON.stringify(options.selector)}); if (!el) return 'MISSING'; el.click(); return 'OK'; })()`,
      )
      if (value === 'MISSING') throw new Error(`没有找到元素：${options.selector}`)
      return { clicked: options.selector }
    }
    if (options.action === 'type') {
      if (!options.selector) throw new Error('type 需要 selector 参数')
      const value = await evaluate(
        send,
        `(() => { const el = document.querySelector(${JSON.stringify(options.selector)}); if (!el) return 'MISSING'; el.focus(); el.value = ${JSON.stringify(String(options.text ?? ''))}; el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true })); return 'OK'; })()`,
      )
      if (value === 'MISSING') throw new Error(`没有找到元素：${options.selector}`)
      return { typed: options.selector }
    }
    if (options.action === 'eval') {
      if (!options.expression) throw new Error('eval 需要 expression 参数')
      const value = await evaluate(send, options.expression)
      return { value: typeof value === 'string' ? value.slice(0, 8000) : value }
    }
    if (options.action === 'scroll') {
      const delta = Number(options.amount ?? 800)
      await evaluate(send, `window.scrollBy(0, ${delta}); 'OK'`)
      return { scrolled: delta }
    }
    throw new Error('act 的 action 只支持 click / type / eval / scroll / screenshot')
  })
}

export async function status(port = DEFAULT_PORT) {
  const existing = await findExisting(port)
  if (!existing) return { running: false, port, profileDir: PROFILE_DIR }
  const targets = await listTargets(port).catch(() => [])
  return {
    running: true,
    port,
    browser: existing.browser,
    profileDir: PROFILE_DIR,
    pages: targets
      .filter((target) => target.type === 'page')
      .map((target) => ({ title: target.title, url: target.url }))
      .slice(0, 20),
  }
}

/** 通过 CDP 的 Browser.close 关掉受控浏览器，不影响用户日常使用的 Edge。 */
export async function closeBrowser(port = DEFAULT_PORT) {
  const existing = await findExisting(port)
  if (!existing) return { closed: false, reason: '受控浏览器未运行' }
  try {
    const response = await fetch(`http://127.0.0.1:${port}/json/version`, {
      signal: AbortSignal.timeout(4000),
    })
    const version = await response.json()
    const wsUrl = version?.webSocketDebuggerUrl
    if (!wsUrl) return { closed: false, reason: '拿不到浏览器调试通道地址' }
    await runOnSocket(wsUrl, async (send) => {
      try {
        await send('Browser.close', {}, 4000)
      } catch {}
    })
    return { closed: true }
  } catch (error) {
    return { closed: false, reason: String(error?.message ?? error) }
  }
}
