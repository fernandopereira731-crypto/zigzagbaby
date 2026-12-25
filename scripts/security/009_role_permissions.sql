-- 009: permissões por papel + limites de valores em produtos, cupons, custos e caixa.
-- Não altera 002, 003, 007 nem 008. Rollback: 009_rollback.sql
--
-- Papéis:
--   owner  -> tudo (usuários, configurações, custos, relatórios, exclusão de pedidos não pagos)
--   admin  -> catálogo, cupons, clientes, pedidos (sem custos, relatórios, configurações, usuários)
--   staff  -> leitura operacional e mudança de status de pedido, sem dados financeiros
-- Chamadas com service role (webhook, rotas de servidor) não são afetadas: auth.uid() é nulo.

begin;

-- ---------------------------------------------------------------
-- 1) Conferência prévia: aborta se houver dado fora dos limites
-- ---------------------------------------------------------------
create or replace function public.zz_valor_ok(v numeric)
returns boolean language sql immutable as $$
  select v is null or (v <> 'NaN'::numeric and v between 0 and 99999999.99)
$$;

create or replace function public.zz_valor_assinado_ok(v numeric)
returns boolean language sql immutable as $$
  select v is null or (v <> 'NaN'::numeric and v between -99999999.99 and 99999999.99)
$$;

do $$
declare v_bad int;
begin
  select count(*) into v_bad from public.products
   where not (zz_valor_ok(price) and zz_valor_ok(compare_at_price) and zz_valor_ok(pix_price)
              and zz_valor_ok(promo_price) and zz_valor_ok(weight_kg));
  if v_bad > 0 then raise exception '009: % produto(s) com valor inválido.', v_bad; end if;

  select count(*) into v_bad from public.product_variants where not zz_valor_ok(price_override);
  if v_bad > 0 then raise exception '009: % variação(ões) com preço inválido.', v_bad; end if;

  select count(*) into v_bad from public.coupons
   where not (zz_valor_ok(discount_value) and zz_valor_ok(min_order)
              and zz_valor_ok(max_uses) and zz_valor_ok(used_count)
              and (discount_type <> 'percent' or discount_value <= 100));
  if v_bad > 0 then raise exception '009: % cupom(ns) com valor inválido.', v_bad; end if;

  select count(*) into v_bad from public.product_costs
   where not (zz_valor_ok(cost_price) and zz_valor_ok(mp_fee) and zz_valor_ok(shipping_cost)
              and zz_valor_ok(packaging_cost) and zz_valor_ok(tax_cost));
  if v_bad > 0 then raise exception '009: % custo(s) com valor inválido.', v_bad; end if;

  select count(*) into v_bad from public.cash_registers where not zz_valor_ok(opening_amount);
  if v_bad > 0 then raise exception '009: % caixa(s) com abertura inválida.', v_bad; end if;

  select count(*) into v_bad from public.cash_movements where not (zz_valor_ok(amount) and amount > 0);
  if v_bad > 0 then raise exception '009: % movimentação(ões) inválida(s).', v_bad; end if;

  select count(*) into v_bad from public.expenses where not (zz_valor_ok(amount) and amount > 0);
  if v_bad > 0 then raise exception '009: % despesa(s) inválida(s).', v_bad; end if;

  select count(*) into v_bad from public.cash_closings
   where not (zz_valor_ok(counted_cash) and zz_valor_ok(expected_cash) and zz_valor_assinado_ok(difference));
  if v_bad > 0 then raise exception '009: % fechamento(s) inválido(s).', v_bad; end if;
end $$;

-- ---------------------------------------------------------------
-- 2) Limites de valores (NaN, Infinity, negativos, acima do limite)
-- ---------------------------------------------------------------
alter table public.products drop constraint if exists zz_products_valores_validos;
alter table public.products add constraint zz_products_valores_validos check (
  zz_valor_ok(price) and zz_valor_ok(compare_at_price) and zz_valor_ok(pix_price)
  and zz_valor_ok(promo_price) and zz_valor_ok(weight_kg));

alter table public.product_variants drop constraint if exists zz_variants_preco_valido;
alter table public.product_variants add constraint zz_variants_preco_valido check (zz_valor_ok(price_override));

alter table public.coupons drop constraint if exists zz_coupons_valores_validos;
alter table public.coupons add constraint zz_coupons_valores_validos check (
  zz_valor_ok(discount_value) and zz_valor_ok(min_order) and zz_valor_ok(max_uses) and zz_valor_ok(used_count)
  and (discount_type <> 'percent' or discount_value <= 100));

alter table public.product_costs drop constraint if exists zz_costs_valores_validos;
alter table public.product_costs add constraint zz_costs_valores_validos check (
  zz_valor_ok(cost_price) and zz_valor_ok(mp_fee) and zz_valor_ok(shipping_cost)
  and zz_valor_ok(packaging_cost) and zz_valor_ok(tax_cost));

alter table public.cash_registers drop constraint if exists zz_cash_registers_abertura_valida;
alter table public.cash_registers add constraint zz_cash_registers_abertura_valida check (zz_valor_ok(opening_amount));

alter table public.cash_movements drop constraint if exists zz_cash_movements_valor_valido;
alter table public.cash_movements add constraint zz_cash_movements_valor_valido check (zz_valor_ok(amount) and amount > 0);

alter table public.expenses drop constraint if exists zz_expenses_valor_valido;
alter table public.expenses add constraint zz_expenses_valor_valido check (zz_valor_ok(amount) and amount > 0);

alter table public.cash_closings drop constraint if exists zz_cash_closings_valores_validos;
alter table public.cash_closings add constraint zz_cash_closings_valores_validos check (
  zz_valor_ok(counted_cash) and zz_valor_ok(expected_cash) and zz_valor_assinado_ok(difference));

