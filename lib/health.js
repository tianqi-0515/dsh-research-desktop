import { mkdir, readFile, writeFile } from 'node:fs/promises'
import path from 'node:path'
import { LIBRARY_DIR, queryEntries, saveEntry } from './store.js'
import { runDesktop } from './pwsh.js'
import { fetchPage } from './web.js'
import { browse, closeBrowser, status as browserStatus } from './browser.js'

const HEALTH_FILE = path.join(LIBRARY_DIR, 'health.json')

const LABELS = { dsh: 'DSH', electron: 'Electron', node: 'Node', edge: 'Edge' }

export async function readHealth() {
  try {
    const raw = await readFile(HEALTH_FILE, 'utf8')
    const parsed = JSON.parse(raw)
    return parsed && typeof parsed === 'object' ? parsed : {}
  } catch {
    return {}
  }
}

async function writeHealth(patch) {
  await mkdir(LIBRARY_DIR, { recursive: true })
  const previous = await readHealth()
  const next = { ...previous, ...patch }
  await writeFile(HEALTH_FILE, `${JSON.stringify(next, null, 2)}\n`, 'utf8')
  return next
}

/** 可能的 DSH CLI 清单路径：环境变量优先，再用可执行文件位置推导。
 *  安装布局有两种：打包态的 resources/app.asar 与解包后的 resources/app，
 *  两种都要试，否则解包之后就再也读不到 DSH 版本。 */
function versionCandidates() {
  const candidates = []
  const installDir = process.env.DSH_INSTALL_DIR
  if (installDir) candidates.push(path.join(installDir, 'package.json'))

  // 相对 resources 目录的候选路径
  const insideResources = [
    path.join('app', 'dsh', 'node_modules', '@deepseek-ai', 'dsh', 'package.json'),
    path.join('app.asar', 'dsh', 'node_modules', '@deepseek-ai', 'dsh', 'package.json'),
    path.join('app', 'node_modules', '@deepseek-ai', 'dsh', 'package.json'),
  ]

  // 从可执行文件位置：<安装目录>\resources\<相对路径>
  try {
    const exeDir = path.dirname(process.execPath)
    for (const relative of insideResources) {
      candidates.push(path.join(exeDir, 'resources', relative))
    }
  } catch {}

  // 从 Electron 的 resources 路径：<resources>\<相对路径>
  if (process.resourcesPath) {
    for (const relative of insideResources) {
      candidates.push(path.join(process.resourcesPath, relative))
    }
  }

  return [...new Set(candidates)]
}

/**
 * 收集当前运行环境的版本指纹。DSH 版本依次尝试环境变量与安装目录推导；
 * 都读不到就只留 Electron + Node 指纹——它们同样能反映大版本升级。
 */
export async function collectEnvironment() {
  const environment = {
    electron: process.versions.electron ?? null,
    node: process.version,
  }
  for (const candidate of versionCandidates()) {
    try {
      const parsed = JSON.parse(await readFile(candidate, 'utf8'))
      if (parsed?.version) {
        environment.dsh = parsed.version
        break
      }
    } catch {}
  }
  return environment
}

/**
 * 与上次启动记录比较版本。有变化时返回人话描述的差异列表，
 * 并更新记录（这样同一次变更只提示一次）。
 */
export async function detectEnvironmentChange() {
  const current = await collectEnvironment()
  const previous = await readHealth()
  const changes = []
  for (const key of ['dsh', 'electron', 'node']) {
    const before = previous[key]
    const after = current[key]
    if (before && after && before !== after) {
      changes.push(`${LABELS[key] ?? key} ${before} → ${after}`)
    }
  }
  await writeHealth({ ...current, checkedAt: new Date().toISOString() })
  return { current, previous, changes, firstRun: !previous.checkedAt }
}

export async function recordEdgeVersion(version) {
  if (!version) return
  try {
    await writeHealth({ edge: version })
  } catch {}
}

/**
 * 逐项冒烟测试。默认只测不需要浏览器的四项；full 会额外拉起受控浏览器
 * （并在结束时关掉），因为那是随 Edge 升级最可能失效的一环。
 */
