-- Testes da 009. Rodar SOMENTE no banco de testes, depois de aplicar a 009.
--
-- Isolamento:
--   * Usa apenas registros fictícios criados aqui (ids 00000000-0009-..., e-mails
--     t009-*@zz-test.invalid, pedidos T009-*, produtos t009-*). Nenhum registro
--     existente é lido como fixture, alterado ou excluído.
--   * Todo UPDATE/DELETE tem WHERE restrito aos ids fictícios.
--   * Tudo roda numa única transação. O último bloco SEMPRE levanta uma exceção
--     (RESULTADO_009 ...), o que desfaz a transação inteira, inclusive o schema
--     auxiliar zz_t009. O ROLLBACK final cobre a execução via psql.
--
-- Cada teste confere o SQLSTATE e a mensagem (causa) esperados. Erro com outro
-- código ou outra causa conta como FALHA. Não há testes pulados: as fixtures cobrem
-- todos os cenários, e o total executado é comparado com o total esperado.
--
-- Papéis cobertos: owner, admin, staff, staff inativo, cliente, visitante (anon)
-- e servidor (service_role, auth.uid() nulo).
--
-- Conferência depois da execução (deve retornar tudo zero):
--   select (select count(*) from auth.users where id::text like '00000000-0009-%') as usuarios,
--          (select count(*) from public.orders where order_number like 'T009-%') as pedidos,
--          (select count(*) from public.products where slug like 't009-%') as produtos,
--          (select count(*) from public.cash_registers where id::text like '00000000-0009-%') as caixas,
--          (select count(*) from pg_namespace where nspname = 'zz_t009') as schema_aux;
begin;

-- ---------------------------------------------------------------
-- 0) Pré-condições: 009 aplicada e nenhum resíduo de execução anterior
-- ---------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.staff_register_payment(uuid,text,text)') is null
     or to_regprocedure('public.is_manager()') is null then
    raise exception 'ABORTADO: a 009 não está aplicada neste banco.';
  end if;
  if exists (select 1 from pg_namespace where nspname = 'zz_t009') then
    raise exception 'ABORTADO: schema zz_t009 já existe (resíduo).';
  end if;
  if exists (select 1 from auth.users where id::text like '00000000-0009-%' or email like 't009-%@zz-test.invalid')
     or exists (select 1 from public.admin_profiles where id::text like '00000000-0009-%')
     or exists (select 1 from public.profiles where id::text like '00000000-0009-%')
     or exists (select 1 from public.orders where id::text like '00000000-0009-%' or order_number like 'T009-%')
     or exists (select 1 from public.products where id::text like '00000000-0009-%' or slug like 't009-%')
     or exists (select 1 from public.cash_registers where id::text like '00000000-0009-%') then
    raise exception 'ABORTADO: já existem registros com ids/códigos fictícios da 009.';
  end if;
end $$;

-- ---------------------------------------------------------------
-- 1) Infraestrutura (desfeita com a transação)
-- ---------------------------------------------------------------
create schema zz_t009;
create table zz_t009.resultados (
  id int generated always as identity primary key,
  teste text not null unique,
  ok boolean not null,
  detalhe text
);

create function zz_t009.registra(p_teste text, p_ok boolean, p_detalhe text)
returns void language sql as $$
  insert into zz_t009.resultados (teste, ok, detalhe) values (p_teste, coalesce(p_ok, false), p_detalhe)
$$;

-- Passa só se o comando falhar com o SQLSTATE e a mensagem esperados.
-- Se o comando for aceito, o efeito é desfeito (subtransação) e o teste falha.
create function zz_t009.espera_erro(p_teste text, p_sql text, p_state text, p_msg text)
returns void language plpgsql as $$
declare v_state text; v_msg text;
begin
  begin
    execute p_sql;
    raise exception 'zz_t009: comando aceito' using errcode = 'ZZ901';
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    if v_state = 'ZZ901' then
      perform zz_t009.registra(p_teste, false,
        format('esperado erro %s "%s"; o comando foi aceito', p_state, p_msg));
    else
      perform zz_t009.registra(p_teste, v_state = p_state and v_msg like p_msg,
        format('esperado %s "%s"; obtido %s "%s"', p_state, p_msg, v_state, v_msg));
    end if;
  end;
end $$;

-- Passa só se o comando afetar exatamente p_n linhas, sem erro. O efeito é mantido.
create function zz_t009.espera_linhas(p_teste text, p_sql text, p_n int)
returns void language plpgsql as $$
declare v_n int; v_state text; v_msg text;
begin
  begin
    execute p_sql;
    get diagnostics v_n = row_count;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform zz_t009.registra(p_teste, false,
      format('esperado %s linha(s); erro %s "%s"', p_n, v_state, v_msg));
    return;
  end;
  perform zz_t009.registra(p_teste, v_n = p_n, format('esperado %s linha(s); obtido %s', p_n, v_n));
end $$;

-- Passa só se a consulta (um valor) devolver exatamente p_esperado, sem erro.
create function zz_t009.espera_valor(p_teste text, p_sql text, p_esperado text)
returns void language plpgsql as $$
declare v_val text; v_state text; v_msg text;
begin
  begin
    execute p_sql into v_val;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform zz_t009.registra(p_teste, false,
      format('esperado "%s"; erro %s "%s"', p_esperado, v_state, v_msg));
    return;
  end;
  perform zz_t009.registra(p_teste, v_val is not distinct from p_esperado,
    format('esperado "%s"; obtido "%s"', p_esperado, coalesce(v_val, 'NULL')));
