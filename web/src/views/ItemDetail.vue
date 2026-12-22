<script setup>
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { supabase } from '../lib/supabase'
import { store, getItem, upsertItem, dropItem } from '../lib/store'
import { uploadAttachments, renameDuplicates } from '../lib/attachments'
import QuoteLines from '../components/QuoteLines.vue'
import Skeleton from '../components/Skeleton.vue'
import { toast } from '../lib/toast'
import { confirmBox, promptBox } from '../lib/dialog'
import { STATUS, urgency, daysText, fmtDate, fmtDateTime, fmtMoney, progressText, todayStr } from '../lib/util'

const props = defineProps({ id: String })
const router = useRouter()
const route = useRoute()
// 從報價查詢點進來：返回鈕回報價查詢（保留搜尋與捲動位置）
// 從報價查詢／成本分析點進來時，返回鈕回到原頁（保留搜尋、篩選與捲動位置）
const BACK = { quotes: { path: '/quotes', label: '← 報價查詢' }, cost: { path: '/cost', label: '← 成本分析' }, inventory: { path: '/inventory', label: '← 庫存' } }
const backTo = computed(() => BACK[route.query.from] ?? null)
function goBack() {
  const { path } = backTo.value
  if (String(window.history.state?.back ?? '').startsWith(path)) router.back()
  else router.push(path)
}
const item = computed(() => getItem(props.id))

const history = ref([])
const statusLog = ref([])
const files = ref([])
const invoice = ref(null)
const uploading = ref(false)

// 點照片在原頁面放大預覽；點背景、✕ 或按 Esc 關閉
const preview = ref(null)
function openPreview(f, ev) {
  if (!f.mime?.startsWith('image/')) return // 其他檔案照舊開新分頁
  ev.preventDefault()
  preview.value = f
}
function onKey(ev) {
  if (ev.key === 'Escape') preview.value = null
}
window.addEventListener('keydown', onKey)
onBeforeUnmount(() => window.removeEventListener('keydown', onKey))

async function loadRelated() {
  const invoiceId = item.value?.invoice_id
  const [h, s, a, inv] = await Promise.all([
    supabase.from('due_date_history').select('*').eq('item_id', props.id).order('changed_at', { ascending: true }),
    supabase.from('status_log').select('*').eq('item_id', props.id).order('changed_at', { ascending: true }),
    supabase.from('attachments').select('*').eq('item_id', props.id).order('uploaded_at', { ascending: true }),
    invoiceId ? supabase.from('invoices').select('*').eq('id', invoiceId).maybeSingle() : { data: null },
  ])
  invoice.value = inv.data
  history.value = h.data ?? []
  statusLog.value = s.data ?? []
  const paths = (a.data ?? []).map((f) => f.file_path)
  const signed = paths.length ? (await supabase.storage.from('attachments').createSignedUrls(paths, 3600)).data ?? [] : []
  files.value = (a.data ?? []).map((f, i) => ({ ...f, url: signed[i]?.signedUrl }))
}

// item 透過 realtime 更新時（例如別處改了交期），一併重新載入歷史
watch(() => [props.id, item.value?.updated_at], loadRelated, { immediate: true })

async function copyProgress() {
  const text = progressText(item.value)
  try {
    await navigator.clipboard.writeText(text)
    toast('已複製進度文字')
  } catch {
    await promptBox('無法自動複製，請手動複製：', { value: text })
  }
}

// 序號依品項分開填的料件：詳情頁依品項分組顯示
const serialGroups = computed(() =>
  (item.value?.quote_lines ?? []).filter((l) => l.serials?.length)
    .map((l) => ({ name: String(l.name ?? '').trim().split('\n')[0], serials: l.serials })))

async function markReceived() {
  // 需序號的廠商：帶到編輯表單填序號（表單會切成已收貨、到貨日今天）
  const { data: v, error: vErr } = await supabase.from('vendors').select('need_serials').eq('name', item.value.vendor).maybeSingle()
  if (vErr) return toast('讀取廠商設定失敗：' + vErr.message, 'error')
  if (v?.need_serials) {
    toast('此廠商需填序號，請填好後儲存')
    return router.push({ path: `/item/${props.id}/edit`, query: { receive: '1' } })
  }
  if (!(await confirmBox('標記為已收貨（到貨日：今天）？', { ok: '已收貨' }))) return
  const { data, error } = await supabase.from('items').update({ status: 'received', received_date: todayStr() }).eq('id', props.id).select().single()
  if (error) return toast('標記收貨失敗：' + error.message, 'error')
  upsertItem(data)
  toast('已標記收貨')
}

