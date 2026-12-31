<script>
import { ref } from 'vue'

// 放在模組層：點進料件再回來時保留搜尋、篩選、展開狀態；序號也先沿用上次的，捲動位置才還原得了
const q = ref('')
const status = ref('')
const vendor = ref('')
const toggled = ref(new Map()) // 手動展開／收合過的型號 key → 是否展開
const units = ref([])
const trackedVendors = ref(new Set()) // 只追蹤系統設定勾了「需序號」的廠商
let cachedFor = null // units 屬於哪個帳號；換帳號時不沿用
</script>

<script setup>
import Skeleton from '../components/Skeleton.vue'
import { computed, onBeforeUnmount, onMounted, reactive, ref as vref, watch } from 'vue'
import { supabase } from '../lib/supabase'
import { fetchAll } from '../lib/paging'
import { store } from '../lib/store'
import { toast } from '../lib/toast'
import { fmtDate, todayStr, firstLineText } from '../lib/util'
import { promptBox } from '../lib/dialog'

const uid = store.session?.user?.id ?? null
if (cachedFor !== uid) {
  cachedFor = null
  q.value = status.value = vendor.value = ''
  toggled.value = new Map()
  units.value = []
}
const loading = vref(cachedFor === null)
let saves = 0

async function load() {
  const before = saves
  const [{ data, error }, { data: vs, error: vErr }] = await Promise.all([
    fetchAll(() => supabase.from('serial_units').select('*')),
    supabase.from('vendors').select('name').eq('need_serials', true),
  ])
  if ((store.session?.user?.id ?? null) !== uid) return
  // 讀取期間存過檔，這份結果可能是舊的，重抓
  if (before !== saves) return load()
  loading.value = false
  if (error || vErr) return toast('讀取庫存失敗：' + (error || vErr).message, 'error')
  trackedVendors.value = new Set((vs ?? []).map((v) => v.name))
  units.value = data ?? []
  cachedFor = uid
}

// 「/」跳到搜尋框；寬螢幕進頁直接可以打字
const searchEl = vref(null)
function onKey(e) {
  if (e.key !== '/' || e.ctrlKey || e.metaKey || e.altKey || edit.open) return
  if (/^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement?.tagName)) return
  e.preventDefault()
  searchEl.value?.focus()
}
onMounted(() => {
  load()
  window.addEventListener('keydown', onKey)
  if (window.matchMedia('(min-width: 1024px)').matches) searchEl.value?.focus({ preventScroll: true })
})
onBeforeUnmount(() => window.removeEventListener('keydown', onKey))

// 比對用：全形轉半形、不分大小寫、忽略連字號與底線
const norm = (v) => String(v ?? '').normalize('NFKC').toLowerCase().replace(/[-_\u2010-\u2015\u2212]/g, '')

// 型號：報價明細第一列（去掉「（共 N 項）」），沒有明細時用品名
function modelOf(item) {
  return firstLineText(item).replace(/（共 \d+ 項）$/, '') || String(item.part_name ?? '')
}

// 品名規格：序號所屬明細列的完整品名；舊資料用明細第一列，沒有明細用規格
function specOf(u, item) {
  const line = (item.quote_lines ?? []).find((l) => Array.isArray(l.serials) && l.serials.some((s) => String(s).trim() === u.serial))
  return String(line?.name ?? '').trim() || u.model || firstLineText(item) || item.spec || ''
}

