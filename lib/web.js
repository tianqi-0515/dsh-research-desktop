const USER_AGENT =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'

const ENTITIES = {
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
  nbsp: ' ',
  ldquo: '“',
  rdquo: '”',
  lsquo: '‘',
  rsquo: '’',
  hellip: '…',
  mdash: '—',
  ndash: '–',
  middot: '·',
  copy: '©',
  reg: '®',
}

function decodeEntities(text) {
  return text
    .replace(/&#x([0-9a-f]+);/gi, (_, hex) => safeFromCodePoint(parseInt(hex, 16)))
    .replace(/&#(\d+);/g, (_, dec) => safeFromCodePoint(parseInt(dec, 10)))
    .replace(/&([a-z]+);/gi, (match, name) => ENTITIES[name.toLowerCase()] ?? match)
}

function safeFromCodePoint(code) {
  if (!Number.isFinite(code) || code < 0 || code > 0x10ffff) return ''
  try {
    return String.fromCodePoint(code)
  } catch {
    return ''
  }
}

function detectCharset(buffer, contentType) {
  let charset = /charset=["']?([\w-]+)/i.exec(contentType || '')?.[1]
  if (!charset) {
    const head = buffer.subarray(0, 4096).toString('latin1')
    charset = /<meta[^>]+charset=["']?([\w-]+)/i.exec(head)?.[1]
  }
  return (charset || 'utf-8').toLowerCase()
}

function decodeBody(buffer, charset) {
  let label = charset
  if (label === 'gb2312' || label === 'gb18030') label = 'gbk'
  try {
    return new TextDecoder(label, { fatal: false }).decode(buffer)
  } catch {
    try {
      return new TextDecoder('gbk', { fatal: false }).decode(buffer)
    } catch {
      return new TextDecoder('utf-8', { fatal: false }).decode(buffer)
    }
  }
}

function normalizeWhitespace(text) {
  return text
    .replace(/\r\n?/g, '\n')
    .replace(/[ \t\f\v\u00a0\u3000]+/g, ' ')
    .replace(/ *\n */g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim()
}

/** 把 HTML 转成可读正文：去掉脚本样式，block 元素转换行，解码实体。 */
export function htmlToText(html) {
  let text = html
  text = text.replace(/<!--[\s\S]*?-->/g, ' ')
  text = text.replace(/<(script|style|noscript|svg|template|iframe)\b[\s\S]*?<\/\1>/gi, ' ')
  text = text.replace(/<(br|\/p|\/div|\/section|\/article|\/li|\/tr|\/h[1-6]|\/dd|\/dt)\b[^>]*>/gi, '\n')
  text = text.replace(/<\/(td|th)\b[^>]*>/gi, ' ')
  text = text.replace(/<[^>]+>/g, ' ')
  text = decodeEntities(text)
  return normalizeWhitespace(text)
}

function extractMeta(html, name) {
  const patterns = [
    new RegExp(`<meta[^>]+(?:name|property)=["']${name}["'][^>]*content=["']([^"']*)["']`, 'i'),
    new RegExp(`<meta[^>]+content=["']([^"']*)["'][^>]*(?:name|property)=["']${name}["']`, 'i'),
  ]
  for (const pattern of patterns) {
    const match = pattern.exec(html)
    if (match?.[1]) return decodeEntities(match[1]).trim()
  }
  return ''
}

function extractTitle(html) {
  const match = /<title[^>]*>([\s\S]*?)<\/title>/i.exec(html)
  if (match?.[1]) {
    const title = decodeEntities(match[1]).replace(/\s+/g, ' ').trim()
    if (title) return title
  }
  return extractMeta(html, 'og:title')
}

const SKIP_LINK = /^(javascript:|#|mailto:|tel:)/i

function extractLinks(html, baseUrl, limit = 30) {
  const links = []
  const pattern = /<a\b[^>]*href=["']([^"']+)["'][^>]*>([\s\S]*?)<\/a>/gi
  let match
  while ((match = pattern.exec(html)) && links.length < limit) {
    const href = match[1].trim()
    if (!href || SKIP_LINK.test(href)) continue
    const label = normalizeWhitespace(decodeEntities(match[2].replace(/<[^>]+>/g, ' ')))
    if (!label) continue
    let absolute
    try {
      absolute = new URL(href, baseUrl).toString()
    } catch {
      continue
    }
    if (links.some((item) => item.url === absolute)) continue
    links.push({ text: label.slice(0, 120), url: absolute })
  }
  return links
}

/**
 * 抓取一个网页并抽取正文。只做 HTTP 请求，不执行页面脚本，
 * 因此完全由 JavaScript 渲染的页面可能拿不到正文。
 */
export async function fetchPage(url, options = {}) {
  const maxChars = options.maxChars ?? 12000
  const timeoutMs = options.timeoutMs ?? 20000
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)
  try {
    const response = await fetch(url, {
      redirect: 'follow',
      signal: controller.signal,
      headers: {
        'user-agent': USER_AGENT,
        accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,text/plain;q=0.8,*/*;q=0.5',
        'accept-language': 'zh-CN,zh;q=0.9,en;q=0.8',
      },
    })
    const buffer = Buffer.from(await response.arrayBuffer())
    const contentType = response.headers.get('content-type') || ''
    const charset = detectCharset(buffer, contentType)
    const raw = decodeBody(buffer, charset)

    const isHtml = /html|xml/i.test(contentType) || /^\s*<(!doctype|html)/i.test(raw.slice(0, 200))
    let title = ''
    let description = ''
    let text = ''
    let links = []

    if (isHtml) {
      title = extractTitle(raw)
      description = extractMeta(raw, 'description') || extractMeta(raw, 'og:description')
      text = htmlToText(raw)
      links = extractLinks(raw, response.url, options.maxLinks ?? 30)
    } else {
      text = normalizeWhitespace(raw)
    }

    const truncated = text.length > maxChars
    return {
      ok: response.ok,
      status: response.status,
      url: response.url || url,
      contentType,
      charset,
      title,
      description,
      text: truncated ? text.slice(0, maxChars) : text,
      chars: text.length,
      truncated,
      bytes: buffer.length,
      links,
    }
  } finally {
    clearTimeout(timer)
  }
}

/** 顺序或小并发抓取多个网址；单个失败不影响其它条目。 */
export async function fetchMany(urls, options = {}) {
  const concurrency = options.concurrency ?? 3
  const results = new Array(urls.length)
  let cursor = 0

  async function worker() {
    while (cursor < urls.length) {
      const index = cursor++
      const url = urls[index]
      try {
        results[index] = await fetchPage(url, options)
      } catch (error) {
        results[index] = {
          ok: false,
          url,
          error: error?.name === 'AbortError' ? '请求超时' : String(error?.message ?? error),
        }
      }
    }
  }

  await Promise.all(Array.from({ length: Math.min(concurrency, urls.length) }, worker))
  return results
}