end $$;

-- Visitante: aceita SOMENTE "0 linhas afetadas" (RLS) ou 42501 "permission denied%" (sem GRANT).
-- Qualquer outro erro falha. Linhas afetadas > 0 falham e o efeito é desfeito.
create function zz_t009.sem_efeito(p_teste text, p_sql text)
returns void language plpgsql as $$
declare v_n int; v_state text; v_msg text;
begin
  begin
    execute p_sql;
    get diagnostics v_n = row_count;
    if v_n > 0 then
      raise exception '%', v_n using errcode = 'ZZ902';
    end if;
    perform zz_t009.registra(p_teste, true, 'bloqueado por RLS (0 linhas)');
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    if v_state = 'ZZ902' then
      perform zz_t009.registra(p_teste, false, format('afetou %s linha(s) (desfeito)', v_msg));
    else
      perform zz_t009.registra(p_teste, v_state = '42501' and v_msg like 'permission denied%',
        format('esperado 0 linhas ou 42501 "permission denied%%"; obtido %s "%s"', v_state, v_msg));
    end if;
  end;
end $$;

-- Visitante: leitura deve devolver 0 ou falhar com 42501 "permission denied%".
create function zz_t009.sem_leitura(p_teste text, p_sql_count text)
returns void language plpgsql as $$
declare v_n bigint; v_state text; v_msg text;
begin
  begin
    execute p_sql_count into v_n;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform zz_t009.registra(p_teste, v_state = '42501' and v_msg like 'permission denied%',
      format('esperado 0 ou 42501 "permission denied%%"; obtido %s "%s"', v_state, v_msg));
    return;
  end;
  perform zz_t009.registra(p_teste, v_n = 0, format('esperado 0 linha(s) visível(is); obtido %s', v_n));
end $$;

-- Assume a identidade de um papel (local à transação).
create function zz_t009.como(p_papel text, p_uid uuid)
returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_uid::text, ''), true);
  perform set_config('request.jwt.claims',
    (case when p_uid is null then json_build_object('role', p_papel)
          else json_build_object('sub', p_uid, 'role', p_papel) end)::text, true);
  perform set_config('role', p_papel, true);
end $$;

-- Volta para o usuário da sessão sem identidade de API (auth.uid() e auth.role() nulos).
create function zz_t009.limpa_claims()
returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);
end $$;

grant usage on schema zz_t009 to anon, authenticated, service_role;
grant insert, select on zz_t009.resultados to anon, authenticated, service_role;
grant execute on all functions in schema zz_t009 to anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- 2) Fixtures fictícias (como usuário da sessão, sem identidade de API)
--    Usuários: ...a000-...01 owner | 02 admin | 03 staff | 04 staff INATIVO | 05 cliente
--    Produtos: ...b000-...01 com custo, sem pedidos | 02 com pedidos | 03 para edição
--    Pedidos:  ...c000-...01 pendente (fluxo staff) | 02 pendente (edição/exclusão)
--              03 pago (gestão) | 04 pago com status pending (cancelamento)
--              05 pendente (servidor) | 06 vinculado ao caixa | 07 do cliente
-- ---------------------------------------------------------------
select zz_t009.limpa_claims();

