-- PartTrail 資料庫結構
-- 在 Supabase Dashboard → SQL Editor 貼上整份執行即可（可重複執行）。

-- ─────────────────────────────────────────────
-- 使用者角色
-- ─────────────────────────────────────────────
create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  email        text,
  display_name text,
  role         text not null default 'viewer' check (role in ('editor', 'viewer')),
  created_at   timestamptz not null default now()
);

-- 新使用者建立時自動產生 profile（預設 viewer）
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, display_name)
  values (new.id, new.email, split_part(new.email, '@', 1))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- 目前登入者角色（security definer 避免 RLS 遞迴）
create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid()
$$;

-- ─────────────────────────────────────────────
-- 料件
-- status: quoted 已報價 / ordered 已下單（已用印回傳、交期已確認）/ received 已收貨
-- ─────────────────────────────────────────────
create table if not exists public.items (
  id                 uuid primary key default gen_random_uuid(),
  project            text,
  part_name          text not null,
  spec               text,
  qty                numeric,
  unit               text default 'pcs',
  vendor             text not null,
  vendor_contact     text,
  requester          text,
  quote_no           text,
  quote_amount       numeric,
  quote_date         date,
  status             text not null default 'quoted' check (status in ('quoted', 'ordered', 'received')),
  order_date         date,
  due_date           date,
  received_date      date,
  note               text,
  due_change_reason  text,  -- 僅供 trigger 傳遞交期變更原因，寫入後自動清空
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

create index if not exists items_status_due_idx on public.items (status, due_date);

-- 後加欄位（舊資料庫重跑本檔時補上）；專案必填由前端檢查
alter table public.items add column if not exists project text;

create table if not exists public.due_date_history (
  id          bigint generated always as identity primary key,
  item_id     uuid not null references public.items(id) on delete cascade,
  old_due     date,
  new_due     date,
  reason      text,
  changed_at  timestamptz not null default now(),
  changed_by  uuid references auth.users(id)
);
create index if not exists due_date_history_item_idx on public.due_date_history (item_id);

create table if not exists public.status_log (
  id           bigint generated always as identity primary key,
  item_id      uuid not null references public.items(id) on delete cascade,
  from_status  text,
  to_status    text not null,
  changed_at   timestamptz not null default now()
);
create index if not exists status_log_item_idx on public.status_log (item_id);

create table if not exists public.attachments (
  id           uuid primary key default gen_random_uuid(),
  item_id      uuid not null references public.items(id) on delete cascade,
  file_path    text not null,
  file_name    text not null,
  mime         text,
  uploaded_at  timestamptz not null default now()
);
create index if not exists attachments_item_idx on public.attachments (item_id);

-- 廠商清單（新增料件時的下拉選單；items.vendor 存名稱）
create table if not exists public.vendors (
  id          uuid primary key default gen_random_uuid(),
  name        text not null unique,
  created_at  timestamptz not null default now()
);

-- 需求人清單（新增料件時的下拉選單；items.requester 存名稱）
create table if not exists public.requesters (
  id          uuid primary key default gen_random_uuid(),
  name        text not null unique,
  created_at  timestamptz not null default now()
);

-- 發票（應付帳款）：收貨後依廠商發票登打，一張發票可對應多筆料件
create table if not exists public.invoices (
  id            uuid primary key default gen_random_uuid(),
  vendor        text not null,
  quote_no      text,
  invoice_date  date not null,
  invoice_no    text not null,
  amount        numeric not null,  -- 含稅，以發票為準
  items_text    text,              -- 寫進試算表「品項」欄的文字
  pr_no         text,              -- 請購單號
  payment_terms text,              -- 交易條件，例：Net 90days
  pay_method    text,              -- 付款方式，接在預計付款日後（例：匯款）
  pay_due_date  date,              -- 預計付款日
  sheet_row     int,               -- 未使用（保留）
  exported_at   timestamptz,       -- 已貼到試算表的時間
  created_at    timestamptz not null default now()
);

-- 後加欄位：只新增可為空的欄位，既有資料不受影響
-- 報價明細：jsonb 陣列，每列 { name 品名規格, qty, unit, price 未稅單價 }
alter table public.items   add column if not exists quote_lines jsonb;
alter table public.items   add column if not exists invoice_id uuid references public.invoices(id) on delete set null;
alter table public.vendors add column if not exists payment_terms text;
-- 公司報價單號（給客戶的報價單號，≠ 廠商的 quote_no）
alter table public.items   add column if not exists our_quote_no text;
-- 貨件序號：一行一個；vendors.need_serials 為 true 的廠商收貨時必填
alter table public.items   add column if not exists serials text;
alter table public.vendors add column if not exists need_serials boolean not null default false;
create index if not exists items_invoice_idx on public.items (invoice_id);

-- ─────────────────────────────────────────────
-- Triggers：交期歷史、狀態紀錄、updated_at
-- ─────────────────────────────────────────────
-- 交期變更：前端在 update 時一併送出 due_change_reason，由 BEFORE trigger 寫入歷史後清空。
-- 新增時 due_date_history 的 FK 需要 items 已存在，故 INSERT 的紀錄放在 AFTER trigger。
create or replace function public.items_before_write()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    new.updated_at := now();
    if new.due_date is distinct from old.due_date then
      insert into due_date_history (item_id, old_due, new_due, reason, changed_by)
      values (new.id, old.due_date, new.due_date,
              coalesce(new.due_change_reason, case when old.due_date is null then '初次確認交期' end),
              auth.uid());
    end if;
    new.due_change_reason := null;
  end if;
  return new;
end $$;

create or replace function public.items_after_write()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into status_log (item_id, from_status, to_status) values (new.id, null, new.status);
    if new.due_date is not null then
      insert into due_date_history (item_id, old_due, new_due, reason, changed_by)
      values (new.id, null, new.due_date, coalesce(new.due_change_reason, '初次確認交期'), auth.uid());
      update items set due_change_reason = null where id = new.id and due_change_reason is not null;
    end if;
  elsif new.status is distinct from old.status then
    insert into status_log (item_id, from_status, to_status) values (new.id, old.status, new.status);
  end if;
  return null;
end $$;

drop trigger if exists items_before_write on public.items;
create trigger items_before_write before insert or update on public.items
  for each row execute function public.items_before_write();

drop trigger if exists items_after_write on public.items;
create trigger items_after_write after insert or update on public.items
  for each row execute function public.items_after_write();

-- ─────────────────────────────────────────────
-- RLS：editor 可讀寫；viewer 唯讀；未登入不可存取。交期與狀態歷程只由 trigger 寫入
-- ─────────────────────────────────────────────
alter table public.profiles         enable row level security;
alter table public.items            enable row level security;
alter table public.due_date_history enable row level security;
alter table public.status_log       enable row level security;
alter table public.attachments      enable row level security;
alter table public.vendors          enable row level security;
alter table public.requesters       enable row level security;
alter table public.invoices         enable row level security;

drop policy if exists "profiles self read" on public.profiles;
create policy "profiles self read" on public.profiles
  for select to authenticated using (id = (select auth.uid()) or (select public.my_role()) = 'editor');

do $$
declare t text;
begin
  foreach t in array array['items', 'due_date_history', 'status_log', 'attachments', 'vendors', 'requesters', 'invoices'] loop
    execute format('drop policy if exists "read for members" on public.%I', t);
    execute format('create policy "read for members" on public.%I for select to authenticated using ((select public.my_role()) in (''editor'', ''viewer''))', t);
    execute format('drop policy if exists "write for editors" on public.%I', t);
    if t not in ('due_date_history', 'status_log') then
      execute format('create policy "write for editors" on public.%I for all to authenticated using ((select public.my_role()) = ''editor'') with check ((select public.my_role()) = ''editor'')', t);
    end if;
  end loop;
end $$;

-- ─────────────────────────────────────────────
-- Storage：私有 bucket「attachments」
-- ─────────────────────────────────────────────
-- 單檔上限 20MB，只收照片與 PDF（同 web/src/lib/attachments.js）
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('attachments', 'attachments', false, 20971520,
        array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/heic', 'image/heif', 'application/pdf'])
on conflict (id) do update set file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "attachments read for members" on storage.objects;
create policy "attachments read for members" on storage.objects
  for select to authenticated using (bucket_id = 'attachments' and (select public.my_role()) in ('editor', 'viewer'));
drop policy if exists "attachments write for editors" on storage.objects;
create policy "attachments write for editors" on storage.objects
  for insert to authenticated with check (bucket_id = 'attachments' and (select public.my_role()) = 'editor');
drop policy if exists "attachments delete for editors" on storage.objects;
create policy "attachments delete for editors" on storage.objects
  for delete to authenticated using (bucket_id = 'attachments' and (select public.my_role()) = 'editor');

-- ─────────────────────────────────────────────
-- Realtime：items 異動即時推播
-- ─────────────────────────────────────────────
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'items'
  ) then
    alter publication supabase_realtime add table public.items;
  end if;
end $$;

-- ─────────────────────────────────────────────
-- 序號庫存（items.serials 由 trigger 同步；同 inventory_migration.sql）
-- ─────────────────────────────────────────────
create table if not exists public.serial_units (
  id              uuid primary key default gen_random_uuid(),
  item_id         uuid not null references public.items(id) on delete cascade,
  serial          text not null,
  status          text not null default 'in_stock' check (status in ('in_stock', 'borrowed', 'issued')),
  issued_to       text,   -- 領用人
  issued_project  text,   -- 領用專案
  issued_date     date,   -- 領用日
  note            text,   -- 備註（退回入庫時保留）
  model           text,   -- 型號（報價明細品名第一行；舊資料為 null）
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (item_id, serial)
);
create index if not exists serial_units_status_idx on public.serial_units (status);

create or replace function public.serial_units_touch()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists serial_units_touch on public.serial_units;
create trigger serial_units_touch before update on public.serial_units
  for each row execute function public.serial_units_touch();

-- items.serials（一行一個）或報價明細列的 serials → serial_units（同 serial_model_migration.sql）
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

-- 有已領用序號的料件不能刪除（否則領用紀錄會跟著消失）
create or replace function public.items_block_issued_delete()
returns trigger language plpgsql security definer set search_path = public as $$
declare blocked text;
begin
  select string_agg(serial, '、') into blocked
  from serial_units where item_id = old.id and status = 'issued';
  if blocked is not null then
    raise exception '序號已領用，不能刪除料件：%（請先在庫存頁退回入庫）', blocked;
  end if;
  return old;
end $$;

drop trigger if exists items_block_issued_delete on public.items;
create trigger items_block_issued_delete before delete on public.items
  for each row execute function public.items_block_issued_delete();

-- 既有料件的序號全部轉為在庫
insert into public.serial_units (item_id, serial)
select distinct i.id, btrim(x)
from public.items i, unnest(string_to_array(i.serials, E'\n')) x
where i.serials is not null and btrim(x) <> ''
on conflict (item_id, serial) do nothing;

-- RLS：與其他資料表相同（editor 讀寫、viewer 唯讀）
alter table public.serial_units enable row level security;
drop policy if exists "read for members" on public.serial_units;
create policy "read for members" on public.serial_units
  for select to authenticated using ((select public.my_role()) in ('editor', 'viewer'));
drop policy if exists "write for editors" on public.serial_units;
create policy "write for editors" on public.serial_units
  for all to authenticated using ((select public.my_role()) = 'editor') with check ((select public.my_role()) = 'editor');

-- ─────────────────────────────────────────────
-- 建立帳號後，把自己設為 editor（把 email 換成你的）：
--   update public.profiles set role = 'editor' where email = 'you@example.com';
-- ─────────────────────────────────────────────
