-- 權限強化：只調整 policy、trigger 與附檔 bucket 設定，不修改、不刪除任何既有資料。
-- 已在用的資料庫在 SQL Editor 執行這一份即可（可重複執行）；需先執行過 inventory_migration.sql。
-- 與網頁部署沒有先後順序的限制。

begin;

-- 1. 讀寫權限不變（editor 讀寫、viewer 唯讀），但：
--    ・限定已登入者（to authenticated）；用 (select my_role()) 讓每次查詢只查一次角色，不必每列重查
--    ・交期與狀態歷程只能由 trigger 寫入，編輯者也不能改寫或刪除
drop policy if exists "profiles self read" on public.profiles;
create policy "profiles self read" on public.profiles
  for select to authenticated using (id = (select auth.uid()) or (select public.my_role()) = 'editor');

do $$
declare t text;
begin
  foreach t in array array['items', 'due_date_history', 'status_log', 'attachments', 'vendors', 'requesters', 'invoices', 'serial_units'] loop
    execute format('drop policy if exists "read for members" on public.%I', t);
    execute format('create policy "read for members" on public.%I for select to authenticated using ((select public.my_role()) in (''editor'', ''viewer''))', t);
    execute format('drop policy if exists "write for editors" on public.%I', t);
    if t not in ('due_date_history', 'status_log') then
      execute format('create policy "write for editors" on public.%I for all to authenticated using ((select public.my_role()) = ''editor'') with check ((select public.my_role()) = ''editor'')', t);
    end if;
  end loop;
end $$;

-- 2. 有已領用序號的料件不能刪除（否則領用紀錄會跟著消失）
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

-- 3. 附檔：單檔上限 20MB，只收照片與 PDF（同 web/src/lib/attachments.js）
update storage.buckets
set file_size_limit = 20971520,
    allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/heic', 'image/heif', 'application/pdf']
where id = 'attachments';

drop policy if exists "attachments read for members" on storage.objects;
create policy "attachments read for members" on storage.objects
  for select to authenticated using (bucket_id = 'attachments' and (select public.my_role()) in ('editor', 'viewer'));
drop policy if exists "attachments write for editors" on storage.objects;
create policy "attachments write for editors" on storage.objects
  for insert to authenticated with check (bucket_id = 'attachments' and (select public.my_role()) = 'editor');
drop policy if exists "attachments delete for editors" on storage.objects;
create policy "attachments delete for editors" on storage.objects
  for delete to authenticated using (bucket_id = 'attachments' and (select public.my_role()) = 'editor');

commit;
