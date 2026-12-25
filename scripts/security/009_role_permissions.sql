-- 009: permissões por papel + limites de valores em produtos, cupons, custos e caixa.
-- Não altera 002, 003, 007 nem 008: só ajusta políticas criadas por elas e
-- acrescenta gatilhos/RPCs novos. Rollback: 009_rollback.sql. Testes: 009_role_tests.sql
--
-- Papéis:
--   owner -> tudo: usuários, configurações, custos, relatórios, estorno de pagamento,
--            exclusão de pedidos não pagos e não vinculados ao caixa.
--   admin -> catálogo, cupons, clientes e pedidos. Sem custos, relatórios, configurações, usuários.
--   staff -> registra pedidos manuais (admin_create_order, inalterada), busca clientes
--            (staff_search_customers), imprime comprovantes (leitura de pedidos e itens),
--            muda status em transições permitidas e registra pagamento recebido
--            (staff_register_payment). Sem custos, relatórios nem dados de marketing.
--   cliente -> não tem política de UPDATE/DELETE em pedidos; só lê os próprios.
--              Checkout e vínculo de pedido rodam em funções SECURITY DEFINER e não mudam valores.
-- Chamadas com service role (webhook, rotas de servidor) têm auth.uid() nulo. Elas seguem as
-- mesmas travas financeiras (pedido pago ou vinculado ao caixa, itens, estorno); só as regras
-- de papel (staff/admin/owner) não se aplicam. Toda entrada em "pago" gera registro de auditoria.
-- Tudo roda entre BEGIN e COMMIT: qualquer erro desfaz a migração inteira.
--
-- Fora desta etapa: devolução de estoque no cancelamento (hoje não existe; o estoque
-- continua baixado, sem risco de devolução duplicada) e lógica financeira do caixa (010).

begin;

-- ---------------------------------------------------------------
-- 1) Funções de validação e conferência prévia
-- ---------------------------------------------------------------
create or replace function public.zz_valor_ok(v numeric)
returns boolean language sql immutable as $$
  select v is null or (v <> 'NaN'::numeric and v between 0 and 99999999.99)
$$;

-- Aceita negativo (diferença de caixa, valor esperado após sangrias), mas não NaN/Infinity.
create or replace function public.zz_valor_assinado_ok(v numeric)
returns boolean language sql immutable as $$
  select v is null or (v <> 'NaN'::numeric and v between -99999999.99 and 99999999.99)
$$;

do $$
declare v_bad int;
begin
  if to_regclass('public.zz_security_fn_backup') is not null then
    raise exception '009: tabela zz_security_fn_backup já existe. A 009 já foi aplicada ou há resíduo; rode o rollback antes.';
  end if;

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
   where not (zz_valor_ok(counted_cash) and zz_valor_assinado_ok(expected_cash)
              and zz_valor_assinado_ok(difference));
  if v_bad > 0 then raise exception '009: % fechamento(s) inválido(s).', v_bad; end if;
end $$;

-- ---------------------------------------------------------------
-- 2) Limites de valores (NaN, Infinity, fora do limite).
--    Só barra valores impossíveis; não muda nenhum cálculo do caixa.
-- ---------------------------------------------------------------
alter table public.products add constraint zz_products_valores_validos check (
  zz_valor_ok(price) and zz_valor_ok(compare_at_price) and zz_valor_ok(pix_price)
  and zz_valor_ok(promo_price) and zz_valor_ok(weight_kg));

alter table public.product_variants add constraint zz_variants_preco_valido check (zz_valor_ok(price_override));

alter table public.coupons add constraint zz_coupons_valores_validos check (
  zz_valor_ok(discount_value) and zz_valor_ok(min_order) and zz_valor_ok(max_uses) and zz_valor_ok(used_count)
  and (discount_type <> 'percent' or discount_value <= 100));

alter table public.product_costs add constraint zz_costs_valores_validos check (
  zz_valor_ok(cost_price) and zz_valor_ok(mp_fee) and zz_valor_ok(shipping_cost)
  and zz_valor_ok(packaging_cost) and zz_valor_ok(tax_cost));