// 可搜尋的欄位。label：畫面上沒有這一欄，命中時要在品名下註明
function fieldsOf(u, item, spec) {
  // 自動帶入的「第一項 等 N 項」說的是整張單，不能算這個序號的品名
  const autoName = u.model && / 等 \d+ 項$/.test(item.part_name ?? '')
  return [
    { key: 'serial', value: u.serial },
    { key: 'quote_no', value: item.quote_no },
    { key: 'our_quote_no', value: item.our_quote_no, label: '公司報價單號' },
    { key: 'part', value: autoName ? '' : item.part_name },
    { key: 'spec', value: spec },
    { key: 'model', value: u.model },
    { key: 'vendor', value: item.vendor },
    { key: 'item_spec', value: u.model ? '' : item.spec, label: '規格' },
    // 舊資料分不出序號屬於哪個品項，整張單的明細都比對
    ...(u.model ? [] : (item.quote_lines ?? []).map((l) => ({ key: 'line', value: l.name, label: '報價明細' }))),
    { key: 'project', value: item.project, label: '採購專案' },
    { key: 'issued_project', value: u.issued_project, label: '領用專案' },
    { key: 'note', value: u.note, label: '備註' },
  ].filter((f) => f.value).map((f) => ({ ...f, text: norm(f.value) }))
}

const itemMap = computed(() => new Map(store.items.map((i) => [i.id, i])))

// 每個序號帶上所屬料件；排序：收貨日舊到新，同日依品名、序號
const all = computed(() =>
  units.value
    .map((u) => ({ ...u, item: itemMap.value.get(u.item_id) }))
    .filter((u) => u.item && trackedVendors.value.has(u.item.vendor))
    .map((u) => {
      const spec = specOf(u, u.item)
      return { ...u, spec, modelName: u.model || modelOf(u.item), fields: fieldsOf(u, u.item, spec) }
    })
    .sort((a, b) =>
      (a.item.received_date || '9999').localeCompare(b.item.received_date || '9999')
      || String(a.item.part_name).localeCompare(String(b.item.part_name))
      || a.serial.localeCompare(b.serial, undefined, { numeric: true })))

const vendors = computed(() => [...new Set(all.value.map((u) => u.item.vendor).filter(Boolean))].sort())
// 狀態：in_stock 在庫、borrowed 在庫（借用）、issued 已領用；借用仍算在庫
const STATUS_LABEL = { in_stock: '在庫', borrowed: '在庫（借用）', issued: '已領用' }
const inStock = (u) => u.status !== 'issued'
const statusMatch = (u) => !status.value || (status.value === 'in_stock' ? inStock(u) : u.status === status.value)
const counts = computed(() => ({
  in_stock: all.value.filter(inStock).length,
  borrowed: all.value.filter((u) => u.status === 'borrowed').length,
  issued: all.value.filter((u) => u.status === 'issued').length,
}))

// 空白分隔的關鍵字須全部符合，各自可命中不同欄位
const words = computed(() => q.value.normalize('NFKC').split(/\s+/).map(norm).filter(Boolean))
const NUMBER_KEYS = ['serial', 'quote_no', 'our_quote_no']

// 廠商篩選＋搜尋（不看狀態）
const matched = computed(() =>
  all.value.flatMap((u) => {
    if (vendor.value && u.item.vendor !== vendor.value) return []
    const hits = new Set()
    const why = new Set()
    for (const w of words.value) {
      const found = u.fields.filter((f) => f.text.includes(w))
      if (!found.length) return []
      found.forEach((f) => hits.add(f.key))
      // 看得到的欄位都沒命中，才需要說明是哪個隱藏欄位
      if (found.every((f) => f.label)) why.add(`${found[0].label}：${found[0].value}`)
    }
    return [{ ...u, hits, why: [...why] }]
  }))
const hiddenCount = computed(() => matched.value.filter((u) => !statusMatch(u)).length)

// 一個型號＋廠商一組；數量不受狀態篩選影響，rows 才是要列出的序號
const groups = computed(() => {
  const m = new Map()
  for (const u of matched.value) {
    const key = u.modelName + '\u0000' + (u.item.vendor ?? '')
    let g = m.get(key)
    if (!g) m.set(key, (g = { key, model: u.modelName, vendor: u.item.vendor, parts: new Set(), in_stock: [], issued: [] }))
    g.parts.add(u.item.part_name)
    g[u.status === 'issued' ? 'issued' : 'in_stock'].push(u)
  }
  return [...m.values()]
    .map((g) => {
      const rows = [...g.in_stock, ...g.issued].filter(statusMatch)
      const parts = [...g.parts]
      return { ...g, rows, part: parts.length > 1 ? `${parts[0]} 等 ${parts.length} 種` : parts[0], borrowed: g.in_stock.filter((u) => u.status === 'borrowed').length, pickable: rows.filter(inStock) }
    })
    .filter((g) => g.rows.length)
    .sort((a, b) => a.model.localeCompare(b.model, 'zh-Hant', { numeric: true }))
})

