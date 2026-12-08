-- =============================================================================
-- Zig Zag Baby - 006 Testes financeiros (transacionais)
-- NUNCA EXECUTAR EM PRODUÇÃO. Rodar somente pelo run_isolated_tests.sh.
--
-- Cobre: pedido manual com preço negociado, desconto e frete; caixa
-- (abertura, movimentações, fechamento e imutabilidade); pagamento do pedido;
-- relatório financeiro (admin_reports). Termina com ROLLBACK.
-- =============================================================================

\set ON_ERROR_STOP on

begin;

do $$
begin
  if current_setting('zz.isolated_test', true) is distinct from 'yes' then
    raise exception 'Execute somente pelo run_isolated_tests.sh em banco isolado.';
  end if;
  if exists (select 1 from auth.users where email not like '%@zz-test.invalid') then
    raise exception 'Há usuários reais neste banco: isto não é um ambiente isolado.';
  end if;
  if exists (select 1 from public.orders where customer_email not like '%@zz-test.invalid') then
    raise exception 'Há pedidos reais neste banco: isto não é um ambiente isolado.';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- Infraestrutura
-- -----------------------------------------------------------------------------
create schema zz_fin;
create table zz_fin.results (id serial primary key, name text, ok boolean, detail text);
create table zz_fin.vars (k text primary key, v text);
grant usage on schema zz_fin to authenticated, anon, service_role;
grant select, insert, update on zz_fin.results, zz_fin.vars to authenticated, anon, service_role;
grant usage on sequence zz_fin.results_id_seq to authenticated, anon, service_role;

create function zz_fin.ok(p_name text, p_cond boolean, p_detail text default '') returns void
language sql as $$ insert into zz_fin.results (name, ok, detail) values (p_name, coalesce(p_cond, false), p_detail) $$;

create function zz_fin.err(p_name text, p_sql text, p_like text) returns void
language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    perform zz_fin.ok(p_name, sqlerrm like p_like, 'obtido: ' || sqlerrm);
    return;
  end;
  perform zz_fin.ok(p_name, false, 'esperava erro "' || p_like || '", não houve erro');
end $$;

create function zz_fin.set(p_k text, p_v text) returns void
language sql as $$ insert into zz_fin.vars values (p_k, p_v) on conflict (k) do update set v = excluded.v $$;
create function zz_fin.get(p_k text) returns text
language sql stable as $$ select v from zz_fin.vars where k = p_k $$;
grant execute on all functions in schema zz_fin to authenticated, anon, service_role;

-- -----------------------------------------------------------------------------
-- Fixtures fictícias
-- -----------------------------------------------------------------------------
insert into auth.users (id, instance_id, aud, role, email, encrypted_password,
                        email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values
  ('00000000-0000-4000-a000-0000000000e1', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'fin-owner@zz-test.invalid', '', now(), '{}', '{"full_name":"Dona Fictícia"}', now(), now()),
  ('00000000-0000-4000-a000-0000000000e2', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'fin-cliente@zz-test.invalid', '', now(), '{}', '{"full_name":"Cliente Fictícia"}', now(), now());
insert into public.admin_profiles (id, email, full_name, role, is_active)
values ('00000000-0000-4000-a000-0000000000e1', 'fin-owner@zz-test.invalid', 'Dona Fictícia', 'owner', true)
on conflict (id) do update set role = 'owner', is_active = true;

insert into public.products (id, slug, name, color, price, promo_price, stock, status) values
  ('00000000-0000-4000-b000-0000000000e1', 'zz-fin-body', 'Body Fictício', null, 60, null, 10, 'ativo');

-- =============================================================================
-- Sessão da proprietária (painel)
-- =============================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-a000-0000000000e1","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '00000000-0000-4000-a000-0000000000e1', true);
set local role authenticated;

-- ---------- M. Pedido manual e negociação de preço ----------
select zz_fin.set('m1', (public.admin_create_order(null, 'Cliente Balcão', '38999100099', 'fin@zz-test.invalid',
  '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body Fictício","quantity":2,"unit_price":55}]'::jsonb,
  10, 5, 'cash', 'preço negociado', 'whatsapp', null))->>'id');

