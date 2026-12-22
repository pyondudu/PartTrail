<script setup>
import { computed, nextTick, onBeforeUnmount, onMounted, reactive, ref, watch, watchEffect } from 'vue'
import { onBeforeRouteLeave, useRoute, useRouter } from 'vue-router'
import { supabase } from '../lib/supabase'
import { store, getItem, loadItems, upsertItem } from '../lib/store'
import { uploadAttachments, renameDuplicates, fileProblem } from '../lib/attachments'
import { STATUS, STATUS_KEYS, todayStr, fmtMoney, lineAmount, quoteTotals, shake } from '../lib/util'
import { toast } from '../lib/toast'
import { alertBox, confirmBox, promptBox, dialogState } from '../lib/dialog'
import Skeleton from '../components/Skeleton.vue'

const props = defineProps({ id: String })
const router = useRouter()
const route = useRoute()
const isNew = computed(() => !props.id)

const EMPTY = {
  project: '', our_quote_no: '', part_name: '', spec: '', qty: null, unit: 'pcs',
  vendor: '', requester: '',
  quote_no: '', quote_amount: null, quote_date: todayStr(),
  status: 'quoted', order_date: null, due_date: null,
  received_date: null, serials: '', note: '',
}
const blankLine = (unit = 'pcs') => ({ name: '', qty: null, unit, price: null, serialsText: '' })
const form = reactive({ ...EMPTY, quote_lines: [blankLine()] })
// 新增時通常報價單一到就已下單：預設「已下單」、下單日帶今天，只有報價時再點回「已報價」
if (isNew.value) setStatus('ordered')
const original = ref(null)
// 未儲存離開提示：記下載入完成時的表單內容，之後有改或有待上傳附檔就算有變更
const snapshot = ref(isNew.value ? JSON.stringify(form) : null)
const saved = ref(false)
const reason = ref('')
const err = ref('')
const busy = ref(false)
const amountTouched = ref(false) // 報價金額手動改過就不再依明細覆蓋
const lineSerialMode = ref(true) // 序號依報價明細品項分開填；舊資料（只有單一序號欄）載入時設為 false

watchEffect(() => {
  if (isNew.value || original.value) return
  const item = getItem(props.id)
  if (item) {
    original.value = item
    for (const k of Object.keys(EMPTY)) form[k] = item[k] ?? EMPTY[k]
    form.quote_lines = item.quote_lines?.length
      ? item.quote_lines.map(({ serials, ...l }) => ({ ...JSON.parse(JSON.stringify(l)), serialsText: (serials ?? []).join('\n') }))
      : [blankLine()]
    // 舊資料：序號只存在 items.serials、明細列沒有分開填 → 先維持單一序號欄
    lineSerialMode.value = !(item.serials && !item.quote_lines?.some((l) => l.serials?.length))
    // 舊資料的報價金額與明細總計不同時，視為手動輸入，不自動覆蓋
    amountTouched.value = item.quote_amount !== null && item.quote_amount !== quoteTotals(item.quote_lines).total
    // 等明細帶入數量／名稱的 watch 跑完再記快照，才不會一打開就算「有變更」
    nextTick(() => {
      snapshot.value = JSON.stringify(form)
      // 從明細頁按「✓ 已收貨」過來（需序號廠商）：切成已收貨並移到序號欄；在快照之後才改，沒存就離開會提示
      if (route.query.receive && form.status === 'ordered') {
        setStatus('received')
        focusSerials()
      }
    })
  }
})

// 報價明細（未稅單價）：有填明細時，數量、單位、報價金額（含稅）與空白品名自動帶入
const filledLines = computed(() => form.quote_lines.filter((l) => String(l.name ?? '').trim() || l.qty || l.price))
const hasLines = computed(() => filledLines.value.length > 0)
const totals = computed(() => quoteTotals(filledLines.value))
const autoName = computed(() => {
  const list = filledLines.value
  if (!list.length) return ''
  const first = String(list[0].name ?? '').trim().split('\n')[0]
  return list.length > 1 ? `${first} 等 ${list.length} 項` : first
})
const LINE_UNITS = ['pcs', 'set', 'EA', '支', '個', '組']

