import { reactive } from 'vue'
import { supabase } from './supabase'
import { fetchAll } from './paging'

export const store = reactive({
  session: null,
  role: null, // null＝還沒讀到角色（載入中或讀取失敗）
  items: [],
  loading: false,
  error: '', // 首次載入失敗的訊息；App.vue 會顯示並提供重試
  get isEditor() { return this.role === 'editor' },
})

let channel = null
let gen = 0 // 每次換帳號＋1，讓上一個帳號還沒回來的查詢作廢
let inflight = null // 進行中的料件讀取 { gen, promise, changes }
let loadedAt = 0

const userId = (s) => s?.user?.id

export async function initAuth() {
  // 不在 callback 裡直接查詢（auth 內部有鎖），延後到下一輪
  supabase.auth.onAuthStateChange((_event, session) => {
    if (userId(session) === userId(store.session)) { store.session = session; return }
    setTimeout(() => { if (userId(session) !== userId(store.session)) setSession(session) })
  })
  document.addEventListener('visibilitychange', () => {
    // 手機從背景回來時補抓漏掉的異動；30 秒內抓過就不重抓
    if (document.visibilityState === 'visible' && store.role && Date.now() - loadedAt > 30000) loadItems({ quiet: true })
  })
  await start()
}

async function start() {
  store.error = ''
  const { data, error } = await supabase.auth.getSession()
  // 斷線導致 token 無法更新：登入資訊還在，顯示重試而不是登入頁
  if (error?.name === 'AuthRetryableFetchError') { store.error = '無法連線到伺服器'; return }
  if (userId(data.session) !== userId(store.session)) await setSession(data.session)
}

export function retry() {
  return store.session ? setSession(store.session) : start()
}

async function setSession(session) {
  const my = ++gen
  store.session = session
  store.role = null
  store.items = []
  store.error = ''
  store.loading = Boolean(session)
  if (channel) { supabase.removeChannel(channel); channel = null }
  if (!session) return
  const { data, error } = await supabase.from('profiles').select('role').eq('id', session.user.id).maybeSingle()
  if (my !== gen) return
  if (error) {
    store.loading = false
    store.error = '讀取帳號權限失敗：' + error.message
    return
  }
  store.role = data?.role ?? 'viewer'
  subscribe()
  await loadItems()
}

function subscribe() {
  let first = true
  channel = supabase
    .channel('items-changes')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'items' }, onChange)
    .subscribe((status) => {
      if (status !== 'SUBSCRIBED') return
      // 斷線重連後補抓斷線期間的異動；第一次連上時 loadItems 已經在抓
      if (!first || store.error) loadItems({ quiet: true })
      first = false
    })
}

// 有報價明細的料件以整張報價單為一筆，一律顯示 1 set（舊資料存的是數量合計）
function normalize(row) {
  return row.quote_lines?.length ? { ...row, qty: 1, unit: 'set' } : row
}

function onChange({ eventType, new: row, old }) {
  if (eventType === 'DELETE') dropItem(old.id)
  else upsertItem(row)
}

// 存檔後直接更新畫面，不必等即時推播
export function upsertItem(row) {
  inflight?.changes.set(row.id, row)
  applyUpsert(row)
}

export function dropItem(id) {
  inflight?.changes.set(id, null)
  store.items = store.items.filter((i) => i.id !== id)
}

function applyUpsert(row) {
  const idx = store.items.findIndex((i) => i.id === row.id)
  if (idx < 0) store.items.push(normalize(row))
  // 較舊的推播晚到時不蓋掉新資料
  else if (new Date(row.updated_at) >= new Date(store.items[idx].updated_at)) store.items[idx] = normalize(row)
}

// quiet：背景更新，不顯示骨架；失敗時保留現有資料，等下次重連或回到前景再抓
export function loadItems({ quiet = false } = {}) {
  if (inflight?.gen === gen) return inflight.promise
  const job = { gen, changes: new Map() }
  inflight = job
  if (!quiet) store.loading = true
  job.promise = (async () => {
    const { data, error } = await fetchAll(() => supabase.from('items').select('*'))
    if (inflight === job) inflight = null
    if (job.gen !== gen) return
    store.loading = false
    if (error) {
      if (!quiet) store.error = '讀取料件失敗：' + error.message
      return
    }
    store.error = ''
    loadedAt = Date.now()
    store.items = data.map(normalize)
    // 讀取期間進來的異動可能比查詢結果新，再套用一次
    for (const [id, row] of job.changes) {
      if (row) applyUpsert(row)
      else store.items = store.items.filter((i) => i.id !== id)
    }
  })()
  return job.promise
}

export function getItem(id) {
  return store.items.find((i) => i.id === id)
}