select zz_fin.ok('M1 preço negociado gravado no item (55, não 60)',
  (select unit_price from public.order_items where order_id = zz_fin.get('m1')::uuid) = 55);
select zz_fin.ok('M2 subtotal 110, desconto 10, frete 5, total 105',
  (select subtotal = 110 and discount = 10 and shipping = 5 and total = 105
     from public.orders where id = zz_fin.get('m1')::uuid));
select zz_fin.ok('M3 pedido manual nasce pendente (status e pagamento)',
  (select status = 'pending' and payment_status = 'pending' and payment_method = 'cash'
     from public.orders where id = zz_fin.get('m1')::uuid));
select zz_fin.ok('M4 estoque baixou 10 -> 8',
  (select stock from public.products where id = '00000000-0000-4000-b000-0000000000e1') = 8);

select zz_fin.set('m2', (public.admin_create_order(null, 'Cliente Brinde', '38999100098', 'fin@zz-test.invalid',
  '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body Fictício","quantity":1,"unit_price":30}]'::jsonb,
  50, 0, 'pix', null, 'whatsapp', null))->>'id');
select zz_fin.ok('M5 desconto maior que o subtotal zera o total (nunca negativo)',
  (select total from public.orders where id = zz_fin.get('m2')::uuid) = 0);

select zz_fin.err('M6 preço negativo recusado',
  $q$select public.admin_create_order(null,'X','38999100097','fin@zz-test.invalid',
     '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body","quantity":1,"unit_price":-5}]'::jsonb,
     0,0,'cash',null,'whatsapp',null)$q$, 'Preço inválido%');
select zz_fin.err('M7 desconto negativo recusado',
  $q$select public.admin_create_order(null,'X','38999100097','fin@zz-test.invalid',
     '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body","quantity":1,"unit_price":60}]'::jsonb,
     -10,0,'cash',null,'whatsapp',null)$q$, 'Desconto e frete não podem ser negativos.');
select zz_fin.err('M8 frete negativo recusado',
  $q$select public.admin_create_order(null,'X','38999100097','fin@zz-test.invalid',
     '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body","quantity":1,"unit_price":60}]'::jsonb,
     0,-1,'cash',null,'whatsapp',null)$q$, 'Desconto e frete não podem ser negativos.');
select zz_fin.err('M9 quantidade zero recusada',
  $q$select public.admin_create_order(null,'X','38999100097','fin@zz-test.invalid',
     '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body","quantity":0,"unit_price":60}]'::jsonb,
     0,0,'cash',null,'whatsapp',null)$q$, 'Quantidade inválida%');
select zz_fin.ok('M10 recusas não mexeram no estoque (continua 7)',
  (select stock from public.products where id = '00000000-0000-4000-b000-0000000000e1') = 7);

-- ---------- P. Pagamento do pedido pelo painel ----------
update public.orders set payment_status = 'paid', status = 'paid', paid_at = now()
 where id = zz_fin.get('m1')::uuid;
select zz_fin.ok('P1 proprietária marca o pedido como pago',
  (select payment_status = 'paid' and paid_at is not null from public.orders where id = zz_fin.get('m1')::uuid));
select zz_fin.err('P2 status de pagamento fora da lista recusado',
  $q$update public.orders set payment_status = 'quase_pago' where id = '$q$ || zz_fin.get('m1') || $q$'$q$,
  '%payment_status%');

-- ---------- C. Caixa ----------
insert into public.cash_registers (operator_id, operator_name, opening_amount)
values ('00000000-0000-4000-a000-0000000000e1', 'Dona Fictícia', 100)
returning zz_fin.set('reg', id::text);

insert into public.cash_movements (register_id, type, direction, amount, description, order_id, payment_method, operator_name)
values
  (zz_fin.get('reg')::uuid, 'sale_cash', 'in', 105, 'Pedido manual', zz_fin.get('m1')::uuid, 'cash', 'Dona Fictícia'),
  (zz_fin.get('reg')::uuid, 'supply', 'in', 50, 'Reforço', null, null, 'Dona Fictícia'),
  (zz_fin.get('reg')::uuid, 'withdrawal', 'out', 30, 'Sangria', null, null, 'Dona Fictícia'),
  (zz_fin.get('reg')::uuid, 'expense', 'out', 15, 'Sacolas', null, null, 'Dona Fictícia');