function addLine() {
  form.quote_lines.push(blankLine(form.quote_lines.at(-1)?.unit || 'pcs'))
}
function removeLine(i) {
  form.quote_lines.splice(i, 1)
  if (!form.quote_lines.length) form.quote_lines.push(blankLine())
}

watch(totals, (t) => {
  if (!hasLines.value) return
  // 總表以整張報價單為一筆：1 set，細項點進去看報價明細
  form.qty = 1
  form.unit = 'set'
  if (!amountTouched.value) form.quote_amount = t.total
})
watch(autoName, (v, prev) => {
  if (v && (!form.part_name || form.part_name === prev)) form.part_name = v
})

const dirty = computed(() => !saved.value && snapshot.value !== null && (snapshot.value !== JSON.stringify(form) || pending.value.length > 0 || reason.value.trim() !== ''))
onBeforeRouteLeave(async () => {
  if (!dirty.value) return true
  return confirmBox('有未儲存的變更，確定要離開嗎？', { ok: '離開不儲存', cancel: '繼續編輯', danger: true })
})
function onBeforeUnload(e) {
  if (dirty.value) { e.preventDefault(); e.returnValue = '' }
}
// 編輯中按 Ctrl／⌘＋Enter 直接儲存
function onKeydown(e) {
  if (e.key === 'Enter' && (e.ctrlKey || e.metaKey) && !busy.value && !dialogState.open && store.isEditor) { e.preventDefault(); save() }
}
window.addEventListener('beforeunload', onBeforeUnload)
window.addEventListener('keydown', onKeydown)
onBeforeUnmount(() => {
  window.removeEventListener('beforeunload', onBeforeUnload)
  window.removeEventListener('keydown', onKeydown)
})

const dueChanged = computed(() => original.value?.due_date && form.due_date !== original.value.due_date)

// 下拉選單：名單來自 Supabase 表（不寫進公開程式碼）；需求人選「＋ 新增…」可當場加入，廠商到設定頁新增。
// 編輯舊資料時，不在名單上的值也保留顯示
const ADD_NEW = '__add__'
function nameList(table, field, label) {
  const list = ref([])
  onMounted(async () => {
    const { data, error } = await supabase.from(table).select('name')
    if (error) err.value = `讀取${label}清單失敗：` + error.message
    list.value = (data ?? []).map((r) => r.name)
  })
  watch(() => form[field], async (v, prev) => {
    if (v !== ADD_NEW) return
    form[field] = prev
    const name = (await promptBox(`新增${label}名稱：`))?.trim()
    if (!name) return
    const { error } = await supabase.from(table).insert({ name })
    if (error && error.code !== '23505') return toast(`新增${label}失敗：` + error.message, 'error')
    if (!list.value.includes(name)) list.value.push(name)
    form[field] = name
  })
  return computed(() => [...new Set([...list.value, form[field]].filter(Boolean))].sort((a, b) => a.localeCompare(b, 'zh-Hant')))
}
const vendors = nameList('vendors', 'vendor', '廠商')
const requesters = nameList('requesters', 'requester', '需求人')

// 貨件序號：設定頁勾「需序號」的廠商，標為已收貨時必填；一行一個，貼上時逗號、句點、空白也當分隔
const serialVendors = ref(new Set())
const serialVendorsReady = supabase.from('vendors').select('name').eq('need_serials', true).then(({ data }) => {
  serialVendors.value = new Set((data ?? []).map((r) => r.name))
})
const needSerials = computed(() => serialVendors.value.has(form.vendor))
const splitSerials = (t) => String(t ?? '').split(/[\s,，、;；.。&＆/／|｜]+/).filter(Boolean)
// 有報價明細時，每個品項（有品名、單價不為負）各自填序號，庫存才分得出型號
const serialLines = computed(() => filledLines.value.filter((l) => String(l.name ?? '').trim() && !(Number(l.price) < 0)))
const perLine = computed(() => lineSerialMode.value && serialLines.value.length > 0)
const lineTitle = (l) => String(l.name ?? '').trim().split('\n')[0]
const lineSerialCount = (l) => splitSerials(l.serialsText).length
const serialList = computed(() => (perLine.value ? serialLines.value.flatMap((l) => splitSerials(l.serialsText)) : splitSerials(form.serials)))
const dupSerials = computed(() => [...new Set(serialList.value.filter((s, i, a) => a.indexOf(s) !== i))])
// 舊資料改為按品項分開填：原本的序號先放到第一項，再自行剪下貼到其他品項
function splitByLine() {
  serialLines.value[0].serialsText = splitSerials(form.serials).join('\n')
  lineSerialMode.value = true
}
async function focusSerials() {
  await serialVendorsReady
  await nextTick()
  const el = document.querySelector('.serial-input')
  el?.scrollIntoView({ behavior: 'smooth', block: 'center' })
  el?.focus({ preventScroll: true })
}
const expectQty = computed(() => (hasLines.value ? totals.value.qty : form.qty))