insert into auth.users (id, instance_id, aud, role, email, encrypted_password,
                        email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values
  ('00000000-0009-4000-a000-000000000001', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   't009-owner@zz-test.invalid',   '', now(), '{}', '{"full_name":"T009 Owner Fictícia"}', now(), now()),
  ('00000000-0009-4000-a000-000000000002', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   't009-admin@zz-test.invalid',   '', now(), '{}', '{"full_name":"T009 Admin Fictícia"}', now(), now()),
  ('00000000-0009-4000-a000-000000000003', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   't009-staff@zz-test.invalid',   '', now(), '{}', '{"full_name":"T009 Staff Fictícia"}', now(), now()),
  ('00000000-0009-4000-a000-000000000004', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   't009-inativo@zz-test.invalid', '', now(), '{}', '{"full_name":"T009 Inativo Fictício"}', now(), now()),
  ('00000000-0009-4000-a000-000000000005', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   't009-cliente@zz-test.invalid', '', now(), '{}', '{"full_name":"T009 Cliente Fictícia"}', now(), now());

-- O gatilho de auth.users pode já ter criado os perfis; o upsert só toca ids fictícios.
insert into public.profiles (id, email, full_name, phone)
values
  ('00000000-0009-4000-a000-000000000001', 't009-owner@zz-test.invalid',   'T009 Owner Fictícia',   null),
  ('00000000-0009-4000-a000-000000000002', 't009-admin@zz-test.invalid',   'T009 Admin Fictícia',   null),
  ('00000000-0009-4000-a000-000000000003', 't009-staff@zz-test.invalid',   'T009 Staff Fictícia',   null),
  ('00000000-0009-4000-a000-000000000004', 't009-inativo@zz-test.invalid', 'T009 Inativo Fictício', null),
  ('00000000-0009-4000-a000-000000000005', 't009-cliente@zz-test.invalid', 'T009 Cliente Fictícia', '38999000905')
on conflict (id) do update
  set email = excluded.email, full_name = excluded.full_name, phone = excluded.phone;

insert into public.admin_profiles (id, email, full_name, role, is_active)
values
  ('00000000-0009-4000-a000-000000000001', 't009-owner@zz-test.invalid',   'T009 Owner Fictícia',   'owner', true),
  ('00000000-0009-4000-a000-000000000002', 't009-admin@zz-test.invalid',   'T009 Admin Fictícia',   'admin', true),
  ('00000000-0009-4000-a000-000000000003', 't009-staff@zz-test.invalid',   'T009 Staff Fictícia',   'staff', true),
  ('00000000-0009-4000-a000-000000000004', 't009-inativo@zz-test.invalid', 'T009 Inativo Fictício', 'staff', false);

insert into public.products (id, slug, name, price, stock, status)
values
  ('00000000-0009-4000-b000-000000000001', 't009-custo',  'T009 Produto com custo',   50, 10, 'ativo'),
  ('00000000-0009-4000-b000-000000000002', 't009-hist',   'T009 Produto com pedidos', 50, 10, 'ativo'),
  ('00000000-0009-4000-b000-000000000003', 't009-edicao', 'T009 Produto edição',      50, 10, 'ativo');

insert into public.product_costs (product_id, cost_price)
values ('00000000-0009-4000-b000-000000000001', 12.34);

insert into public.orders (id, profile_id, order_number, status, payment_status, payment_method,
                           subtotal, discount, shipping, total, customer_name, customer_email)
values
  ('00000000-0009-4000-c000-000000000001', null, 'T009-01', 'pending', 'pending', null,  100, 0, 0, 100, 'T009 Pedido', 't009-pedido@zz-test.invalid'),
  ('00000000-0009-4000-c000-000000000002', null, 'T009-02', 'pending', 'pending', null,  100, 0, 0, 100, 'T009 Pedido', 't009-pedido@zz-test.invalid'),
  ('00000000-0009-4000-c000-000000000003', null, 'T009-03', 'pending', 'pending', 'pix', 100, 0, 0, 100, 'T009 Pedido', 't009-pedido@zz-test.invalid'),
  ('00000000-0009-4000-c000-000000000004', null, 'T009-04', 'pending', 'pending', 'pix', 100, 0, 0, 100, 'T009 Pedido', 't009-pedido@zz-test.invalid'),
  ('00000000-0009-4000-c000-000000000005', null, 'T009-05', 'pending', 'pending', 'pix', 100, 0, 0, 100, 'T009 Pedido', 't009-pedido@zz-test.invalid'),
  ('00000000-0009-4000-c000-000000000006', null, 'T009-06', 'pending', 'pending', null,  100, 0, 0, 100, 'T009 Pedido', 't009-pedido@zz-test.invalid'),
  ('00000000-0009-4000-c000-000000000007', '00000000-0009-4000-a000-000000000005',
                                                 'T009-07', 'pending', 'pending', null,  100, 0, 0, 100, 'T009 Cliente', 't009-cliente@zz-test.invalid');

insert into public.order_items (order_id, product_id, product_name, unit_price, quantity)
select o.id, '00000000-0009-4000-b000-000000000002', 'T009 Item', 100, 1
  from public.orders o
 where o.id in ('00000000-0009-4000-c000-000000000001', '00000000-0009-4000-c000-000000000002',
                '00000000-0009-4000-c000-000000000003', '00000000-0009-4000-c000-000000000004',
                '00000000-0009-4000-c000-000000000005', '00000000-0009-4000-c000-000000000006',
                '00000000-0009-4000-c000-000000000007');

-- Pedidos 03 e 04 ficam pagos pelo caminho do servidor (sem usuário): o gatilho grava a auditoria.
update public.orders set payment_status = 'paid', paid_at = now()
 where id in ('00000000-0009-4000-c000-000000000003', '00000000-0009-4000-c000-000000000004');

-- Caixa fictício do staff fictício, com movimentação vinculada ao pedido 06.
-- A auditoria do caixa exige auth.uid(): usa o staff fictício só como identidade.
select set_config('request.jwt.claims',
  '{"sub":"00000000-0009-4000-a000-000000000003","role":"authenticated"}', true);
insert into public.cash_registers (id, operator_id, operator_name, opening_amount, opened_by)
values ('00000000-0009-4000-d000-000000000001', '00000000-0009-4000-a000-000000000003',
        'T009 Staff Fictícia', 0, '00000000-0009-4000-a000-000000000003');
insert into public.cash_movements (id, register_id, type, direction, amount, order_id,
                                   payment_method, created_by, operator_name)
values ('00000000-0009-4000-d000-000000000002', '00000000-0009-4000-d000-000000000001',
        'sale_cash', 'in', 100, '00000000-0009-4000-c000-000000000006',
        'cash', '00000000-0009-4000-a000-000000000003', 'T009 Staff Fictícia');
select zz_t009.limpa_claims();

do $$
begin
  if (select count(*) from public.admin_profiles where id::text like '00000000-0009-%') <> 4
     or (select count(*) from public.profiles where id::text like '00000000-0009-%') <> 5
     or (select count(*) from public.orders where order_number like 'T009-%') <> 7
     or (select count(*) from public.order_items i join public.orders o on o.id = i.order_id
          where o.order_number like 'T009-%') <> 7
     or (select count(*) from public.zz_order_payment_log
          where order_id in ('00000000-0009-4000-c000-000000000003', '00000000-0009-4000-c000-000000000004')
            and source = 'server' and reversed_at is null) <> 2
     or (select count(*) from public.cash_movements where order_id = '00000000-0009-4000-c000-000000000006') <> 1 then
    raise exception 'ABORTADO: fixtures fictícias não foram criadas como esperado.';
  end if;
end $$;

-- ---------------------------------------------------------------
-- 3) Limites de valores (como usuário da sessão)
-- ---------------------------------------------------------------
select zz_t009.espera_valor('V1 zz_valor_ok barra NaN, Infinity, negativo e acima do limite',
  $q$select (public.zz_valor_ok('NaN'::numeric) or public.zz_valor_ok('Infinity'::numeric)
             or public.zz_valor_ok(-1) or public.zz_valor_ok(100000000))::text$q$, 'false');
