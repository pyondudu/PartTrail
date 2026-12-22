export const STATUS = {
  quoted: { label: '已報價', hint: '等待確認下單' },
  ordered: { label: '已下單', hint: '已用印回傳、交期已確認' },
  received: { label: '已收貨', hint: '已到貨' },
}
export const STATUS_KEYS = Object.keys(STATUS)

export const SOON_DAYS = 3

function parseDate(s) {
  const [y, m, d] = s.split('-').map(Number)
  return new Date(y, m - 1, d)
}

export function todayStr(offset = 0) {
  const d = new Date()
  d.setDate(d.getDate() + offset)
  return localDateStr(d)
}

// 時間戳記 → 本地日期 YYYY-MM-DD（直接切字串會拿到 UTC 日期，早上 8 點前差一天）
export function localDateStr(t) {
  const d = new Date(t)
  return [d.getFullYear(), String(d.getMonth() + 1).padStart(2, '0'), String(d.getDate()).padStart(2, '0')].join('-')
}

export function daysLeft(due) {
  if (!due) return null
  return Math.round((parseDate(due) - parseDate(todayStr())) / 86400000)
}

// 緊急程度：overdue / soon / normal / done / none
export function urgency(item) {
  if (item.status === 'received') return 'done'
  if (item.status !== 'ordered' || !item.due_date) return 'none'
  const d = daysLeft(item.due_date)
  if (d < 0) return 'overdue'
  if (d <= SOON_DAYS) return 'soon'
  return 'normal'
}

export function daysText(item) {
  if (item.status === 'received') return item.received_date ? `${fmtDate(item.received_date)} 到貨` : '已收貨'
  const d = daysLeft(item.due_date)
  if (d === null) return '未定交期'
  if (d < 0) return `逾期 ${-d} 天`
  if (d === 0) return '今天到貨'
  return `剩 ${d} 天`
}

const WEEK = '日一二三四五六'
export function fmtDate(s) {
  if (!s) return '—'
  const d = parseDate(s)
  return `${d.getFullYear()}/${d.getMonth() + 1}/${d.getDate()}（${WEEK[d.getDay()]}）`
}

export function fmtDateTime(s) {
  if (!s) return '—'
  const d = new Date(s)
  return d.toLocaleString('zh-TW', { hour12: false, year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit' })
}

export function fmtMoney(n) {
  if (n === null || n === undefined || n === '') return '—'
  return Number(n).toLocaleString('zh-TW')
}

// 報價明細：單價為未稅，稅金 5% 四捨五入
export const TAX_RATE = 0.05

export function lineAmount(l) {
  if (l.qty === null || l.qty === undefined || l.qty === '' || l.price === null || l.price === undefined || l.price === '') return null
  return Math.round(Number(l.qty) * Number(l.price) * 100) / 100
}

// 成本（未稅）：有報價明細金額就用明細合計；否則由含稅報價金額換算（estimated）；都沒有回傳 null
export function untaxedCost(item) {
  const lines = item.quote_lines ?? []
  if (lines.some((l) => lineAmount(l) !== null)) return { amount: quoteTotals(lines).subtotal, estimated: false }
  if (item.quote_amount !== null && item.quote_amount !== undefined && item.quote_amount !== '') {
    return { amount: Math.round(Number(item.quote_amount) / (1 + TAX_RATE)), estimated: true }
  }
  return { amount: null, estimated: false }
}

export function quoteTotals(lines) {
  const list = lines ?? []
  // 單價為負的列（運費折扣、折讓）不是實際料件，不算進數量合計
  const qty = list.reduce((s, l) => s + (Number(l.price) < 0 ? 0 : Number(l.qty) || 0), 0)
  const subtotal = list.reduce((s, l) => s + (lineAmount(l) ?? 0), 0)
  const tax = Math.round(subtotal * TAX_RATE)
  return { qty, subtotal, tax, total: subtotal + tax }
}

// 總表品名下方的灰色小字：報價明細第一列的品名（只取第一行），多項時註明共幾項
export function firstLineText(item) {
  const lines = (item.quote_lines ?? []).filter((l) => String(l.name ?? '').trim())
  if (!lines.length) return ''
  const first = String(lines[0].name).trim().split('\n')[0]
  return lines.length > 1 ? `${first}（共 ${lines.length} 項）` : first
}

// 給被追問時貼到 LINE / Teams 的進度文字
export function progressText(item) {
  const lines = [
    `【${item.part_name}】`,
    `廠商：${item.vendor}`,
    item.qty ? `數量：${item.qty} ${item.unit || ''}` : null,
    ...(item.quote_lines ?? []).map((l) => `・${l.name} ${l.qty ?? ''} ${l.unit || ''}`.trim()),
    `狀態：${STATUS[item.status].label}`,
  ]
  if (item.status === 'ordered') lines.push(`預計交期：${fmtDate(item.due_date)}（${daysText(item)}）`)
  if (item.status === 'received') {
    lines.push(`到貨日：${fmtDate(item.received_date)}`)
  }
  return lines.filter(Boolean).join('\n')
}
export const ICON = import.meta.env.BASE_URL + 'app-icon.svg'
export const SITE_NAME = __SITE_NAME__
export const SITE_TAGLINE = __SITE_TAGLINE__

// 主管/同事用名字當帳號：Supabase 需要 Email，輸入沒有 @ 時補上這個假網域
// （例：benson → benson@parttrail.local；在 Supabase 建帳號時也用這個格式）
export const LOGIN_DOMAIN = 'parttrail.local'
export function toLoginEmail(input) {
  const v = input.trim().toLowerCase()
  return v.includes('@') ? v : `${v}@${LOGIN_DOMAIN}`
}

// 讓元素左右晃一下（輸入錯誤提示）；可重複觸發
export function shake(el) {
  if (!el) return
  el.classList.remove('shake')
  void el.offsetWidth
  el.classList.add('shake')
  el.addEventListener('animationend', () => el.classList.remove('shake'), { once: true })
}