// 專案：列出進行中（未收貨）料件的專案；新專案當場輸入，存檔後自然出現在清單
const extraProjects = ref([])
const projects = computed(() => {
  const active = store.items.filter((i) => i.status !== 'received').map((i) => i.project)
  return [...new Set([...active, ...extraProjects.value, form.project].filter(Boolean))].sort((a, b) => a.localeCompare(b, 'zh-Hant'))
})
watch(() => form.project, async (v, prev) => {
  if (v !== ADD_NEW) return
  form.project = prev
  const name = (await promptBox('新增專案名稱：'))?.trim()
  if (!name) return
  if (!projects.value.includes(name)) extraProjects.value.push(name)
  form.project = name
})

// 單位：常用的直接選，其他可當場輸入；編輯舊資料時不在清單上的值也保留顯示
const UNITS = ['pcs', 'set']
const extraUnits = ref([])
const units = computed(() => [...new Set([...UNITS, ...extraUnits.value, form.unit].filter(Boolean))])
watch(() => form.unit, async (v, prev) => {
  if (v !== ADD_NEW) return
  form.unit = prev
  const name = (await promptBox('輸入單位：', { placeholder: '例：箱、卷、m' }))?.trim()
  if (!name) return
  if (!units.value.includes(name)) extraUnits.value.push(name)
  form.unit = name
})

// 儲存時一併上傳的附檔（多頁報價單可連續拍照或多選）；圖片附縮圖預覽
const pending = ref([])
function addFiles(e) {
  const chosen = [...e.target.files]
  e.target.value = ''
  const problems = chosen.map(fileProblem).filter(Boolean)
  if (problems.length) toast(problems.join('；'), 'error')
  const files = renameDuplicates(chosen.filter((f) => !fileProblem(f)), pending.value.map((p) => p.file.name))
  for (const file of files) {
    pending.value.push({ file, url: file.type.startsWith('image/') ? URL.createObjectURL(file) : null })
  }
}
function removePending(i) {
  const [p] = pending.value.splice(i, 1)
  if (p.url) URL.revokeObjectURL(p.url)
}
onBeforeUnmount(() => pending.value.forEach((p) => p.url && URL.revokeObjectURL(p.url)))

function setStatus(k) {
  form.status = k
  if (k === 'quoted' && isNew.value) form.order_date = null
  if (k === 'ordered' && !form.order_date) form.order_date = todayStr()
  if (k === 'received' && !form.received_date) form.received_date = todayStr()
}

// 必填欄位：追交期必要的資訊；依狀態只檢查目前顯示的區塊
const LABELS = {
  project: '專案', part_name: '品名', requester: '需求人', qty: '數量', vendor: '廠商',
  due_date: '交期', reason: '交期變更原因', received_date: '到貨日', serials: '序號',
}
const showErrors = ref(false)

function isEmpty(v) {
  return v === null || v === undefined || String(v).trim() === ''
}

const missing = computed(() => {
  const keys = ['requester', 'part_name', 'vendor']
  if (!hasLines.value) keys.push('qty')
  if (form.status !== 'quoted') keys.push('due_date')
  if (form.status === 'received') keys.push('received_date')
  const list = keys.filter((k) => isEmpty(form[k]))
  if (form.status === 'received' && needSerials.value && !serialList.value.length) list.push('serials')
  if (dupSerials.value.length) list.push('serials')
  if (dueChanged.value && isEmpty(reason.value)) list.push('reason')
  return list
})

watch(missing, (m) => {
  if (!showErrors.value) return
  err.value = missingMsg(m)
})