select zz_fin.ok('C1 caixa aberto com 4 movimentações',
  (select count(*) from public.cash_movements where register_id = zz_fin.get('reg')::uuid) = 4);
select zz_fin.ok('C2 saldo esperado em dinheiro = 100 + 105 + 50 - 30 - 15 = 210',
  (select 100 + coalesce(sum(case when direction = 'in' then amount else -amount end), 0)
     from public.cash_movements where register_id = zz_fin.get('reg')::uuid) = 210);
select zz_fin.err('C3 movimentação com valor zero recusada',
  $q$insert into public.cash_movements (register_id, type, direction, amount, operator_name)
     values ('$q$ || zz_fin.get('reg') || $q$', 'supply', 'in', 0, 'X')$q$, '%check%');
select zz_fin.err('C4 tipo de movimentação inválido recusado',
  $q$insert into public.cash_movements (register_id, type, direction, amount, operator_name)
     values ('$q$ || zz_fin.get('reg') || $q$', 'bonus', 'in', 10, 'X')$q$, '%check%');
with u as (update public.cash_movements set amount = 1
             where register_id = zz_fin.get('reg')::uuid returning 1)
select zz_fin.ok('C5 movimentação registrada não pode ser alterada pelo painel', (select count(*) from u) = 0);
with d as (delete from public.cash_movements
             where register_id = zz_fin.get('reg')::uuid returning 1)
select zz_fin.ok('C6 movimentação registrada não pode ser apagada pelo painel', (select count(*) from d) = 0);
select zz_fin.ok('C7 movimentações intactas após as tentativas',
  (select count(*) = 4 and sum(amount) = 200 from public.cash_movements where register_id = zz_fin.get('reg')::uuid));
select zz_fin.err('C8 valor de abertura não pode ser alterado',
  $q$update public.cash_registers set opening_amount = 0 where id = '$q$ || zz_fin.get('reg') || $q$'$q$,
  'Dados de abertura do caixa não podem ser alterados.');

insert into public.cash_closings (register_id, opening_amount, total_sales_cash, total_supply, total_withdrawal,
                                  total_expense, expected_cash, counted_cash, difference, operator_name)
values (zz_fin.get('reg')::uuid, 100, 105, 50, 30, 15, 210, 205, -5, 'Dona Fictícia');
update public.cash_registers set status = 'closed', closed_at = now() where id = zz_fin.get('reg')::uuid;

select zz_fin.ok('C9 fechamento registrado com diferença de -5',
  (select difference from public.cash_closings where register_id = zz_fin.get('reg')::uuid) = -5);
select zz_fin.err('C10 caixa fechado não pode ser reaberto',
  $q$update public.cash_registers set status = 'open' where id = '$q$ || zz_fin.get('reg') || $q$'$q$,
  'Caixa já fechado é imutável.');
select zz_fin.err('C11 caixa fechado não aceita movimentação',
  $q$insert into public.cash_movements (register_id, type, direction, amount, operator_name)
     values ('$q$ || zz_fin.get('reg') || $q$', 'supply', 'in', 10, 'X')$q$, '%row-level security%');
with u as (update public.cash_closings set counted_cash = 210
             where register_id = zz_fin.get('reg')::uuid returning 1)
select zz_fin.ok('C12 fechamento não pode ser alterado pelo painel', (select count(*) from u) = 0);
select zz_fin.ok('C13 auditoria registrou abertura, movimentações e fechamento',
  (select count(*) from public.cash_audit_log) >= 6);

