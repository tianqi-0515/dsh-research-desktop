import { appendFile, mkdir, readFile, rename, writeFile } from 'node:fs/promises'
import os from 'node:os'
import path from 'node:path'

export const LIBRARY_DIR = process.env.RD_LIBRARY_DIR
  ? path.resolve(process.env.RD_LIBRARY_DIR)
  : path.join(os.homedir(), '.dsh', 'research-desk')
const LIBRARY_FILE = path.join(LIBRARY_DIR, 'library.jsonl')
const DIGEST_DIR = path.join(LIBRARY_DIR, 'digests')

async function ensureDir(dir) {
  await mkdir(dir, { recursive: true })
}

function makeId() {
  const stamp = Date.now().toString(36)
  const rand = Math.random().toString(36).slice(2, 6)
  return `r-${stamp}-${rand}`
}

function normalizeTags(tags) {
  if (!Array.isArray(tags)) return []
  const seen = new Set()
  const out = []
  for (const raw of tags) {
    const tag = String(raw ?? '').trim()
    if (!tag || seen.has(tag)) continue
    seen.add(tag)
    out.push(tag)
  }
  return out
}

/** 读取整个资料库；损坏的行会被跳过而不是让整个库不可用。 */
export async function readLibrary() {
  let raw = ''
  try {
    raw = await readFile(LIBRARY_FILE, 'utf8')
  } catch {
    return []
  }
  const entries = []
  for (const line of raw.split('\n')) {
    const trimmed = line.trim()
    if (!trimmed) continue
    try {
      entries.push(JSON.parse(trimmed))
    } catch {}
  }
  return entries
}

async function writeLibrary(entries) {
  await ensureDir(LIBRARY_DIR)
  const tmp = `${LIBRARY_FILE}.${process.pid}.tmp`
  const body = entries.map((entry) => JSON.stringify(entry)).join('\n')
  await writeFile(tmp, body ? `${body}\n` : '', 'utf8')
  await rename(tmp, LIBRARY_FILE)
}

/**
 * 保存一条资料。同一网址且同标题的条目会被更新而不是重复追加。
 * 返回 { id, created, deduped }。
 */
export async function saveEntry(input = {}) {
  const title = String(input.title ?? '').trim()
  if (!title) throw new Error('资料必须有标题')

  const entry = {
    id: '',
    title,
    url: String(input.url ?? '').trim(),
    category: String(input.category ?? '未分类').trim() || '未分类',
    tags: normalizeTags(input.tags),
    summary: String(input.summary ?? '').trim(),
    keyPoints: Array.isArray(input.keyPoints)
      ? input.keyPoints.map((item) => String(item ?? '').trim()).filter(Boolean)
      : [],
    content: String(input.content ?? '').trim(),
    source: String(input.source ?? '').trim(),
    savedAt: new Date().toISOString(),
  }

  await ensureDir(LIBRARY_DIR)
  const entries = await readLibrary()

  const existingIndex = entries.findIndex(
    (item) =>
      (entry.url && item.url === entry.url) ||
      (item.title === entry.title && item.category === entry.category && !entry.url && !item.url),
  )

  if (existingIndex >= 0) {
    const previous = entries[existingIndex]
    entry.id = previous.id
    entry.createdAt = previous.createdAt ?? previous.savedAt ?? entry.savedAt
    entries[existingIndex] = entry
    await writeLibrary(entries)
    return { id: entry.id, created: false, deduped: true, category: entry.category }
  }

  entry.id = makeId()
  entry.createdAt = entry.savedAt
  await appendFile(LIBRARY_FILE, `${JSON.stringify(entry)}\n`, 'utf8')
  return { id: entry.id, created: true, deduped: false, category: entry.category }
}

function matchesKeyword(entry, keyword) {
  if (!keyword) return true
  const needle = keyword.toLowerCase()
  const haystack = [
    entry.title,
    entry.summary,
    entry.content,
    entry.category,
    ...(entry.tags ?? []),
    ...(entry.keyPoints ?? []),
  ]
    .join(' ')
    .toLowerCase()
  return haystack.includes(needle)
}