function missingMsg(m) {
  const rest = m.filter((k) => k !== 'serials' || serialList.value.length === 0)
  const msgs = []
  if (rest.length) msgs.push('還有欄位沒填：' + rest.map((k) => LABELS[k]).join('、'))
  if (dupSerials.value.length) msgs.push('序號重複：' + dupSerials.value.join('、'))
  return msgs.join('；')
}

const bad = (k) => showErrors.value && missing.value.includes(k)

async function save() {
  if (missing.value.length) {
    showErrors.value = true
    err.value = missingMsg(missing.value)
    await nextTick()
    const first = document.querySelector('.form .invalid')
    first?.scrollIntoView({ behavior: 'smooth', block: 'center' })
    first?.querySelector('input, textarea, select')?.focus({ preventScroll: true })
    document.querySelectorAll('.form .invalid').forEach(shake)
    return
  }
  err.value = ''
  busy.value = true
  const payload = { ...form }
  for (const k of Object.keys(payload)) if (payload[k] === '') payload[k] = null
  payload.serials = serialList.value.join('\n') || null
  if (dueChanged.value) payload.due_change_reason = reason.value.trim()
  payload.quote_lines = hasLines.value
    ? filledLines.value.map((l) => {
      const line = { name: String(l.name ?? '').trim(), qty: l.qty ?? null, unit: l.unit || null, price: l.price ?? null }
      const serials = perLine.value && serialLines.value.includes(l) ? splitSerials(l.serialsText) : []
      return serials.length ? { ...line, serials } : line
    })
    : null

  // 只在資料仍是開啟時的版本才更新，避免蓋掉別人（或另一個分頁）剛存的內容
  const q = isNew.value
    ? supabase.from('items').insert(payload).select().single()
    : supabase.from('items').update(payload).eq('id', props.id).eq('updated_at', original.value.updated_at).select().maybeSingle()
  const { data, error } = await q
  if (error) { busy.value = false; err.value = '儲存失敗：' + error.message; return }
  if (!data) {
    busy.value = false
    err.value = '沒有儲存：這筆料件在你編輯期間已被修改或刪除。請先記下你改的內容，返回後重新開啟再編輯。'
    loadItems({ quiet: true })
    return
  }
  upsertItem(data)
  if (pending.value.length) {
    try {
      await uploadAttachments(data.id, pending.value.map((p) => p.file))
    } catch (e) {
      await alertBox('料件已儲存，但附檔上傳失敗：' + e.message + '\n請到詳細頁重新上傳。')
    }
  }
  busy.value = false
  saved.value = true
  toast(isNew.value ? '已新增料件' : '已儲存')
  router.replace('/item/' + data.id)
}
</script>