select zz_t009.espera_valor('V2 zz_valor_assinado_ok aceita negativo legítimo e barra NaN/-Infinity',
  $q$select (public.zz_valor_assinado_ok(-350.75) and not public.zz_valor_assinado_ok('NaN'::numeric)
             and not public.zz_valor_assinado_ok('-Infinity'::numeric))::text$q$, 'true');
select zz_t009.espera_erro('V3 preço NaN em produto barrado pela constraint',
  $q$update public.products set price = 'NaN' where id = '00000000-0009-4000-b000-000000000003'$q$,
  '23514', '%zz_products_valores_validos%');

-- ---------------------------------------------------------------
-- 4) VISITANTE (anon, sem login)
-- ---------------------------------------------------------------
select zz_t009.como('anon', null);
select zz_t009.sem_leitura('X1 visitante não lê pedidos',
  $q$select count(*) from public.orders where order_number like 'T009-%'$q$);
select zz_t009.sem_efeito('X2 visitante não altera pedidos',
  $q$update public.orders set total = 0 where order_number like 'T009-%'$q$);
select zz_t009.sem_efeito('X3 visitante não exclui pedidos',
  $q$delete from public.orders where order_number like 'T009-%'$q$);
select zz_t009.espera_erro('X4 visitante não executa staff_register_payment',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000002', 'pix', null)$q$,
  '42501', 'permission denied for function staff_register_payment%');
select zz_t009.espera_erro('X5 visitante não executa staff_search_customers',
  $q$select count(*) from public.staff_search_customers('T009 Cliente')$q$,
  '42501', 'permission denied for function staff_search_customers%');
select zz_t009.espera_erro('X6 visitante não executa admin_reports',
  $q$select public.admin_reports()$q$,
  '42501', 'permission denied for function admin_reports%');
select zz_t009.sem_leitura('X7 visitante não lê custos',
  $q$select count(*) from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001'$q$);
select zz_t009.espera_erro('X8 visitante não lê histórico de pagamentos',
  $q$select count(*) from public.zz_order_payment_log$q$,
  '42501', 'permission denied for table zz_order_payment_log%');
select zz_t009.sem_leitura('X9 visitante não lê perfis de clientes',
  $q$select count(*) from public.profiles where id = '00000000-0009-4000-a000-000000000005'$q$);
select zz_t009.sem_efeito('X10 visitante não edita produtos',
  $q$update public.products set name = 'X10' where id = '00000000-0009-4000-b000-000000000003'$q$);
reset role;
select zz_t009.limpa_claims();

-- ---------------------------------------------------------------
-- 5) FUNCIONÁRIO INATIVO (staff com is_active = false)
-- ---------------------------------------------------------------
select zz_t009.como('authenticated', '00000000-0009-4000-a000-000000000004');
select zz_t009.espera_valor('I1 inativo não lê pedidos',
  $q$select count(*)::text from public.orders where order_number like 'T009-%'$q$, '0');
select zz_t009.espera_linhas('I2 inativo não muda status de pedido',
  $q$update public.orders set status = 'processing' where id = '00000000-0009-4000-c000-000000000002'$q$, 0);