// ── 展開：手動優先；否則命中序號／報價單號，或篩到只剩一個型號時自動展開 ──
watch(q, () => { toggled.value = new Map() })
function isOpen(g) {
  if (toggled.value.has(g.key)) return toggled.value.get(g.key)
  if (groups.value.length === 1 && (words.value.length || vendor.value)) return true
  return g.rows.some((u) => NUMBER_KEYS.some((k) => u.hits.has(k)))
}
function toggleOpen(g) {
  toggled.value = new Map(toggled.value).set(g.key, !isOpen(g))
}
const allOpen = computed(() => groups.value.length > 0 && groups.value.every(isOpen))
function toggleAllOpen() {
  const open = !allOpen.value
  toggled.value = new Map(groups.value.map((g) => [g.key, open]))
}

function issuedTip(u) {
  if (u.status !== 'issued') return u.note ? '備註：' + u.note : undefined
  return [`領用專案：${u.issued_project || '（不指定）'}`, `領用日：${fmtDate(u.issued_date)}`, u.note && '備註：' + u.note].filter(Boolean).join('\n')
}

// ── 勾選（批次領用）：換搜尋字時保留，可以連續找好幾支再一次領用 ──
const picked = vref(new Set())
const pickedUnits = computed(() => all.value.filter((u) => inStock(u) && picked.value.has(u.id)))
function toggle(id) {
  const s = new Set(picked.value)
  s.has(id) ? s.delete(id) : s.add(id)
  picked.value = s
}
const pickedIn = (g) => g.pickable.filter((u) => picked.value.has(u.id)).length
function toggleGroup(g) {
  const s = new Set(picked.value)
  const remove = pickedIn(g) === g.pickable.length
  g.pickable.forEach((u) => (remove ? s.delete(u.id) : s.add(u.id)))
  picked.value = s
}

// ── 編輯視窗：領用（可多筆）或修改單筆 ──
const edit = reactive({ open: false, mode: 'issue', ids: [], serials: [], status: 'issued', issued_project: '', issued_date: '', note: '', busy: false })

function openIssue(list) {
  Object.assign(edit, {
    open: true, mode: 'issue', ids: list.map((u) => u.id), serials: list.map((u) => u.serial),
    status: 'issued', issued_project: list[0]?.item.project || '', issued_date: todayStr(),
    note: list.length === 1 ? list[0].note || '' : '', busy: false,
  })
}
function openEdit(u) {
  Object.assign(edit, {
    open: true, mode: 'edit', ids: [u.id], serials: [u.serial], status: u.status,
    issued_project: u.issued_project || '', issued_date: u.issued_date || todayStr(),
    note: u.note || '', busy: false,
  })
}

// 專案：料件與既有領用用過的專案；「＋ 新增專案…」當場輸入
const ADD_NEW = '__add__'
const extraProjects = vref([])
const projects = computed(() =>
  [...new Set([...store.items.map((i) => i.project), ...units.value.map((u) => u.issued_project), ...extraProjects.value, edit.issued_project].filter(Boolean))]
    .sort((a, b) => a.localeCompare(b, 'zh-Hant')))
watch(() => edit.issued_project, async (v, prev) => {
  if (v !== ADD_NEW) return
  edit.issued_project = prev
  const name = (await promptBox('新增專案名稱：'))?.trim()
  if (!name) return
  if (!projects.value.includes(name)) extraProjects.value.push(name)
  edit.issued_project = name
})