-- ---------------------------------------------------------------
-- 3) Função de papel: gestão = owner ou admin ativos
-- ---------------------------------------------------------------
create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admin_profiles
                  where id = auth.uid() and is_active and role in ('owner','admin'))
$$;
revoke all on function public.is_manager() from public, anon;
grant execute on function public.is_manager() to authenticated;

-- ---------------------------------------------------------------
-- 4) Políticas: escrita de catálogo/cupons só gestão; custos e configurações só owner
-- ---------------------------------------------------------------
alter policy products_admin_write          on public.products         using (is_manager()) with check (is_manager());
alter policy product_variants_admin_write  on public.product_variants using (is_manager()) with check (is_manager());
alter policy product_images_admin_write    on public.product_images   using (is_manager()) with check (is_manager());
alter policy categories_admin_write        on public.categories       using (is_manager()) with check (is_manager());

alter policy zz_coupons_admin_select on public.coupons using (is_manager());
alter policy zz_coupons_admin_insert on public.coupons with check (is_manager());
alter policy zz_coupons_admin_update on public.coupons using (is_manager()) with check (is_manager());
alter policy zz_coupons_admin_delete on public.coupons using (is_manager());

alter policy product_costs_admin_select on public.product_costs using (is_owner());
alter policy product_costs_admin_insert on public.product_costs with check (is_owner());
alter policy product_costs_admin_update on public.product_costs using (is_owner()) with check (is_owner());
alter policy product_costs_admin_delete on public.product_costs using (is_owner());

alter policy store_settings_write_admin on public.store_settings using (is_owner()) with check (is_owner());

-- Equipe vê só o próprio perfil; a proprietária vê todos.
alter policy zz_admin_profiles_select on public.admin_profiles using (id = auth.uid() or is_owner());

-- Exclusão direta de pedidos/itens só pela proprietária (regra extra no gatilho abaixo).
alter policy zz_orders_delete_admin      on public.orders      using (is_owner());
alter policy zz_order_items_delete_admin on public.order_items using (is_owner());
alter policy zz_order_items_update_admin on public.order_items using (is_manager()) with check (is_manager());

-- ---------------------------------------------------------------
-- 5) Pedidos: staff só muda status, com transições permitidas;
--    nenhum pedido pago/em andamento pode ser excluído.
-- ---------------------------------------------------------------
create or replace function public.zz_guard_order_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.is_manager() then
    return new;
  end if;
  if (to_jsonb(new) - 'status' - 'updated_at') is distinct from (to_jsonb(old) - 'status' - 'updated_at') then
    raise exception 'Seu perfil só pode alterar o status do pedido.' using errcode = '42501';
  end if;
  if new.status is distinct from old.status and not (
       (old.status in ('pending','paid')                      and new.status in ('processing','canceled'))
    or (old.status = 'processing'                            and new.status in ('out_for_delivery','shipped','delivered'))
    or (old.status in ('out_for_delivery','shipped')          and new.status = 'delivered')
  ) then
    raise exception 'Mudança de status não permitida para o seu perfil (% para %).', old.status, new.status
      using errcode = '42501';
  end if;
  if new.status = 'canceled' and old.payment_status = 'paid' then
    raise exception 'Pedido pago só pode ser cancelado pela gestão.' using errcode = '42501';
  end if;
  return new;
end $$;

drop trigger if exists zz_guard_order_update on public.orders;
create trigger zz_guard_order_update before update on public.orders
  for each row execute function public.zz_guard_order_update();

create or replace function public.zz_guard_order_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return old;
  end if;
  if not public.is_owner() then
    raise exception 'Somente a proprietária pode excluir pedidos.' using errcode = '42501';
  end if;
  if old.payment_status = 'paid'
     or old.status in ('paid','processing','out_for_delivery','shipped','delivered','returned') then
    raise exception 'Pedido pago ou em andamento não pode ser excluído. Cancele o pedido.' using errcode = '42501';
  end if;
  return old;
end $$;

drop trigger if exists zz_guard_order_delete on public.orders;
create trigger zz_guard_order_delete before delete on public.orders
  for each row execute function public.zz_guard_order_delete();

revoke all on function public.zz_guard_order_update() from public, anon, authenticated;
revoke all on function public.zz_guard_order_delete() from public, anon, authenticated;

-- ---------------------------------------------------------------
-- 6) RPCs: troca a checagem interna, guardando a definição original
-- ---------------------------------------------------------------
create table if not exists public.zz_security_fn_backup (
  migration text not null,
  fn_oid_sig text not null,
  definition text not null,
  saved_at timestamptz not null default now(),
  primary key (migration, fn_oid_sig)
);
alter table public.zz_security_fn_backup enable row level security;
revoke all on public.zz_security_fn_backup from public, anon, authenticated;

do $$
declare
  r record;
  v_def text;
  v_new text;
  v_target text;
begin
  for r in
    select p.oid, p.proname, p.oid::regprocedure::text as sig
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace
       and p.proname in ('admin_reports','admin_marketing_segments','admin_list_customers',
                         'admin_get_customer_detail','admin_delete_order')
  loop
    v_target := case when r.proname in ('admin_list_customers','admin_get_customer_detail')
                     then 'is_manager()' else 'is_owner()' end;
    v_def := pg_get_functiondef(r.oid);
    if v_def !~ 'is_admin\(\)' then
      raise exception '009: % não contém is_admin(); revise antes de aplicar.', r.sig;
    end if;
    insert into public.zz_security_fn_backup (migration, fn_oid_sig, definition)
    values ('009', r.sig, v_def)
    on conflict (migration, fn_oid_sig) do nothing;
    v_new := replace(v_def, 'is_admin()', v_target);
    execute v_new;
  end loop;
end $$;

commit;
