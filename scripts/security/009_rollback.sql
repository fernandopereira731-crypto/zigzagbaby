-- Desfaz a 009 e volta exatamente ao estado anterior (funções, permissões, políticas
-- e restrições). Não altera nenhum dado de pedidos, produtos, custos, clientes ou caixa.
begin;

-- 1) RPCs gerenciais: restaura a definição original salva pela 009.
--    CREATE OR REPLACE mantém o dono e as permissões (GRANT) da função.
do $$
declare
  r record;
  v_count int := 0;
begin
  if to_regclass('public.zz_security_fn_backup') is null then
    raise exception 'Rollback 009: tabela de backup não encontrada. Nada a restaurar com segurança.';
  end if;
  for r in select fn_oid_sig, definition from public.zz_security_fn_backup where migration = '009' loop
    execute r.definition;
    v_count := v_count + 1;
  end loop;
  if v_count <> 5 then
    raise exception 'Rollback 009: esperava 5 definições salvas, encontrou %.', v_count;
  end if;
end $$;

-- 2) Políticas: voltam a usar is_admin(), como antes da 009.
alter policy products_admin_write          on public.products         using (is_admin()) with check (is_admin());
alter policy product_variants_admin_write  on public.product_variants using (is_admin()) with check (is_admin());
alter policy product_images_admin_write    on public.product_images   using (is_admin()) with check (is_admin());
alter policy categories_admin_write        on public.categories       using (is_admin()) with check (is_admin());
alter policy zz_coupons_admin_select on public.coupons using (is_admin());
alter policy zz_coupons_admin_insert on public.coupons with check (is_admin());
alter policy zz_coupons_admin_update on public.coupons using (is_admin()) with check (is_admin());
alter policy zz_coupons_admin_delete on public.coupons using (is_admin());
alter policy product_costs_admin_select on public.product_costs using (is_admin());
alter policy product_costs_admin_insert on public.product_costs with check (is_admin());
alter policy product_costs_admin_update on public.product_costs using (is_admin()) with check (is_admin());
alter policy product_costs_admin_delete on public.product_costs using (is_admin());
alter policy store_settings_write_admin on public.store_settings using (is_admin()) with check (is_admin());
alter policy zz_admin_profiles_select on public.admin_profiles using (is_admin());
alter policy profiles_select_own on public.profiles using ((auth.uid() = id) or is_admin());
alter policy zz_orders_delete_admin      on public.orders      using (is_admin());
alter policy zz_order_items_delete_admin on public.order_items using (is_admin());
alter policy zz_order_items_update_admin on public.order_items using (is_admin()) with check (is_admin());
alter policy zz_order_items_insert_admin on public.order_items with check (is_admin());

-- 3) Gatilhos e funções criados pela 009.
drop trigger if exists zz_guard_order_update   on public.orders;
drop trigger if exists zz_guard_order_delete   on public.orders;
drop trigger if exists zz_guard_order_items    on public.order_items;
drop trigger if exists zz_guard_cost_delete    on public.product_costs;
drop trigger if exists zz_guard_product_delete on public.products;
drop trigger if exists zz_guard_variant_delete on public.product_variants;
drop function if exists public.zz_guard_order_update();
drop function if exists public.zz_guard_order_delete();
drop function if exists public.zz_guard_order_items();
drop function if exists public.zz_guard_cost_delete();
drop function if exists public.zz_guard_catalog_delete();
drop function if exists public.staff_register_payment(uuid, text, text);
drop function if exists public.staff_search_customers(text);

-- 4) Restrições de valores.
alter table public.products         drop constraint if exists zz_products_valores_validos;
alter table public.product_variants drop constraint if exists zz_variants_preco_valido;
alter table public.coupons          drop constraint if exists zz_coupons_valores_validos;
alter table public.product_costs    drop constraint if exists zz_costs_valores_validos;
alter table public.cash_registers   drop constraint if exists zz_cash_registers_abertura_valida;
alter table public.cash_movements   drop constraint if exists zz_cash_movements_valor_valido;
alter table public.expenses         drop constraint if exists zz_expenses_valor_valido;
alter table public.cash_closings    drop constraint if exists zz_cash_closings_valores_validos;

drop function if exists public.is_manager();
drop function if exists public.zz_valor_ok(numeric);
drop function if exists public.zz_valor_assinado_ok(numeric);

-- 5) Tabelas da 009.
--    Backup: removido só se não houver registros de outras migrações.
--    Registro de pagamentos: removido só se vazio; com registros, é mantido (sem acesso
--    pelo app) para não perder quem registrou cada pagamento. A reaplicação da 009
--    reaproveita essa tabela (create if not exists) e restaura índice, política e acesso.
delete from public.zz_security_fn_backup where migration = '009';
do $$
begin
  if exists (select 1 from public.zz_security_fn_backup) then
    raise notice 'Rollback 009: zz_security_fn_backup mantida (tem registros de outras migrações).';
  else
    drop table public.zz_security_fn_backup;
  end if;

  if exists (select 1 from public.zz_order_payment_log) then
    drop policy if exists zz_order_payment_log_select on public.zz_order_payment_log;
    revoke all on public.zz_order_payment_log from public, anon, authenticated;
    raise notice 'Rollback 009: zz_order_payment_log mantida com % registro(s), sem acesso pelo app.',
      (select count(*) from public.zz_order_payment_log);
  else
    drop table public.zz_order_payment_log;
  end if;
end $$;

commit;