/** 按分类、标签、关键词、时间过滤资料。 */
export async function queryEntries(options = {}) {
  const entries = await readLibrary()
  const keyword = String(options.keyword ?? '').trim()
  const category = String(options.category ?? '').trim()
  const tag = String(options.tag ?? '').trim()
  const since = String(options.since ?? '').trim()
  const limit = Math.max(1, Math.min(Number(options.limit) || 20, 200))

  let filtered = entries.filter((entry) => {
    if (category && entry.category !== category) return false
    if (tag && !(entry.tags ?? []).includes(tag)) return false
    if (since) {
      const stamp = entry.savedAt ?? ''
      if (stamp < since) return false
    }
    return matchesKeyword(entry, keyword)
  })

  filtered.sort((a, b) => String(b.savedAt ?? '').localeCompare(String(a.savedAt ?? '')))
  const total = filtered.length
  if (options.recent !== false) filtered = filtered.slice(0, limit)
  else filtered = filtered.slice(0, limit)

  return { total, entries: filtered, librarySize: entries.length, libraryDir: LIBRARY_DIR }
}

/** 返回分类与标签统计，供汇总时挑选归类方式。 */
export async function summarizeLibrary() {
  const entries = await readLibrary()
  const categories = new Map()
  const tags = new Map()
  for (const entry of entries) {
    const category = entry.category || '未分类'
    categories.set(category, (categories.get(category) ?? 0) + 1)
    for (const tag of entry.tags ?? []) tags.set(tag, (tags.get(tag) ?? 0) + 1)
  }
  return {
    total: entries.length,
    libraryDir: LIBRARY_DIR,
    categories: [...categories.entries()].sort((a, b) => b[1] - a[1]).map(([name, count]) => ({ name, count })),
    tags: [...tags.entries()].sort((a, b) => b[1] - a[1]).slice(0, 40).map(([name, count]) => ({ name, count })),
  }
}

function escapeCell(text) {
  return String(text ?? '').replace(/\|/g, '\\|').replace(/\n+/g, ' ')
}

/**
 * 生成分类汇总 Markdown 文档并写入资料库的 digests 目录。
 * sections 由调用方给出（已按分类组织），这里只负责排版与落盘。
 */
export async function writeDigest({ title, intro, sections = [], notes = [] }) {
  await ensureDir(DIGEST_DIR)
  const now = new Date()
  const stamp = `${now.getFullYear()}${String(now.getMonth() + 1).padStart(2, '0')}${String(now.getDate()).padStart(2, '0')}-${String(now.getHours()).padStart(2, '0')}${String(now.getMinutes()).padStart(2, '0')}`
  const safeTitle = String(title || '资料汇总').replace(/[\\/:*?"<>|]/g, '_').slice(0, 60)
  const fileName = `${safeTitle}-${stamp}.md`
  const filePath = path.join(DIGEST_DIR, fileName)

  const lines = []
  lines.push(`# ${title || '资料汇总'}`)
  lines.push('')
  lines.push(`生成时间：${now.toLocaleString('zh-CN', { timeZone: 'Asia/Shanghai' })}`)
  if (intro) {
    lines.push('')
    lines.push(intro)
  }

  if (Array.isArray(notes) && notes.length) {
    lines.push('')
    for (const note of notes) lines.push(`> ${note}`)
  }

  for (const section of sections) {
    lines.push('')
    lines.push(`## ${section.name}`)
    if (section.summary) {
      lines.push('')
      lines.push(section.summary)
    }
    if (Array.isArray(section.items) && section.items.length) {
      lines.push('')
      lines.push('| 标题 | 要点 | 来源 |')
      lines.push('| --- | --- | --- |')
      for (const item of section.items) {
        const points = Array.isArray(item.keyPoints) && item.keyPoints.length ? item.keyPoints.join('；') : item.summary || ''
        const source = item.url ? `[链接](${item.url})` : item.source || '—'
        lines.push(`| ${escapeCell(item.title)} | ${escapeCell(points)} | ${source} |`)
      }
    }
  }

  lines.push('')
  await writeFile(filePath, lines.join('\n'), 'utf8')

  const content = lines.join('\n')
  return {
    path: filePath,
    dir: DIGEST_DIR,
    chars: content.length,
    preview: content.slice(0, 1200),
  }
}

export function digestDir() {
  return DIGEST_DIR
}

export function libraryFile() {
  return LIBRARY_FILE
}