async function saveEdit() {
  const issued = edit.status === 'issued'
  const patch = {
    status: edit.status,
    issued_project: issued ? edit.issued_project.trim() || null : null,
    issued_date: issued ? edit.issued_date || null : null,
  }
  // 批次領用時備註空白就不覆蓋各自原本的備註
  if (edit.ids.length === 1 || edit.note.trim()) patch.note = edit.note.trim() || null
  edit.busy = true
  const { error } = await supabase.from('serial_units').update(patch).in('id', edit.ids)
  edit.busy = false
  saves++
  if (error) return toast('儲存失敗：' + error.message, 'error')
  units.value = units.value.map((u) => (edit.ids.includes(u.id) ? { ...u, ...patch } : u))
  toast(issued ? `已領用 ${edit.ids.length} 個序號` : `已存為${STATUS_LABEL[edit.status]}`)
  picked.value = new Set()
  edit.open = false
}
</script>

<template>
  <div class="inventory">
    <div class="page-head">
      <router-link to="/" class="btn ghost small back-home">← 收貨總表</router-link>
      <h2>庫存管理</h2>
      <span class="muted small">在庫 {{ counts.in_stock }}{{ counts.borrowed ? `（借用 ${counts.borrowed}）` : '' }} · 已領用 {{ counts.issued }}</span>
    </div>

    <section class="toolbar">
      <input ref="searchEl" v-model="q" type="search" placeholder="搜尋序號、報價單號、型號、廠商、專案…" class="search" />
      <select v-model="status" aria-label="狀態">
        <option value="">全部狀態</option>
        <option value="in_stock">在庫（含借用）</option>
        <option value="borrowed">在庫（借用）</option>
        <option value="issued">已領用</option>
      </select>
      <select v-model="vendor" aria-label="廠商">
        <option value="">所有廠商</option>
        <option v-for="v in vendors" :key="v">{{ v }}</option>
      </select>
      <button class="btn" :disabled="!groups.length" @click="toggleAllOpen">{{ allOpen ? '全部收合' : '全部展開' }}</button>
    </section>

    <div v-if="store.isEditor && pickedUnits.length" class="batch-bar pick-bar">
      <strong>已選 {{ pickedUnits.length }} 個</strong>
      <button class="btn primary small" @click="openIssue(pickedUnits)">領用所選</button>
      <button class="btn ghost small" @click="picked = new Set()">清除勾選</button>
    </div>

    <Skeleton v-if="loading || store.loading" />
    <p v-else-if="!all.length" class="muted center empty">還沒有序號。系統設定勾選「需序號」的廠商，料件填寫序號後會自動出現在這裡。</p>
    <template v-else>
      <p v-if="hiddenCount" class="filter-note">
        另有 {{ hiddenCount }} 個{{ { in_stock: '已領用', issued: '在庫' }[status] ?? '其他狀態的序號' }}符合
        <button class="btn link" @click="status = ''">顯示全部</button>
      </p>
      <p v-if="!groups.length" class="muted center empty">沒有符合條件的序號</p>

      <div v-else class="lines-wrap">
        <table class="lines-table group-table">
          <thead>
            <tr>
              <th class="arrow"></th>
              <th v-if="store.isEditor" class="pick"></th>
              <th>型號</th><th>品名</th><th>廠商</th><th class="num">在庫</th><th class="num">已領用</th>
            </tr>
          </thead>
          <tbody v-for="g in groups" :key="g.key">
            <tr class="group" :class="{ open: isOpen(g) }" tabindex="0" :aria-expanded="isOpen(g)" @click="toggleOpen(g)" @keydown.enter.self="toggleOpen(g)">
              <td class="arrow"><span>▸</span></td>
              <td v-if="store.isEditor" class="pick" @click.stop>
                <input
                  v-if="g.pickable.length" type="checkbox" title="全選這個型號列出的在庫序號"
                  :checked="pickedIn(g) === g.pickable.length" :indeterminate="pickedIn(g) > 0 && pickedIn(g) < g.pickable.length"
                  @change="toggleGroup(g)"
                />
              </td>
              <td class="strong">{{ g.model }}</td>
              <td>{{ g.part }}</td>
              <td>{{ g.vendor }}</td>
              <td class="num" :class="g.in_stock.length ? 'strong' : 'muted'">{{ g.in_stock.length }}<div v-if="g.borrowed" class="sub">借用 {{ g.borrowed }}</div></td>
              <td class="num muted">{{ g.issued.length }}</td>
            </tr>
            <tr v-if="isOpen(g)" class="units">
              <td :colspan="store.isEditor ? 7 : 6">
                <table class="lines-table unit-table">
                  <thead>
                    <tr>
                      <th v-if="store.isEditor" class="pick"></th>
                      <th class="c-serial">序號</th><th class="c-vendor">廠商</th><th class="c-quote">廠商報價單號</th><th>品名／規格</th><th class="c-date">收貨日</th><th class="c-status">狀態</th>
                      <th v-if="store.isEditor" class="c-act"></th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr v-for="u in g.rows" :key="u.id" :class="{ gone: u.status === 'issued' }">
                      <td v-if="store.isEditor" class="pick">
                        <input v-if="inStock(u)" type="checkbox" :aria-label="'選取 ' + u.serial" :checked="picked.has(u.id)" @change="toggle(u.id)" />
                      </td>
                      <td class="mono"><span :class="{ hit: u.hits.has('serial') }">{{ u.serial }}</span></td>
                      <td>{{ u.item.vendor }}</td>
                      <td><span :class="{ hit: u.hits.has('quote_no') }">{{ u.item.quote_no || '—' }}</span></td>
                      <td>
                        <router-link :to="{ path: '/item/' + u.item_id, query: { from: 'inventory' } }" class="item-link">{{ u.item.part_name }}</router-link>
                        <div v-if="u.spec && u.spec !== u.item.part_name" class="sub pre">{{ u.spec }}</div>
                        <div v-for="w in u.why" :key="w" class="sub"><span class="hit">{{ w }}</span></div>
                      </td>
                      <td class="nowrap">{{ fmtDate(u.item.received_date) }}</td>
                      <td><span class="inv-tag" :class="u.status" :title="issuedTip(u)">{{ STATUS_LABEL[u.status] }}</span>
                        <div v-if="u.status === 'borrowed' && u.note" class="sub pre">{{ u.note }}</div>
                        <div v-if="u.status === 'issued' && u.issued_date" class="sub nowrap">{{ fmtDate(u.issued_date) }}</div>
                      </td>
                      <td v-if="store.isEditor" class="nowrap c-act">
                        <button v-if="inStock(u)" class="btn small" @click="openIssue([u])">領用</button>
                        <button class="btn ghost small" @click="openEdit(u)">編輯</button>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </template>

    <Transition name="dialog">
      <div v-if="edit.open" class="dialog-backdrop" @click.self="edit.open = false" @keydown.esc="edit.open = false">
        <form class="dialog inv-dialog" role="dialog" aria-modal="true" @submit.prevent="saveEdit">
          <h3>{{ edit.mode === 'edit' ? '編輯序號 ' + edit.serials[0] : edit.ids.length > 1 ? `領用 ${edit.ids.length} 個序號` : '領用 ' + edit.serials[0] }}</h3>
          <p v-if="edit.ids.length > 1" class="muted small serial-list">{{ edit.serials.join('、') }}</p>
          <label v-if="edit.mode === 'edit'">狀態
            <select v-model="edit.status">
              <option value="in_stock">在庫</option>
              <option value="borrowed">在庫（借用）</option>
              <option value="issued">已領用</option>
            </select>
          </label>
          <template v-if="edit.status === 'issued'">
            <label>專案
              <select v-model="edit.issued_project">
                <option value="">（不指定）</option>
                <option v-for="p in projects" :key="p" :value="p">{{ p }}</option>
                <option :value="ADD_NEW">＋ 新增專案…</option>
              </select>
            </label>
            <label>領用日
              <input v-model="edit.issued_date" type="date" />
            </label>
          </template>
          <label>備註
            <textarea v-model="edit.note" rows="2" :placeholder="edit.ids.length > 1 ? '空白則不更動各序號原本的備註' : edit.status === 'borrowed' ? '借用人、日期，例：Benson 12/31' : ''" />
          </label>
          <div class="dialog-actions">
            <button type="button" class="btn ghost" @click="edit.open = false">取消</button>
            <button type="submit" class="btn primary" :disabled="edit.busy">{{ edit.busy ? '儲存中…' : '儲存' }}</button>
          </div>
        </form>
      </div>
    </Transition>
  </div>