export async function runHealthChecks(options = {}) {
  const full = options.full === true
  const results = []

  try {
    const result = await runDesktop('windows')
    const count = result.windows?.length ?? 0
    results.push({ name: '窗口枚举', ok: count > 0, detail: `${count} 个可见窗口` })
  } catch (error) {
    results.push({ name: '窗口枚举', ok: false, detail: String(error?.message ?? error) })
  }

  try {
    const page = await fetchPage('https://www.example.com/', { maxChars: 400 })
    results.push({
      name: '网页抓取',
      ok: Boolean(page.text),
      detail: page.text ? `HTTP ${page.status}，${page.chars} 字` : '正文为空',
    })
  } catch (error) {
    results.push({ name: '网页抓取', ok: false, detail: String(error?.message ?? error) })
  }

  try {
    await saveEntry({
      title: '健康检查记录',
      url: 'https://example.com/_healthcheck',
      category: '系统自检',
      summary: '由 rd_health 自动写入，同网址会覆盖，不会堆积',
    })
    const queried = await queryEntries({ keyword: '健康检查记录', limit: 1 })
    results.push({
      name: '资料库读写',
      ok: queried.total >= 1,
      detail: `写入并可查询，库内共 ${queried.librarySize} 条`,
    })
  } catch (error) {
    results.push({ name: '资料库读写', ok: false, detail: String(error?.message ?? error) })
  }

  try {
    const result = await runDesktop('snapshot', { maxElements: 6 })
    results.push({
      name: '界面快照',
      ok: Boolean(result.window),
      detail: `窗口「${result.window?.title ?? '(空标题)'}」，${result.count ?? 0} 个元素`,
    })
  } catch (error) {
    results.push({ name: '界面快照', ok: false, detail: String(error?.message ?? error) })
  }

  if (full) {
    try {
      const page = await browse('https://www.example.com/', { waitMs: 2500, maxChars: 300 })
      results.push({
        name: '浏览器控制',
        ok: Boolean(page.text),
        detail: page.text ? `读到 ${page.chars} 字` : '正文为空',
      })
    } catch (error) {
      results.push({ name: '浏览器控制', ok: false, detail: String(error?.message ?? error) })
    } finally {
      try {
        const info = await browserStatus()
        if (info.running && info.browser) await recordEdgeVersion(info.browser)
      } catch {}
      try {
        await closeBrowser()
      } catch {}
    }
  }

  return results
}

/**
 * 汇总成一段可读报告：逐项结果 + 版本 + 与上次启动的差异 + 失败时的判断建议。
 */
export function formatHealthReport(results, environment, previous) {
  const passed = results.filter((item) => item.ok).length
  const lines = [`自检结果：${passed}/${results.length} 通过`, '']

  for (const item of results) {
    lines.push(`${item.ok ? '✅' : '❌'} ${item.name}${item.detail ? `：${item.detail}` : ''}`)
  }

  lines.push('')
  lines.push(`当前环境：DSH ${environment.dsh ?? '(未识别)'} · Electron ${environment.electron ?? '?'} · Node ${environment.node}`)
  if (previous.dsh || previous.edge) {
    lines.push(`上次记录：DSH ${previous.dsh ?? '(无)'} · Edge ${previous.edge ?? '(无)'}`)
  }
  if (environment.dsh && previous.dsh && environment.dsh !== previous.dsh) {
    lines.push(`⚠️ DSH 版本发生变化：${previous.dsh} → ${environment.dsh}`)
  }

  if (passed < results.length) {
    const failedNames = results.filter((item) => !item.ok).map((item) => item.name)
    lines.push('')
    lines.push(`失败项：${failedNames.join('、')}`)
    if (failedNames.length === 1 && failedNames[0] === '浏览器控制') {
      lines.push('判断：只有受控浏览器失败，最可能是 Edge 升级后 Chromium 收紧了调试协议（例如 Origin 校验、/json/new 的请求方法）。其余能力不受影响。')
    } else if (failedNames.includes('窗口枚举') || failedNames.includes('资料库读写')) {
      lines.push('判断：基础能力失败，优先怀疑 DSH 升级改动了插件接口或工具注册方式，这会导致插件整体不可用。')
    } else {
      lines.push('判断：部分能力受限，请把这份报告交给 lead，由它按失败项逐个修复。')
    }
  }

  return lines.join('\n')
}

export { HEALTH_FILE }