async function upload(e) {
  const list = renameDuplicates([...e.target.files], files.value.map((f) => f.file_name))
  e.target.value = ''
  if (!list.length) return
  uploading.value = true
  try {
    await uploadAttachments(props.id, list)
    toast('上傳完成')
    await loadRelated()
  } catch (err) {
    toast('上傳失敗：' + err.message, 'error')
  } finally {
    uploading.value = false
  }
}

async function removeFile(f) {
  if (!(await confirmBox(`刪除附檔「${f.file_name}」？`, { ok: '刪除', danger: true }))) return
  const { error: se } = await supabase.storage.from('attachments').remove([f.file_path])
  const { error: de } = se ? {} : await supabase.from('attachments').delete().eq('id', f.id)
  const error = se || de
  if (error) toast('刪除附檔失敗：' + error.message, 'error')
  else toast('已刪除附檔')
  await loadRelated()
}

async function removeItem() {
  if (!(await confirmBox(`確定刪除「${item.value.part_name}」？\n此動作無法復原。`, { ok: '刪除', danger: true }))) return
  // 先刪料件再刪檔案：料件刪不掉時（例如序號已領用）附檔不會遺失
  const { id } = props
  const { data: att, error: ae } = await supabase.from('attachments').select('file_path').eq('item_id', id)
  if (ae) return toast('刪除失敗：' + ae.message, 'error')
  const { error } = await supabase.from('items').delete().eq('id', id)
  if (error) return toast('刪除失敗：' + error.message, 'error')
  const paths = att.map((f) => f.file_path)
  const { error: se } = paths.length ? await supabase.storage.from('attachments').remove(paths) : {}
  dropItem(id)
  if (se) toast('料件已刪除，但附檔清除失敗：' + se.message, 'error')
  else toast('已刪除料件')
  router.replace('/')
}
</script>