alter table public.cash_registers add constraint zz_cash_registers_abertura_valida check (zz_valor_ok(opening_amount));

alter table public.cash_movements add constraint zz_cash_movements_valor_valido check (zz_valor_ok(amount) and amount > 0);

alter table public.expenses add constraint zz_expenses_valor_valido check (zz_valor_ok(amount) and amount > 0);

alter table public.cash_closings add constraint zz_cash_closings_valores_validos check (
  zz_valor_ok(counted_cash) and zz_valor_assinado_ok(expected_cash) and zz_valor_assinado_ok(difference));

-- ---------------------------------------------------------------
-- 3) Função de papel: gestão = owner ou admin ativos
-- ---------------------------------------------------------------
create function public.is_manager()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admin_profiles
                  where id = auth.uid() and is_active and role in ('owner','admin'))
$$;
revoke all on function public.is_manager() from public, anon;
grant execute on function public.is_manager() to authenticated;

-- ---------------------------------------------------------------
-- 4) Políticas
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

-- Equipe vê só o próprio perfil de painel; a proprietária vê todos.
alter policy zz_admin_profiles_select on public.admin_profiles using (id = auth.uid() or is_owner());

-- Perfis de clientes (CPF, nascimento, observações): leitura direta só pela gestão.
-- O staff busca clientes pela RPC staff_search_customers, que devolve só nome, telefone e e-mail.
alter policy profiles_select_own on public.profiles using ((auth.uid() = id) or is_manager());

-- Pedidos: INSERT/SELECT/UPDATE continuam com is_admin() (staff registra pedido e muda status);
-- o gatilho abaixo limita o que cada papel pode mudar. Exclusão só pela proprietária.
alter policy zz_orders_delete_admin      on public.orders      using (is_owner());
alter policy zz_order_items_delete_admin on public.order_items using (is_owner());
alter policy zz_order_items_update_admin on public.order_items using (is_manager()) with check (is_manager());
-- Staff cria pedidos só por admin_create_order (SECURITY DEFINER, não depende desta política).
alter policy zz_order_items_insert_admin on public.order_items with check (is_manager());

-- ---------------------------------------------------------------
-- 5) Gatilhos de pedidos
-- ---------------------------------------------------------------
create function public.zz_guard_order_update()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_uid       uuid    := auth.uid();
  v_linked    boolean := exists (select 1 from public.cash_movements where order_id = old.id);
  v_to_paid   boolean := new.payment_status = 'paid' and old.payment_status is distinct from 'paid';
  v_from_paid boolean := old.payment_status = 'paid' and new.payment_status is distinct from 'paid';
  c_pay_fields constant text[] := array['payment_status','paid_at','payment_method','payment_reference','updated_at'];