</template>

<style scoped>
.page-head { justify-content: flex-start; margin-bottom: 12px; }
.small { font-size: 0.85rem; }
.strong { font-weight: 600; }
.filter-note .btn { font-size: inherit; }
.pick-bar { border: 1px solid var(--border); }
@media (min-width: 1024px) { .pick-bar { position: sticky; top: 8px; z-index: 5; } }
.group-table { min-width: 1000px; background: var(--surface); border: 1px solid var(--border); }
.group-table .num { width: 76px; }
.arrow { width: 32px; color: var(--muted); }
.arrow span { display: inline-block; transition: transform .15s; }
.group.open .arrow span { transform: rotate(90deg); }
.pick { width: 36px; }
.pick input { width: auto; margin: 0; vertical-align: middle; }
.group { cursor: pointer; }
.group:hover, .group.open { background: var(--surface-2); }
.group:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px; }
.units > td { padding: 0 0 12px 32px; border-top: 0; background: var(--surface-2); }
.unit-table { table-layout: fixed; background: var(--surface); }
.unit-table td { overflow-wrap: anywhere; }
.unit-table .nowrap { overflow-wrap: normal; }
.unit-table .gone td { background: color-mix(in srgb, var(--muted) 14%, var(--surface)); border-color: color-mix(in srgb, var(--muted) 30%, var(--surface)); }
.unit-table .gone td:not(.c-act) { color: color-mix(in srgb, var(--text) 70%, var(--surface)); }
.unit-table .gone .item-link { color: inherit; }
.unit-table .gone .btn { background: var(--surface); }
.c-serial { width: 16%; } .c-vendor { width: 13%; } .c-quote { width: 17%; }
.c-date { width: 136px; } .c-status { width: 124px; } .c-act { width: 138px; }
.unit-table .c-act { text-align: right; }
.mono { font-family: ui-monospace, "Cascadia Mono", Consolas, monospace; }
.hit { background: var(--soon-bg); color: var(--text); border-radius: 4px; box-shadow: 0 0 0 2px var(--soon-bg); }
.btn + .btn { margin-left: 4px; }
.pick-bar .btn + .btn, .dialog-actions .btn + .btn { margin-left: 0; }
.item-link { color: var(--accent); }
.item-link:hover { text-decoration: underline; }
.inv-tag { font-size: 0.75rem; padding: 2px 8px; border-radius: 999px; white-space: nowrap; }
.inv-tag[title] { cursor: help; }
.inv-tag.in_stock { background: var(--done-bg); color: var(--done); }
.inv-tag.borrowed { background: var(--soon-bg); color: var(--soon); }
.inv-tag.issued { background: color-mix(in srgb, var(--muted) 30%, var(--surface)); color: var(--text); }
.inv-dialog { display: flex; flex-direction: column; gap: 12px; }
.inv-dialog h3 { margin: 0; }
.serial-list { margin: -6px 0 0; max-height: 80px; overflow-y: auto; }
@media (prefers-reduced-motion: reduce) { .arrow span { transition: none; } }
</style>
