import { supabase } from './supabase'

// crypto.randomUUID 只在 https / localhost 可用；用區網 IP（http）開啟時改用 getRandomValues
function randomName() {
  if (crypto.randomUUID) return crypto.randomUUID()
  return [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, '0')).join('')
}

// 與 Storage bucket 的限制一致（supabase/hardening_migration.sql）
const MAX_MB = 20
const TYPES = {
  jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp', gif: 'image/gif',
  heic: 'image/heic', heif: 'image/heif', pdf: 'application/pdf',
}
const extOf = (f) => (f.name.split('.').pop() || 'bin').toLowerCase().replace(/[^a-z0-9]/g, '')
// 有些瀏覽器不給 HEIC 的類型，改看副檔名
const typeOf = (f) => (Object.values(TYPES).includes(f.type) ? f.type : f.type && f.type !== 'image/jpg' ? '' : TYPES[extOf(f)] ?? '')

// 不能上傳的原因；可以上傳則回傳空字串
export function fileProblem(f) {
  if (!typeOf(f)) return `「${f.name}」不是支援的照片或 PDF`
  if (f.size > MAX_MB * 1024 * 1024) return `「${f.name}」超過 ${MAX_MB}MB`
  return ''
}

// 上傳附檔到 Storage 並寫入 attachments 表；任一檔失敗即拋出錯誤
export async function uploadAttachments(itemId, files) {
  const problem = files.map(fileProblem).find(Boolean)
  if (problem) throw new Error(problem)
  for (const f of files) {
    const path = `${itemId}/${randomName()}.${extOf(f)}`
    const type = typeOf(f)
    const up = await supabase.storage.from('attachments').upload(path, f, { contentType: type })
    if (up.error) throw up.error
    const ins = await supabase.from('attachments').insert({ item_id: itemId, file_path: path, file_name: f.name, mime: type })
    if (ins.error) {
      await supabase.storage.from('attachments').remove([path]) // 不留沒有紀錄的檔案
      throw ins.error
    }
  }
}

// 手機拍照檔名常都是 image.jpg：與已有檔名重複時依序改名為 image-2.jpg、image-3.jpg…，方便分辨頁序
export function renameDuplicates(files, existingNames = []) {
  const used = new Set(existingNames)
  return files.map((f) => {
    let name = f.name
    if (used.has(name)) {
      const dot = name.lastIndexOf('.')
      const base = dot > 0 ? name.slice(0, dot) : name
      const ext = dot > 0 ? name.slice(dot) : ''
      let n = 2
      while (used.has(`${base}-${n}${ext}`)) n++
      name = `${base}-${n}${ext}`
      f = new File([f], name, { type: f.type, lastModified: f.lastModified })
    }
    used.add(name)
    return f
  })
}
