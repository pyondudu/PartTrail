-- 庫存新增狀態 borrowed＝在庫（借用）：同事借走、仍算在庫，借用人寫在備註。
-- 只放寬 serial_units.status 的允許值，不修改、不刪除既有資料；在 SQL Editor 執行這一份即可（可重複執行）。

alter table public.serial_units
  drop constraint if exists serial_units_status_check,
  add constraint serial_units_status_check
    check (status in ('in_stock', 'borrowed', 'issued'));
