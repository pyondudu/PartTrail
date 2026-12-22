// Supabase 一次最多回 1000 筆，超過會直接截斷且不報錯；這裡分頁抓到完。
// build 每次呼叫要回傳新的查詢；最後以 id 排序，換頁才不會重複或遺漏。
export const PAGE = 1000

export async function fetchAll(build) {
  const rows = new Map()
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await build().order('id', { ascending: true }).range(from, from + PAGE - 1)
    if (error) return { data: null, error }
    for (const r of data) rows.set(r.id, r)
    if (data.length < PAGE) return { data: [...rows.values()], error: null }
  }
}