begin
  -- A) Travas financeiras: valem para TODOS, inclusive service role e SECURITY DEFINER.
  if v_linked and (
       (new.subtotal, new.discount, new.shipping, new.total, new.gift_fee,
        new.payment_method, new.payment_status, new.paid_at, new.coupon_code)
       is distinct from
       (old.subtotal, old.discount, old.shipping, old.total, old.gift_fee,
        old.payment_method, old.payment_status, old.paid_at, old.coupon_code)) then
    raise exception 'Pedido vinculado ao caixa: valores e pagamento não podem ser alterados.'
      using errcode = '42501';
  end if;

  if old.payment_status = 'paid' and (
       (new.subtotal, new.discount, new.shipping, new.total, new.gift_fee, new.payment_method, new.coupon_code)
       is distinct from
       (old.subtotal, old.discount, old.shipping, old.total, old.gift_fee, old.payment_method, old.coupon_code)) then
    raise exception 'Pedido pago: valores e forma de pagamento não podem ser alterados.'
      using errcode = '42501';
  end if;

  -- B) Estorno: só a proprietária logada. O servidor (webhook) nunca regride um pedido pago.
  --    O registro de auditoria é marcado como estornado (não apagado), liberando novo recebimento.
  if v_from_paid then
    if v_uid is null or not public.is_owner() then
      raise exception 'Somente a proprietária, logada no painel, pode estornar um pagamento registrado.'
        using errcode = '42501';
    end if;
    update public.zz_order_payment_log
       set reversed_at = now(), reversed_by = v_uid
     where order_id = old.id and reversed_at is null;
  end if;

  -- C) Entrada em "pago": sempre com registro de auditoria.
  if v_to_paid then
    if v_uid is null then
      -- Servidor (webhook do Mercado Pago): o próprio gatilho grava a auditoria.
      insert into public.zz_order_payment_log
        (order_id, registered_by, source, payment_method, payment_reference, amount, xact_id)
      values (new.id, null, 'server', coalesce(new.payment_method, 'desconhecido'),
              new.payment_reference, new.total, pg_current_xact_id());
    else
      -- Usuário logado (qualquer papel, inclusive owner/admin): só pela RPC staff_register_payment,
      -- que grava a auditoria nesta mesma transação. Ninguém além das funções do banco grava
      -- em zz_order_payment_log, então essa prova não pode ser forjada pelo app.
      if not exists (select 1 from public.zz_order_payment_log l
                      where l.order_id = new.id and l.reversed_at is null and l.source = 'rpc'
                        and l.registered_by = v_uid and l.xact_id = pg_current_xact_id()) then
        raise exception 'Para marcar o pedido como pago, use "Registrar pagamento".' using errcode = '42501';
      end if;
      if (to_jsonb(new) - c_pay_fields) is distinct from (to_jsonb(old) - c_pay_fields) then
        raise exception 'O registro de pagamento não pode alterar outros campos do pedido.' using errcode = '42501';
      end if;
      return new;
    end if;
  end if;

  if v_uid is null then
    return new;
  end if;

  -- Gestão e fluxos de cliente (checkout/vínculo via SECURITY DEFINER) seguem as regras acima.
  if not public.is_admin() or public.is_manager() then
    return new;
  end if;

  -- Staff: só status, em transições permitidas.
  if (to_jsonb(new) - 'status' - 'updated_at') is distinct from (to_jsonb(old) - 'status' - 'updated_at') then
    raise exception 'Seu perfil só pode alterar o status do pedido. Para pagamento, use "Registrar pagamento".'
      using errcode = '42501';
  end if;
  if new.status is distinct from old.status and not (
       (old.status in ('pending','paid')             and new.status in ('processing','canceled'))
    or (old.status = 'processing'                    and new.status in ('out_for_delivery','shipped','delivered'))
    or (old.status in ('out_for_delivery','shipped') and new.status = 'delivered')
  ) then
    raise exception 'Mudança de status não permitida para o seu perfil (% para %).', old.status, new.status
      using errcode = '42501';
  end if;
  if new.status = 'canceled' and (old.payment_status = 'paid' or v_linked) then
    raise exception 'Pedido pago ou vinculado ao caixa só pode ser cancelado pela gestão.' using errcode = '42501';
  end if;
  return new;
end $$;

create trigger zz_guard_order_update before update on public.orders
  for each row execute function public.zz_guard_order_update();

create function public.zz_guard_order_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- Vale para qualquer chamador, inclusive service role, e qualquer status.
  if exists (select 1 from public.cash_movements where order_id = old.id) then
    raise exception 'Este pedido está vinculado a um caixa e não pode ser excluído. Cancele o pedido.'
      using errcode = '42501';
  end if;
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

create trigger zz_guard_order_delete before delete on public.orders
  for each row execute function public.zz_guard_order_delete();

