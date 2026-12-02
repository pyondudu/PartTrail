-- 序號依報價明細列分開填：每個明細列可帶 serials（jsonb 文字陣列），庫存記下序號屬於哪個型號（明細品名第一行）。
-- 有任何明細列帶 serials 時，以各列的序號為準；否則照舊用 items.serials（型號為 null，庫存頁改用明細第一列／品名）。
-- 只新增 serial_units.model 欄位並改寫同步 trigger，不修改、不刪除既有資料；在 SQL Editor 執行這一份即可（可重複執行）。

alter table public.serial_units add column if not exists model text;

create or replace function public.items_sync_serials()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  s text[];
  m text[];
  blocked text;
begin
  if exists (
    select 1 from jsonb_array_elements(coalesce(new.quote_lines, '[]'::jsonb)) l
    where jsonb_typeof(l->'serials') = 'array' and jsonb_array_length(l->'serials') > 0
  ) then
    -- 同一序號出現在多列時取第一列
    select coalesce(array_agg(t.serial order by t.ord), '{}'), coalesce(array_agg(t.model order by t.ord), '{}')
    into s, m
    from (
      select distinct on (btrim(x.v)) btrim(x.v) as serial,
             nullif(split_part(btrim(coalesce(l.v->>'name', '')), E'\n', 1), '') as model,
             l.i * 100000 + x.j as ord
      from jsonb_array_elements(new.quote_lines) with ordinality l(v, i),
           jsonb_array_elements_text(case when jsonb_typeof(l.v->'serials') = 'array' then l.v->'serials' else '[]'::jsonb end)
             with ordinality x(v, j)
      where btrim(x.v) <> ''
      order by btrim(x.v), l.i, x.j
    ) t;
  else
    select coalesce(array_agg(distinct btrim(x)), '{}') into s
    from unnest(string_to_array(coalesce(new.serials, ''), E'\n')) x
    where btrim(x) <> '';
    m := array_fill(null::text, array[cardinality(s)]);
  end if;

  select string_agg(serial, '、') into blocked
  from serial_units where item_id = new.id and status = 'issued' and not (serial = any(s));
  if blocked is not null then
    raise exception '序號已領用，不能從料件移除：%（請先在庫存頁退回入庫）', blocked;
  end if;

  delete from serial_units where item_id = new.id and not (serial = any(s));
  -- 已存在的序號只更新型號，保留在庫／領用狀態
  insert into serial_units (item_id, serial, model)
  select new.id, u.serial, u.model from unnest(s, m) as u(serial, model)
  on conflict (item_id, serial) do update set model = excluded.model
    where serial_units.model is distinct from excluded.model;
  return null;
end $$;

drop trigger if exists items_sync_serials on public.items;
create trigger items_sync_serials after insert or update of serials, quote_lines on public.items
  for each row execute function public.items_sync_serials();
