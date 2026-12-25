-- Desfaz a 009. Não mexe em dados nem nas migrações anteriores.
begin;

do $$
declare r record;
begin
  for r in select definition from public.zz_security_fn_backup where migration = '009' loop
    execute r.definition;
  end loop;
end $$;
delete from public.zz_security_fn_backup where migration = '009';

drop trigger if exists zz_guard_order_update on public.orders;
drop trigger if exists zz_guard_order_delete on public.orders;
drop function if exists public.zz_guard_order_update();
drop function if exists public.zz_guard_order_delete();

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
alter policy zz_orders_delete_admin      on public.orders      using (is_admin());
alter policy zz_order_items_delete_admin on public.order_items using (is_admin());
alter policy zz_order_items_update_admin on public.order_items using (is_admin()) with check (is_admin());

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

commit;