<template>
  <div v-if="!store.isEditor" class="card center">唯讀帳號無法編輯。</div>
  <Skeleton v-else-if="!isNew && !original" variant="detail" />
  <form v-else class="form" novalidate @submit.prevent="save">
    <div class="page-head">
      <button type="button" class="btn ghost small" @click="router.back()">← 返回</button>
      <h2>{{ isNew ? '新增料件' : '編輯料件' }}</h2>
    </div>

    <fieldset class="card">
      <legend>狀態</legend>
      <div class="status-steps">
        <button v-for="k in STATUS_KEYS" :key="k" type="button" class="step" :class="{ on: form.status === k }" @click="setStatus(k)">
          <strong>{{ STATUS[k].label }}</strong><small>{{ STATUS[k].hint }}</small>
        </button>
      </div>
    </fieldset>

    <fieldset class="card">
      <legend>料件資訊</legend>
      <div class="grid">
        <label class="span2">專案
          <select v-model="form.project">
            <option value="">（不指定）</option>
            <option v-for="p in projects" :key="p" :value="p">{{ p }}</option>
            <option :value="ADD_NEW">＋ 新增專案…</option>
          </select>
        </label>
        <label class="span2">公司報價單號<input v-model="form.our_quote_no" placeholder="給客戶的報價單號（回簽即訂單）" /></label>
        <label class="span2" :class="{ invalid: bad('requester') }">需求人 *
          <select v-model="form.requester">
            <option value="" disabled>請選擇需求人</option>
            <option v-for="r in requesters" :key="r" :value="r">{{ r }}</option>
            <option :value="ADD_NEW">＋ 新增需求人…</option>
          </select>
        </label>
        <label class="span2" :class="{ invalid: bad('part_name') }">品名 *<input v-model="form.part_name" /></label>
        <label v-if="original?.spec" class="span2">規格 / 說明（舊資料）<textarea v-model="form.spec" rows="2" /></label>
        <template v-if="!hasLines">
          <label :class="{ invalid: bad('qty') }">數量 *<input v-model.number="form.qty" type="number" min="0" step="any" inputmode="decimal" /></label>
          <label>單位
            <select v-model="form.unit">
              <option v-for="u in units" :key="u" :value="u">{{ u }}</option>
              <option :value="ADD_NEW">＋ 其他…</option>
            </select>
          </label>
        </template>
        <p v-else class="span2 muted">數量：1 set（共 {{ filledLines.length }} 項，細項見報價明細）</p>
      </div>
    </fieldset>

    <fieldset class="card">
      <legend>報價明細（單價未稅）</legend>
      <p class="muted">依報價單逐列輸入；有填明細時，數量與報價金額（含稅）自動計算。</p>
      <datalist id="line-units"><option v-for="u in LINE_UNITS" :key="u" :value="u" /></datalist>
      <div class="qlines">
        <div class="qline qline-head">
          <span>品名規格</span><span>數量</span><span>單位</span><span>單價</span><span class="num">金額</span><span />
        </div>
        <div v-for="(l, i) in form.quote_lines" :key="i" class="qline">
          <textarea v-model="l.name" rows="1" placeholder="品名規格" aria-label="品名規格" />
          <input v-model.number="l.qty" type="number" min="0" step="any" inputmode="decimal" placeholder="數量" aria-label="數量" />
          <input v-model="l.unit" list="line-units" placeholder="單位" aria-label="單位" />
          <input v-model.number="l.price" type="number" step="any" inputmode="decimal" placeholder="單價" aria-label="單價" />
          <span class="num amount">{{ fmtMoney(lineAmount(l)) }}</span>
          <button type="button" class="btn link danger" aria-label="刪除此列" @click="removeLine(i)">✕</button>
        </div>
      </div>
      <button type="button" class="btn ghost small" @click="addLine">＋ 新增一列</button>
      <dl v-if="hasLines" class="qtotals">
        <dt>數量合計</dt><dd>{{ totals.qty }}</dd>
        <dt>合計</dt><dd>{{ fmtMoney(totals.subtotal) }}</dd>
        <dt>稅金 5%</dt><dd>{{ fmtMoney(totals.tax) }}</dd>
        <dt>總計</dt><dd><strong>{{ fmtMoney(totals.total) }}</strong></dd>
      </dl>
    </fieldset>

    <fieldset class="card">
      <legend>廠商與報價</legend>
      <div class="grid">
        <label :class="{ invalid: bad('vendor') }">廠商 *
          <select v-model="form.vendor">
            <option value="" disabled>請選擇廠商</option>
            <option v-for="v in vendors" :key="v" :value="v">{{ v }}</option>
          </select>
          <small class="muted">新增廠商或改交易條件請到「<router-link to="/settings">設定</router-link>」</small>
        </label>
        <label>廠商報價單號<input v-model="form.quote_no" placeholder="LINE 報價可留空" /></label>
        <label>報價金額（含稅）<input v-model.number="form.quote_amount" type="number" min="0" step="any" inputmode="decimal" @input="amountTouched = true" />
          <small v-if="hasLines && form.quote_amount !== totals.total" class="muted">
            依明細 {{ fmtMoney(totals.total) }} <button type="button" class="btn link" @click="amountTouched = false; form.quote_amount = totals.total">套用</button>
          </small>
        </label>
        <label>報價日期<input v-model="form.quote_date" type="date" /></label>
      </div>
      <div class="section-head attach-head">
        <span>附檔（報價單等）</span>
        <div class="head-actions">
          <label class="btn ghost small">
            📷 {{ pending.length ? '再拍一頁' : '拍照' }}<input type="file" accept="image/*" capture="environment" hidden @change="addFiles" />
          </label>
          <label class="btn ghost small">
            📎 {{ pending.length ? '再加檔案' : '選擇檔案' }}<input type="file" accept="image/*,application/pdf" multiple hidden @change="addFiles" />
          </label>
        </div>
      </div>
      <p v-if="!pending.length" class="muted">{{ isNew ? '尚未選擇附檔' : '已上傳的附檔請到詳細頁查看' }}</p>
      <ul class="files">
        <li v-for="(p, i) in pending" :key="p.file.name">
          <span class="file">
            <img v-if="p.url" :src="p.url" alt="" />
            <span v-else class="file-icon">PDF</span>
            <span class="file-name">{{ p.file.name }}</span>
          </span>
          <button type="button" class="btn link danger" @click="removePending(i)">移除</button>
        </li>
      </ul>
      <p v-if="pending.length" class="muted">已選 {{ pending.length }} 個檔案，儲存時一起上傳。多頁報價單可連續拍照，或一次選取多個檔案。</p>
    </fieldset>

    <fieldset v-if="form.status !== 'quoted'" class="card">
      <legend>下單與交期</legend>
      <div class="grid">
        <label>下單（用印回傳）日<input v-model="form.order_date" type="date" /></label>
        <label :class="{ invalid: bad('due_date') }">交期 *<input v-model="form.due_date" type="date" /></label>
        <label v-if="dueChanged" class="span2 warn" :class="{ invalid: bad('reason') }">
          交期變更原因 *（原交期 {{ original.due_date }}）
          <input v-model="reason" placeholder="例：廠商材料延遲" />
        </label>
      </div>
    </fieldset>

    <fieldset v-if="form.status === 'received'" class="card">
      <legend>到貨</legend>
      <div class="grid">
        <label :class="{ invalid: bad('received_date') }">到貨日 *<input v-model="form.received_date" type="date" /></label>
        <component :is="perLine ? 'div' : 'label'" v-if="needSerials || original?.serials" class="span2 serials-field" :class="{ invalid: bad('serials') }">序號{{ needSerials ? ' *' : '' }}
          <template v-if="perLine">
            <small class="muted">依品項分開填，庫存才分得出型號</small>
            <label v-for="(l, i) in serialLines" :key="i" class="line-serials">
              <span class="line-serials-title">{{ lineTitle(l) }}<span class="muted">（{{ l.qty ?? '?' }} {{ l.unit }}）</span></span>
              <textarea v-model="l.serialsText" class="serial-input" rows="2" placeholder="一行一個，可直接貼上（逗號、句點、空白、&amp; 分隔也可以）" />
              <small v-if="lineSerialCount(l)" class="muted">
                已填 {{ lineSerialCount(l) }} 個<span v-if="l.qty && lineSerialCount(l) !== Number(l.qty)" class="warn">，數量是 {{ l.qty }}，請確認</span>
              </small>
            </label>
          </template>
          <template v-else>
            <textarea v-model="form.serials" class="serial-input" rows="3" placeholder="一行一個，可直接貼上（逗號、句點、空白、&amp; 分隔也可以）" />
            <small v-if="serialList.length" class="muted">
              已填 {{ serialList.length }} 個<span v-if="expectQty && serialList.length !== expectQty" class="warn">，數量是 {{ expectQty }}，請確認</span>
            </small>
            <small v-if="serialLines.length > 1" class="muted">
              舊資料的序號沒有分品項。<button type="button" class="btn link" @click="splitByLine">改為按品項分開填</button>
            </small>
          </template>
          <small v-if="dupSerials.length" class="warn">序號重複：{{ dupSerials.join('、') }}</small>
        </component>
      </div>
    </fieldset>

    <fieldset class="card">
      <legend>備註</legend>
      <textarea v-model="form.note" rows="3" placeholder="追問紀錄、催貨情況…" />
    </fieldset>


    <p v-if="err" class="msg error">{{ err }}</p>
    <div class="form-actions">
      <button type="button" class="btn ghost" @click="router.back()">取消</button>
      <button class="btn primary" :class="{ loading: busy }" :disabled="busy">{{ busy ? (pending.length ? '儲存並上傳中' : '儲存中') : '儲存' }}</button>
    </div>
  </form>
</template>