<template>
  <Skeleton v-if="!item && store.loading" variant="detail" />
  <div v-else-if="!item" class="card center">
    找不到這筆料件（可能已刪除）。<router-link to="/">回收貨總表</router-link>
  </div>
  <div v-else class="detail">
    <div class="page-head">
      <button v-if="backTo" class="btn ghost small" @click="goBack">{{ backTo.label }}</button>
      <router-link v-else to="/" class="btn ghost small">← 收貨總表</router-link>
      <div class="head-actions">
        <button class="btn ghost small" @click="copyProgress">📋 複製進度</button>
        <template v-if="store.isEditor">
          <button v-if="item.status === 'ordered'" class="btn ghost small" @click="markReceived">✓ 已收貨</button>
          <router-link :to="`/item/${item.id}/edit`" class="btn primary small">編輯</router-link>
        </template>
      </div>
    </div>

    <section class="card hero" :class="'u-' + urgency(item)">
      <div class="hero-top">
        <span class="pill" :class="item.status">{{ STATUS[item.status].label }}</span>
        <span class="days">{{ daysText(item) }}</span>
      </div>
      <h2>{{ item.part_name }}</h2>
      <p v-if="item.qty" class="muted">{{ item.qty }} {{ item.unit }}</p>
      <p v-if="item.status !== 'quoted'" class="big-due">交期 {{ fmtDate(item.due_date) }}</p>
    </section>

    <section class="card">
      <dl class="kv">
        <dt>專案</dt><dd>{{ item.project || '—' }}</dd>
        <dt>公司報價單號</dt><dd>{{ item.our_quote_no || '—' }}</dd>
        <dt>廠商</dt><dd>{{ item.vendor }}</dd>
        <dt>需求人</dt><dd>{{ item.requester || '—' }}</dd>
        <template v-if="item.spec"><dt>規格</dt><dd class="pre">{{ item.spec }}</dd></template>
        <dt>廠商報價單號</dt><dd>{{ item.quote_no || '—' }}</dd>
        <dt>報價金額（含稅）</dt><dd>{{ fmtMoney(item.quote_amount) }}</dd>
        <dt>報價日</dt><dd>{{ fmtDate(item.quote_date) }}</dd>
        <dt>下單日</dt><dd>{{ fmtDate(item.order_date) }}</dd>
        <dt>到貨日</dt><dd>{{ fmtDate(item.received_date) }}</dd>
        <template v-if="item.serials">
          <dt>序號（{{ item.serials.split('\n').filter(Boolean).length }} 個）</dt>
          <dd v-if="serialGroups.length">
            <div v-for="(g, i) in serialGroups" :key="i" class="serial-group">
              <strong>{{ g.name }}（{{ g.serials.length }}）</strong>
              <div class="pre">{{ g.serials.join('\n') }}</div>
            </div>
          </dd>
          <dd v-else class="pre">{{ item.serials }}</dd>
        </template>
        <dt>備註</dt><dd class="pre">{{ item.note || '—' }}</dd>
      </dl>
    </section>

    <section v-if="item.quote_lines?.length" class="card">
      <h3>報價明細（單價未稅）</h3>
      <QuoteLines :lines="item.quote_lines" />
    </section>

    <section v-if="invoice" class="card">
      <div class="section-head">
        <h3>發票</h3>
        <router-link to="/payables" class="btn ghost small">應付帳款</router-link>
      </div>
      <dl class="kv">
        <dt>發票號碼</dt><dd>{{ invoice.invoice_no }}</dd>
        <dt>發票日期</dt><dd>{{ fmtDate(invoice.invoice_date) }}</dd>
        <dt>金額（含稅）</dt><dd>{{ fmtMoney(invoice.amount) }}</dd>
        <dt>請購單號</dt><dd>{{ invoice.pr_no || '—' }}</dd>
        <dt>交易條件</dt><dd>{{ invoice.payment_terms || '—' }}</dd>
        <dt>預計付款日</dt><dd>{{ fmtDate(invoice.pay_due_date) }}</dd>
        <dt>試算表</dt><dd><span :class="invoice.exported_at ? 'pasted' : 'warn'">{{ invoice.exported_at ? '已貼上' : '未貼上' }}</span></dd>
      </dl>
    </section>

    <section class="card">
      <div class="section-head">
        <h3>附檔</h3>
        <div v-if="store.isEditor" class="head-actions">
          <label class="btn ghost small">
            📷 拍照<input type="file" accept="image/*" capture="environment" hidden @change="upload" />
          </label>
          <label class="btn ghost small">
            📎 上傳<input type="file" accept="image/*,application/pdf" multiple hidden @change="upload" />
          </label>
        </div>
      </div>
      <p v-if="uploading" class="muted">上傳中…</p>
      <p v-if="!files.length" class="muted">尚無附檔</p>
      <ul class="files">
        <li v-for="f in files" :key="f.id">
          <a :href="f.url" target="_blank" rel="noopener" class="file" @click="openPreview(f, $event)">
            <img v-if="f.mime?.startsWith('image/')" :src="f.url" alt="" />
            <span v-else class="file-icon">PDF</span>
            <span class="file-name">{{ f.file_name }}</span>
          </a>
          <button v-if="store.isEditor" class="btn link danger" @click="removeFile(f)">刪除</button>
        </li>
      </ul>
    </section>

    <section class="card">
      <h3>交期變更紀錄</h3>
      <p v-if="!history.length" class="muted">尚無紀錄</p>
      <ol class="timeline">
        <li v-for="h in history" :key="h.id">
          <div class="tl-main">
            <template v-if="h.old_due"><s>{{ fmtDate(h.old_due) }}</s> → </template>
            <strong>{{ fmtDate(h.new_due) }}</strong>
          </div>
          <div class="tl-sub">{{ h.reason || '—' }} · {{ fmtDateTime(h.changed_at) }}</div>
        </li>
      </ol>
    </section>

    <section class="card">
      <h3>狀態歷程</h3>
      <ol class="timeline">
        <li v-for="s in statusLog" :key="s.id">
          <div class="tl-main">{{ STATUS[s.to_status]?.label }}</div>
          <div class="tl-sub">{{ fmtDateTime(s.changed_at) }}</div>
        </li>
      </ol>
    </section>

    <div v-if="store.isEditor" class="danger-zone">
      <button class="btn link danger" @click="removeItem">刪除此料件</button>
    </div>

    <div v-if="preview" class="lightbox" @click.self="preview = null">
      <button class="lightbox-close" aria-label="關閉" @click="preview = null">✕</button>
      <img :src="preview.url" :alt="preview.file_name" />
      <p class="lightbox-name">{{ preview.file_name }}</p>
    </div>
  </div>
</template>