-- Itens de pedido pago ou vinculado ao caixa: nada entra, muda (produto, variação, quantidade,
-- preço, nome...) ou sai. Vale para qualquer chamador, inclusive service role.
create function public.zz_guard_order_items()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_order uuid;
begin
  if tg_op = 'UPDATE' then
    if to_jsonb(new) = to_jsonb(old) then
      return new;
    end if;
    if new.order_id is distinct from old.order_id then
      raise exception 'Um item não pode ser movido para outro pedido.' using errcode = '42501';
    end if;
  end if;
  v_order := case when tg_op = 'INSERT' then new.order_id else old.order_id end;

  if exists (select 1 from public.orders o where o.id = v_order and o.payment_status = 'paid')
     or exists (select 1 from public.cash_movements m where m.order_id = v_order) then
    raise exception 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.'
      using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

create trigger zz_guard_order_items before insert or update or delete on public.order_items
  for each row execute function public.zz_guard_order_items();

-- ---------------------------------------------------------------
-- 6) Produtos e custos: impede apagar custos por cascata e apagar
--    produtos/variações que já aparecem em pedidos (histórico).
-- ---------------------------------------------------------------
create function public.zz_guard_cost_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_owner() then
    raise exception 'Este produto tem custos cadastrados. Somente a proprietária pode excluí-lo; você pode desativá-lo.'
      using errcode = '42501';
  end if;
  return old;
end $$;

create trigger zz_guard_cost_delete before delete on public.product_costs
  for each row execute function public.zz_guard_cost_delete();

create function public.zz_guard_catalog_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return old;
  end if;
  if (tg_table_name = 'products'
        and exists (select 1 from public.order_items where product_id = old.id))
     or (tg_table_name = 'product_variants'
        and exists (select 1 from public.order_items where variant_id = old.id)) then
    raise exception 'Este item aparece em pedidos e não pode ser excluído. Desative-o para preservar o histórico.'
      using errcode = '42501';
  end if;
  return old;
end $$;

create trigger zz_guard_product_delete before delete on public.products
  for each row execute function public.zz_guard_catalog_delete();
create trigger zz_guard_variant_delete before delete on public.product_variants
  for each row execute function public.zz_guard_catalog_delete();

revoke all on function public.zz_guard_order_update()   from public, anon, authenticated;
revoke all on function public.zz_guard_order_delete()   from public, anon, authenticated;
revoke all on function public.zz_guard_order_items()    from public, anon, authenticated;
revoke all on function public.zz_guard_cost_delete()    from public, anon, authenticated;
revoke all on function public.zz_guard_catalog_delete() from public, anon, authenticated;

-- ---------------------------------------------------------------
-- 7) Registro de pagamento recebido (staff e gestão)
-- ---------------------------------------------------------------
-- "if not exists": o rollback preserva a tabela quando há registros; a reaplicação a reaproveita.
create table if not exists public.zz_order_payment_log (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders(id) on delete restrict,
  registered_by uuid not null,
  payment_method text not null,
  payment_reference text,
  amount numeric(10,2) not null,
  created_at timestamptz not null default now()
);
-- Estorno não apaga o registro: marca reversed_at, liberando um novo recebimento legítimo.
alter table public.zz_order_payment_log add column if not exists reversed_at timestamptz;
alter table public.zz_order_payment_log add column if not exists reversed_by uuid;
-- source: 'rpc' (registrado por alguém da equipe) ou 'server' (webhook, sem usuário).
-- xact_id: transação que gravou o registro; o gatilho de pedidos exige que seja a atual.
alter table public.zz_order_payment_log alter column registered_by drop not null;
alter table public.zz_order_payment_log add column if not exists source text not null default 'rpc';
alter table public.zz_order_payment_log add column if not exists xact_id xid8;
alter table public.zz_order_payment_log drop constraint if exists zz_order_payment_log_origem;
alter table public.zz_order_payment_log add constraint zz_order_payment_log_origem check (
  (source = 'rpc' and registered_by is not null) or (source = 'server' and registered_by is null));
drop index if exists public.zz_order_payment_log_once;
create unique index if not exists zz_order_payment_log_active
  on public.zz_order_payment_log (order_id) where reversed_at is null;