-- ---------- R. Relatório financeiro ----------
select zz_fin.set('rep1', public.admin_reports(30)::text);
select zz_fin.ok('R1 faturamento do relatório = soma dos pedidos não cancelados',
  (zz_fin.get('rep1')::jsonb #>> '{kpis,revenue}')::numeric =
  (select coalesce(sum(total), 0) from public.orders
    where created_at >= now() - interval '30 days' and status not in ('canceled', 'returned')));
select zz_fin.ok('R2 itens vendidos inclui os 3 do pedido manual',
  (zz_fin.get('rep1')::jsonb #>> '{kpis,items_sold}')::numeric >= 3);
select zz_fin.ok('R3 distribuição por pagamento traz dinheiro (105) e Pix (0)',
  exists (select 1 from jsonb_array_elements(zz_fin.get('rep1')::jsonb -> 'by_payment') e
           where e->>'name' = 'cash' and (e->>'revenue')::numeric >= 105)
  and exists (select 1 from jsonb_array_elements(zz_fin.get('rep1')::jsonb -> 'by_payment') e
           where e->>'name' = 'pix'));

update public.orders set status = 'canceled' where id = zz_fin.get('m1')::uuid;
select zz_fin.ok('R4 pedido cancelado sai do faturamento (-105)',
  (public.admin_reports(30) #>> '{kpis,revenue}')::numeric =
  (zz_fin.get('rep1')::jsonb #>> '{kpis,revenue}')::numeric - 105);

reset role;

-- ---------- T. Segunda camada: travas do banco valem até para a chave de serviço ----------
set local role service_role;
select zz_fin.err('T1 trava barra alterar movimentação mesmo sem RLS',
  $q$update public.cash_movements set amount = 1 where register_id = '$q$ || zz_fin.get('reg') || $q$'$q$, '%');
select zz_fin.err('T2 trava barra apagar movimentação mesmo sem RLS',
  $q$delete from public.cash_movements where register_id = '$q$ || zz_fin.get('reg') || $q$'$q$, '%');
select zz_fin.err('T3 trava barra alterar fechamento mesmo sem RLS',
  $q$update public.cash_closings set counted_cash = 210 where register_id = '$q$ || zz_fin.get('reg') || $q$'$q$, '%');
select zz_fin.err('T4 trava barra reabrir caixa fechado mesmo sem RLS',
  $q$update public.cash_registers set status = 'open' where id = '$q$ || zz_fin.get('reg') || $q$'$q$,
  'Caixa já fechado é imutável.');
reset role;

-- =============================================================================
-- Sessão de cliente comum (sem acesso ao painel)
-- =============================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-a000-0000000000e2","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '00000000-0000-4000-a000-0000000000e2', true);
set local role authenticated;

select zz_fin.err('X1 cliente não cria pedido manual',
  $q$select public.admin_create_order(null,'X','38999100097','fin@zz-test.invalid',
     '[{"product_id":"00000000-0000-4000-b000-0000000000e1","product_name":"Body","quantity":1,"unit_price":1}]'::jsonb,
     0,0,'cash',null,'whatsapp',null)$q$, 'Acesso restrito a administradores');
select zz_fin.err('X2 cliente não lê relatório financeiro',
  'select public.admin_reports(30)', 'Acesso restrito a administradores');
select zz_fin.ok('X3 cliente não vê caixas, movimentações, fechamentos nem auditoria',
  (select count(*) from public.cash_registers) + (select count(*) from public.cash_movements)
  + (select count(*) from public.cash_closings) + (select count(*) from public.cash_audit_log) = 0);
select zz_fin.err('X4 cliente não abre caixa',
  $q$insert into public.cash_registers (operator_id, operator_name, opening_amount)
     values ('00000000-0000-4000-a000-0000000000e2', 'X', 0)$q$, '%row-level security%');
with u as (update public.orders set payment_status = 'paid' where id = zz_fin.get('m2')::uuid returning 1)
select zz_fin.ok('X5 cliente não marca pedido como pago', (select count(*) from u) = 0);

reset role;

-- -----------------------------------------------------------------------------
-- Resultado
-- -----------------------------------------------------------------------------
select id, case when ok then 'PASS' else 'FAIL' end as result, name, detail
  from zz_fin.results order by id;

do $$
declare v_fail int; v_total int;
begin
  select count(*) filter (where not ok), count(*) into v_fail, v_total from zz_fin.results;
  if v_fail > 0 then
    raise exception 'Testes financeiros: % de % falharam.', v_fail, v_total;
  end if;
  raise notice 'Testes financeiros: % de % passaram.', v_total, v_total;
end $$;

rollback;