select zz_t009.espera_linhas('I3 inativo não exclui pedido',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000002'$q$, 0);
select zz_t009.espera_erro('I4 inativo não registra pagamento',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000002', 'pix', null)$q$,
  '42501', 'Acesso negado.');
select zz_t009.espera_erro('I5 inativo não busca clientes',
  $q$select count(*) from public.staff_search_customers('T009 Cliente')$q$,
  '42501', 'Acesso negado.');
select zz_t009.espera_erro('I6 inativo sem lista gerencial de clientes',
  $q$select count(*) from public.admin_list_customers()$q$,
  'P0001', 'Acesso restrito a administradores');
select zz_t009.espera_linhas('I7 inativo não edita produtos',
  $q$update public.products set name = 'I7' where id = '00000000-0009-4000-b000-000000000003'$q$, 0);
select zz_t009.espera_valor('I8 inativo não lê custos',
  $q$select count(*)::text from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001'$q$, '0');
reset role;
select zz_t009.limpa_claims();
select zz_t009.espera_valor('I9 pedido 02 intacto após tentativas do inativo',
  $q$select status || '/' || payment_status from public.orders where id = '00000000-0009-4000-c000-000000000002'$q$,
  'pending/pending');

-- ---------------------------------------------------------------
-- 6) CLIENTE
-- ---------------------------------------------------------------
select zz_t009.como('authenticated', '00000000-0009-4000-a000-000000000005');
select zz_t009.espera_valor('C1 cliente lê o próprio pedido',
  $q$select count(*)::text from public.orders where id = '00000000-0009-4000-c000-000000000007'$q$, '1');
select zz_t009.espera_valor('C2 cliente não lê pedidos de outros',
  $q$select count(*)::text from public.orders
      where order_number like 'T009-%' and id <> '00000000-0009-4000-c000-000000000007'$q$, '0');
select zz_t009.espera_linhas('C3 cliente não altera o próprio pedido',
  $q$update public.orders set total = 0, payment_status = 'paid', status = 'delivered'
      where id = '00000000-0009-4000-c000-000000000007'$q$, 0);
select zz_t009.espera_linhas('C4 cliente não exclui o próprio pedido',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000007'$q$, 0);
select zz_t009.espera_erro('C5 cliente não registra pagamento',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000007', 'pix', null)$q$,
  '42501', 'Acesso negado.');
select zz_t009.espera_erro('C6 cliente não busca clientes',
  $q$select count(*) from public.staff_search_customers('T009 Cliente')$q$,
  '42501', 'Acesso negado.');
select zz_t009.espera_erro('C7 cliente sem relatórios',
  $q$select public.admin_reports()$q$, 'P0001', 'Acesso restrito a administradores');
select zz_t009.espera_valor('C8 cliente não lê custos',
  $q$select count(*)::text from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001'$q$, '0');
reset role;
select zz_t009.limpa_claims();
select zz_t009.espera_valor('C9 pedido do cliente intacto',
  $q$select total || '/' || payment_status || '/' || status from public.orders
      where id = '00000000-0009-4000-c000-000000000007'$q$, '100.00/pending/pending');

-- ---------------------------------------------------------------
-- 7) STAFF ATIVO
-- ---------------------------------------------------------------
select zz_t009.como('authenticated', '00000000-0009-4000-a000-000000000003');
select zz_t009.espera_valor('S0 staff lê pedidos (comprovantes)',
  $q$select count(*)::text from public.orders where order_number like 'T009-%'$q$, '7');
select zz_t009.espera_erro('S1 staff não altera total',
  $q$update public.orders set total = total + 1 where id = '00000000-0009-4000-c000-000000000001'$q$,
  '42501', 'Seu perfil só pode alterar o status do pedido.%');
select zz_t009.espera_erro('S2 staff não marca pago direto',
  $q$update public.orders set payment_status = 'paid' where id = '00000000-0009-4000-c000-000000000001'$q$,
  '42501', 'Para marcar o pedido como pago, use%');
select set_config('zz.order_payment_rpc', 'on', true);
select zz_t009.espera_erro('S3 configuração de sessão não contorna o gatilho',
  $q$update public.orders set payment_status = 'paid', paid_at = now()
      where id = '00000000-0009-4000-c000-000000000001'$q$,
  '42501', 'Para marcar o pedido como pago, use%');
select set_config('zz.order_payment_rpc', '', true);
select zz_t009.espera_erro('S4 staff não inclui itens direto',
  $q$insert into public.order_items (order_id, product_name, quantity, unit_price)
     values ('00000000-0009-4000-c000-000000000002', 'T009 S4', 1, 1)$q$,
  '42501', 'new row violates row-level security policy%order_items%');
select zz_t009.espera_erro('S5 staff não pula etapas de status',
  $q$update public.orders set status = 'delivered' where id = '00000000-0009-4000-c000-000000000001'$q$,
  '42501', 'Mudança de status não permitida para o seu perfil (pending para delivered).');
select zz_t009.espera_linhas('S6 staff muda status pending -> processing',
  $q$update public.orders set status = 'processing' where id = '00000000-0009-4000-c000-000000000001'$q$, 1);
select zz_t009.espera_valor('S7 staff registra pagamento pela RPC',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000001', 'cash', 'T009 entrega')->>'ok'$q$,
  'true');
select zz_t009.espera_erro('S8 pagamento duplicado barrado',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000001', 'pix', null)$q$,
  '23505', 'Este pedido já está pago.');
select zz_t009.espera_erro('S9 forma de pagamento inválida barrada',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000002', 'boleto', null)$q$,
  '22023', 'Forma de pagamento inválida.');
select zz_t009.espera_erro('S10 staff não estorna pagamento',
  $q$update public.orders set payment_status = 'pending', paid_at = null
      where id = '00000000-0009-4000-c000-000000000001'$q$,
  '42501', 'Somente a proprietária, logada no painel, pode estornar%');
select zz_t009.espera_erro('S11 staff não cancela pedido pago',
  $q$update public.orders set status = 'canceled' where id = '00000000-0009-4000-c000-000000000004'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa só pode ser cancelado pela gestão.');
select zz_t009.espera_linhas('S12 staff não exclui pedidos',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000002'$q$, 0);
select zz_t009.espera_valor('S13 staff não lê custos',
  $q$select count(*)::text from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001'$q$, '0');
select zz_t009.espera_erro('S14 staff sem relatórios',
  $q$select public.admin_reports()$q$, 'P0001', 'Acesso restrito a administradores');
select zz_t009.espera_erro('S15 staff sem lista gerencial de clientes',
  $q$select count(*) from public.admin_list_customers()$q$, 'P0001', 'Acesso restrito a administradores');
select zz_t009.espera_valor('S16 staff não lê perfil completo do cliente',
  $q$select count(*)::text from public.profiles where id = '00000000-0009-4000-a000-000000000005'$q$, '0');
select zz_t009.espera_valor('S17 busca com 1 caractere não retorna dados',
  $q$select count(*)::text from public.staff_search_customers('T')$q$, '0');
select zz_t009.espera_valor('S18 busca encontra o cliente fictício',
  $q$select count(*)::text from public.staff_search_customers('T009 Cliente')
      where id = '00000000-0009-4000-a000-000000000005' and phone = '38999000905'$q$, '1');
select zz_t009.espera_valor('S19 curinga % é tratado como texto na busca',
  $q$select count(*)::text from public.staff_search_customers('%%')
      where id::text like '00000000-0009-%'$q$, '0');
select zz_t009.espera_linhas('S20 staff não edita produtos',
  $q$update public.products set name = 'S20' where id = '00000000-0009-4000-b000-000000000003'$q$, 0);
select zz_t009.espera_valor('S21 staff não lê histórico de pagamentos',
  $q$select count(*)::text from public.zz_order_payment_log
      where order_id = '00000000-0009-4000-c000-000000000001'$q$, '0');
reset role;
select zz_t009.limpa_claims();
select zz_t009.espera_valor('S22 RPC gravou pagamento e auditoria do staff',
  $q$select (o.payment_status = 'paid' and o.paid_at is not null and o.payment_method = 'cash'
             and o.status = 'processing'
             and (select count(*) from public.zz_order_payment_log l
                   where l.order_id = o.id and l.reversed_at is null and l.source = 'rpc'
                     and l.registered_by = '00000000-0009-4000-a000-000000000003'
                     and l.xact_id is not null and l.amount = o.total) = 1)::text
       from public.orders o where o.id = '00000000-0009-4000-c000-000000000001'$q$, 'true');
select zz_t009.espera_valor('S23 pedidos 02 e 04 intactos e produto sem alteração',
  $q$select ((select status || '/' || payment_status from public.orders
               where id = '00000000-0009-4000-c000-000000000002') = 'pending/pending'
         and (select status || '/' || payment_status from public.orders
               where id = '00000000-0009-4000-c000-000000000004') = 'pending/paid'
         and (select count(*) from public.order_items
               where order_id = '00000000-0009-4000-c000-000000000002') = 1
         and (select name from public.products
               where id = '00000000-0009-4000-b000-000000000003') = 'T009 Produto edição')::text$q$, 'true');

-- ---------------------------------------------------------------
-- 8) ADMIN ATIVO
-- ---------------------------------------------------------------
select zz_t009.como('authenticated', '00000000-0009-4000-a000-000000000002');
select zz_t009.espera_erro('A1 admin não altera valor de pedido pago',
  $q$update public.orders set total = 1 where id = '00000000-0009-4000-c000-000000000003'$q$,
  '42501', 'Pedido pago: valores e forma de pagamento não podem ser alterados.');
select zz_t009.espera_erro('A2 admin não estorna pagamento',
  $q$update public.orders set payment_status = 'pending', paid_at = null
      where id = '00000000-0009-4000-c000-000000000003'$q$,
  '42501', 'Somente a proprietária, logada no painel, pode estornar%');
select zz_t009.espera_linhas('A3 admin edita pedido pendente não vinculado',
  $q$update public.orders set notes = 'T009 A3' where id = '00000000-0009-4000-c000-000000000002'$q$, 1);
select zz_t009.espera_valor('A4 admin não lê custos',
  $q$select count(*)::text from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001'$q$, '0');
select zz_t009.espera_linhas('A5 admin não sobrescreve custos',
  $q$update public.product_costs set cost_price = 0 where product_id = '00000000-0009-4000-b000-000000000001'$q$, 0);
select zz_t009.espera_erro('A6 admin não apaga custos por cascata ao excluir produto',
  $q$delete from public.products where id = '00000000-0009-4000-b000-000000000001'$q$,
  '42501', 'Este produto tem custos cadastrados.%');
select zz_t009.espera_erro('A7 produto com histórico de pedidos não é excluído',
  $q$delete from public.products where id = '00000000-0009-4000-b000-000000000002'$q$,
  '42501', 'Este item aparece em pedidos e não pode ser excluído.%');
select zz_t009.espera_linhas('A8 admin edita produto',
  $q$update public.products set name = 'T009 A8' where id = '00000000-0009-4000-b000-000000000003'$q$, 1);
select zz_t009.espera_valor('A9 admin acessa a lista de clientes',
  $q$select count(*)::text from public.admin_list_customers() where id = '00000000-0009-4000-a000-000000000005'$q$, '1');
select zz_t009.espera_valor('A10 admin lê perfil do cliente',
  $q$select count(*)::text from public.profiles where id = '00000000-0009-4000-a000-000000000005'$q$, '1');
select zz_t009.espera_erro('A11 admin sem relatórios',
  $q$select public.admin_reports()$q$, 'P0001', 'Acesso restrito a administradores');
select zz_t009.espera_linhas('A12 admin não exclui pedidos',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000002'$q$, 0);
select zz_t009.espera_erro('A13 admin não marca pago sem a RPC',
  $q$update public.orders set payment_status = 'paid', paid_at = now()
      where id = '00000000-0009-4000-c000-000000000002'$q$,
  '42501', 'Para marcar o pedido como pago, use%');
select zz_t009.espera_erro('A14 itens de pedido pago travados (quantidade)',
  $q$update public.order_items set quantity = quantity + 1 where order_id = '00000000-0009-4000-c000-000000000003'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_erro('A15 itens de pedido pago travados (preço, produto)',
  $q$update public.order_items set unit_price = 0, product_id = null
      where order_id = '00000000-0009-4000-c000-000000000003'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_erro('A16 não inclui item em pedido pago',
  $q$insert into public.order_items (order_id, product_name, quantity, unit_price)
     values ('00000000-0009-4000-c000-000000000003', 'T009 A16', 1, 1)$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_linhas('A17 admin edita itens de pedido pendente não vinculado',
  $q$update public.order_items set quantity = quantity + 1 where order_id = '00000000-0009-4000-c000-000000000002'$q$, 1);
select zz_t009.espera_valor('A18 admin não lê histórico de pagamentos',
  $q$select count(*)::text from public.zz_order_payment_log
      where order_id = '00000000-0009-4000-c000-000000000003'$q$, '0');
reset role;
select zz_t009.limpa_claims();
select zz_t009.espera_valor('A19 custos e pedido pago intactos após tentativas do admin',
  $q$select ((select cost_price from public.product_costs
               where product_id = '00000000-0009-4000-b000-000000000001') = 12.34
         and (select count(*) from public.products where id in
               ('00000000-0009-4000-b000-000000000001', '00000000-0009-4000-b000-000000000002')) = 2
         and (select total || '/' || payment_status from public.orders
               where id = '00000000-0009-4000-c000-000000000003') = '100.00/paid'
         and (select string_agg(quantity || ':' || unit_price, ',') from public.order_items
               where order_id = '00000000-0009-4000-c000-000000000003') = '1:100.00'
         and (select notes from public.orders where id = '00000000-0009-4000-c000-000000000002') = 'T009 A3')::text$q$,
  'true');

-- ---------------------------------------------------------------
-- 9) OWNER
-- ---------------------------------------------------------------
select zz_t009.como('authenticated', '00000000-0009-4000-a000-000000000001');
select zz_t009.espera_erro('O1 owner não exclui pedido pago',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000003'$q$,
  '42501', 'Pedido pago ou em andamento não pode ser excluído.%');
select zz_t009.espera_erro('O2 pedido vinculado ao caixa não é excluído',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000006'$q$,
  '42501', 'Este pedido está vinculado a um caixa e não pode ser excluído.%');
select zz_t009.espera_erro('O3 pagamento em pedido vinculado ao caixa barrado',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000006', 'cash', null)$q$,
  '42501', 'Pedido vinculado ao caixa: o pagamento deve ser tratado no caixa.');
select zz_t009.espera_erro('O4 valores de pedido vinculado ao caixa travados',
  $q$update public.orders set total = total + 1 where id = '00000000-0009-4000-c000-000000000006'$q$,
  '42501', 'Pedido vinculado ao caixa: valores e pagamento não podem ser alterados.');
select zz_t009.espera_linhas('O5 owner estorna pagamento não vinculado ao caixa',
  $q$update public.orders set payment_status = 'pending', paid_at = null
      where id = '00000000-0009-4000-c000-000000000003'$q$, 1);
select zz_t009.espera_valor('O6 estorno marca o registro de pagamento sem apagá-lo',
  $q$select count(*) filter (where reversed_at is not null
                              and reversed_by = '00000000-0009-4000-a000-000000000001')
          || '/' || count(*) filter (where reversed_at is null)
       from public.zz_order_payment_log where order_id = '00000000-0009-4000-c000-000000000003'$q$, '1/0');
select zz_t009.espera_valor('O7 owner registra novo recebimento após estorno',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000003', 'pix', 'T009 novo')->>'ok'$q$,
  'true');
select zz_t009.espera_erro('O8 novo recebimento duplicado barrado',
  $q$select public.staff_register_payment('00000000-0009-4000-c000-000000000003', 'pix', null)$q$,
  '23505', 'Este pedido já está pago.');
select zz_t009.espera_erro('O9 nem o owner exclui itens de pedido pago',
  $q$delete from public.order_items where order_id = '00000000-0009-4000-c000-000000000003'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_valor('O10 owner lê o histórico; registro da RPC tem usuário e transação',
  $q$select count(*) || '/' || count(*) filter (where reversed_at is null and source = 'rpc'
                    and registered_by = '00000000-0009-4000-a000-000000000001' and xact_id is not null)
       from public.zz_order_payment_log where order_id = '00000000-0009-4000-c000-000000000003'$q$, '2/1');
select zz_t009.espera_erro('O11 nem o owner marca pago sem a RPC',
  $q$update public.orders set payment_status = 'paid', paid_at = now()
      where id = '00000000-0009-4000-c000-000000000002'$q$,
  '42501', 'Para marcar o pedido como pago, use%');
select zz_t009.espera_valor('O12 owner lê custos',
  $q$select count(*)::text from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001'$q$, '1');
select zz_t009.espera_linhas('O13 owner exclui pedido pendente sem vínculo',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000002'$q$, 1);
select zz_t009.espera_linhas('O14 owner exclui produto com custos',
  $q$delete from public.products where id = '00000000-0009-4000-b000-000000000001'$q$, 1);
reset role;
select zz_t009.limpa_claims();
select zz_t009.espera_valor('O15 exclusões do owner removeram pedido, itens e custos',
  $q$select ((select count(*) from public.orders where id = '00000000-0009-4000-c000-000000000002') = 0
         and (select count(*) from public.order_items where order_id = '00000000-0009-4000-c000-000000000002') = 0
         and (select count(*) from public.product_costs where product_id = '00000000-0009-4000-b000-000000000001') = 0
         and (select count(*) from public.orders where id in
               ('00000000-0009-4000-c000-000000000003', '00000000-0009-4000-c000-000000000006')) = 2
         and (select total from public.orders where id = '00000000-0009-4000-c000-000000000006') = 100)::text$q$,
  'true');

-- ---------------------------------------------------------------
-- 10) SERVIDOR (service_role, auth.uid() nulo: webhook / rotas de servidor)
-- ---------------------------------------------------------------
select zz_t009.como('service_role', null);
select zz_t009.espera_valor('R0 auth.uid() é nulo no servidor',
  $q$select (auth.uid() is null)::text$q$, 'true');
select zz_t009.espera_linhas('R1 servidor marca pago',
  $q$update public.orders set payment_status = 'paid', paid_at = now(), payment_reference = 'mp-t009'
      where id = '00000000-0009-4000-c000-000000000005' and payment_status = 'pending'$q$, 1);
select zz_t009.espera_valor('R2 gatilho grava a auditoria do servidor',
  $q$select count(*)::text from public.zz_order_payment_log
      where order_id = '00000000-0009-4000-c000-000000000005' and reversed_at is null
        and source = 'server' and registered_by is null and payment_reference = 'mp-t009'
        and amount = 100$q$, '1');
select zz_t009.espera_erro('R3 servidor não altera valor de pedido pago',
  $q$update public.orders set total = total + 1 where id = '00000000-0009-4000-c000-000000000005'$q$,
  '42501', 'Pedido pago: valores e forma de pagamento não podem ser alterados.');
select zz_t009.espera_erro('R4 servidor não estorna pagamento',
  $q$update public.orders set payment_status = 'pending', paid_at = null
      where id = '00000000-0009-4000-c000-000000000005'$q$,
  '42501', 'Somente a proprietária, logada no painel, pode estornar%');
select zz_t009.espera_erro('R5 servidor não altera itens de pedido pago',
  $q$update public.order_items set quantity = quantity + 1 where order_id = '00000000-0009-4000-c000-000000000005'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_erro('R6 servidor não exclui itens de pedido pago',
  $q$delete from public.order_items where order_id = '00000000-0009-4000-c000-000000000005'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_linhas('R7 servidor atualiza status de pedido pago',
  $q$update public.orders set status = 'processing' where id = '00000000-0009-4000-c000-000000000005'$q$, 1);
select zz_t009.espera_erro('R8 servidor não altera valores de pedido vinculado ao caixa',
  $q$update public.orders set total = total + 1 where id = '00000000-0009-4000-c000-000000000006'$q$,
  '42501', 'Pedido vinculado ao caixa: valores e pagamento não podem ser alterados.');
select zz_t009.espera_erro('R9 servidor não muda pagamento de pedido vinculado ao caixa',
  $q$update public.orders set payment_status = 'paid', paid_at = now()
      where id = '00000000-0009-4000-c000-000000000006'$q$,
  '42501', 'Pedido vinculado ao caixa: valores e pagamento não podem ser alterados.');
select zz_t009.espera_erro('R10 servidor não exclui itens de pedido vinculado ao caixa',
  $q$delete from public.order_items where order_id = '00000000-0009-4000-c000-000000000006'$q$,
  '42501', 'Pedido pago ou vinculado ao caixa: os itens não podem ser incluídos, alterados ou excluídos.');
select zz_t009.espera_erro('R11 servidor não exclui pedido vinculado ao caixa',
  $q$delete from public.orders where id = '00000000-0009-4000-c000-000000000006'$q$,
  '42501', 'Este pedido está vinculado a um caixa e não pode ser excluído.%');
reset role;
select zz_t009.limpa_claims();

-- ---------------------------------------------------------------
-- 11) Resultado. SEMPRE termina em exceção: a transação inteira é desfeita.
-- ---------------------------------------------------------------
do $$
declare
  c_esperado constant int := 101;
  v_total int; v_falhas int; v_txt text;
begin
  select count(*), count(*) filter (where not ok) into v_total, v_falhas from zz_t009.resultados;
  select string_agg(case when ok then 'OK     ' || teste
                         else 'FALHOU ' || teste || ' -> ' || detalhe end, E'\n' order by id)
    into v_txt from zz_t009.resultados;
  raise exception E'RESULTADO_009 % | % de % testes OK | % falha(s) | esperados %\n%\n(transação desfeita: nenhuma alteração mantida)',
    case when v_falhas = 0 and v_total = c_esperado then 'APROVADO' else 'REPROVADO' end,
    v_total - v_falhas, v_total, v_falhas, c_esperado, coalesce(v_txt, '(nenhum teste registrado)');
end $$;

rollback;