alter table public.zz_order_payment_log enable row level security;
revoke all on public.zz_order_payment_log from public, anon, authenticated;
grant select on public.zz_order_payment_log to authenticated;
drop policy if exists zz_order_payment_log_select on public.zz_order_payment_log;
create policy zz_order_payment_log_select on public.zz_order_payment_log
  for select to authenticated using (is_owner());

create function public.staff_register_payment(p_order_id uuid, p_method text, p_reference text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders%rowtype;
  v_ref text := nullif(trim(coalesce(p_reference, '')), '');
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'Acesso negado.' using errcode = '42501';
  end if;
  if p_method is null or p_method not in ('cash','pix','card') then
    raise exception 'Forma de pagamento inválida.' using errcode = '22023';
  end if;
  if v_ref is not null and length(v_ref) > 120 then
    raise exception 'Referência do pagamento muito longa.' using errcode = '22023';
  end if;

  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'Pedido não encontrado.' using errcode = 'P0002';
  end if;
  if v_order.payment_status = 'paid' then
    raise exception 'Este pedido já está pago.' using errcode = '23505';
  end if;
  if v_order.status in ('canceled','returned') then
    raise exception 'Pedido cancelado não pode receber pagamento.' using errcode = '42501';
  end if;
  if exists (select 1 from public.cash_movements where order_id = p_order_id) then
    raise exception 'Pedido vinculado ao caixa: o pagamento deve ser tratado no caixa.' using errcode = '42501';
  end if;

  -- A auditoria é gravada antes; o gatilho de pedidos só aceita a mudança para "pago"
  -- se existir este registro, deste usuário, nesta mesma transação.
  insert into public.zz_order_payment_log
    (order_id, registered_by, source, payment_method, payment_reference, amount, xact_id)
  values (p_order_id, auth.uid(), 'rpc', p_method, v_ref, v_order.total, pg_current_xact_id());

  update public.orders
     set payment_status = 'paid',
         paid_at = now(),
         payment_method = p_method,
         payment_reference = coalesce(v_ref, payment_reference)
   where id = p_order_id;

  return jsonb_build_object('ok', true, 'order_id', p_order_id, 'payment_method', p_method);
end $$;
revoke all on function public.staff_register_payment(uuid, text, text) from public, anon;
grant execute on function public.staff_register_payment(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------
-- 8) Busca operacional de clientes (só dados de atendimento)
-- ---------------------------------------------------------------
create function public.staff_search_customers(p_query text)
returns table (id uuid, full_name text, phone text, email text)
language plpgsql stable security definer set search_path = public as $$
declare
  v_q text := trim(coalesce(p_query, ''));
  v_like text;
  v_digits text;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'Acesso negado.' using errcode = '42501';
  end if;
  if length(v_q) < 2 or length(v_q) > 80 then
    return;
  end if;
  v_like := '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  v_digits := regexp_replace(v_q, '\D', '', 'g');

  return query
    select p.id,
           coalesce(nullif(p.full_name, ''), nullif(trim(concat_ws(' ', p.first_name, p.last_name)), ''))::text,
           p.phone::text,
           p.email::text
      from public.profiles p
     where p.full_name ilike v_like
        or p.email ilike v_like
        or concat_ws(' ', p.first_name, p.last_name) ilike v_like
        or (length(v_digits) >= 4 and regexp_replace(coalesce(p.phone, ''), '\D', '', 'g') like '%' || v_digits || '%')
     order by 2
     limit 20;
end $$;
revoke all on function public.staff_search_customers(text) from public, anon;
grant execute on function public.staff_search_customers(text) to authenticated;

-- ---------------------------------------------------------------
-- 9) RPCs gerenciais: troca a checagem interna, guardando a definição original
-- ---------------------------------------------------------------
create table public.zz_security_fn_backup (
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
  v_target text;
  v_count int := 0;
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
    values ('009', r.sig, v_def);
    execute replace(v_def, 'is_admin()', v_target);
    v_count := v_count + 1;
  end loop;
  if v_count <> 5 then
    raise exception '009: esperava 5 RPCs gerenciais, encontrou %.', v_count;
  end if;
end $$;

commit;
