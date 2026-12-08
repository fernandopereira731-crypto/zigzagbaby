-- =============================================================================
-- Zig Zag Baby - Reversão das migrações 002 e 003
-- -----------------------------------------------------------------------------
-- Restaura funções, permissões e políticas exatamente como estavam antes,
-- a partir do backup gravado em zz_backup.security_hardening pela 002/003.
-- NÃO apaga pedidos nem dados. As colunas novas (orders.idempotency_key,
-- orders.claim_code_hash, store_settings.*_fee/pix_discount_rate) são
-- mantidas: o código antigo as ignora. Para removê-las, veja o final.
--
-- Depois do rollback, volte o frontend para o commit de restauração
-- (o frontend novo chama validate_coupon / p_idempotency_key, que deixam de
-- existir).
-- =============================================================================

begin;

do $$
begin
  if not exists (select 1 from zz_backup.security_hardening where kind = 'function') then
    raise exception 'Backup não encontrado: a 002 não foi aplicada (nada a reverter).';
  end if;
end $$;

-- 1. Políticas novas
drop policy if exists coupons_select_admin on public.coupons;
drop policy if exists orders_insert_admin on public.orders;
drop policy if exists order_items_insert_admin on public.order_items;
drop policy if exists admin_profiles_update_self_active on public.admin_profiles;
drop policy if exists admin_profiles_update_owner on public.admin_profiles;
drop policy if exists admin_profiles_select_owner on public.admin_profiles;

-- 2. Trigger de funcionários
drop trigger if exists zz_guard_admin_profile_update on public.admin_profiles;
drop function if exists public.zz_guard_admin_profile_update();

-- 3. Funções novas
drop function if exists public.claim_guest_order(text, text);
drop function if exists public.validate_coupon(text, numeric);
drop function if exists public.zz_eval_coupon(text, numeric);
drop function if exists public.zz_pricing_settings();
drop function if exists public.zz_new_claim_code();
drop function if exists public.zz_claim_hash(text);
drop function if exists public.create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text, uuid);
drop table if exists public.zz_order_claim_attempts;
-- is_owner() é mantida apenas se ainda houver política que dependa dela
-- (não há após este rollback), então é removida:
drop function if exists public.is_owner();

-- 4. Restaura funções originais, permissões e políticas (ordem do backup)
do $$
declare r record;
begin
  for r in select ddl from zz_backup.security_hardening where kind = 'function' order by id loop
    execute r.ddl;
  end loop;

  for r in select name from zz_backup.security_hardening where kind = 'function' order by id loop
    execute format('revoke all on function %s from public, anon, authenticated', r.name);
  end loop;
  for r in select ddl from zz_backup.security_hardening where kind = 'grant' order by id loop
    execute r.ddl;
  end loop;

  for r in select ddl from zz_backup.security_hardening where kind = 'policy' order by id loop
    execute r.ddl;
  end loop;
end $$;

-- 5. Índice de telefone e função (o código antigo não usa)
drop index if exists public.orders_pending_phone_idx;
drop function if exists public.zz_normalize_phone(text);

-- 6. Limpa o backup (permite reaplicar a 002 no futuro)
drop table zz_backup.security_hardening;
drop schema if exists zz_backup;

commit;

-- -----------------------------------------------------------------------------
-- OPCIONAL (perde as chaves de idempotência / códigos de vinculação gravados):
-- drop index if exists public.orders_idempotency_key_uidx;
-- alter table public.orders drop column if exists idempotency_key;
-- alter table public.orders drop column if exists claim_code_hash;
-- alter table public.store_settings drop column if exists pix_discount_rate;
-- alter table public.store_settings drop column if exists gift_wrap_fee;
-- alter table public.store_settings drop column if exists scheduled_delivery_fee;
-- -----------------------------------------------------------------------------
