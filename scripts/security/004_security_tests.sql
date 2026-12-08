-- =============================================================================
-- Zig Zag Baby - 004 Testes de segurança (transacionais)
-- -----------------------------------------------------------------------------
-- NUNCA EXECUTAR EM PRODUÇÃO. Rodar somente pelo run_isolated_tests.sh, num
-- banco local do Supabase CLI (Docker, gratuito) - ver LEIA-ME.md.
--
-- Este arquivo roda numa única transação e termina com ROLLBACK:
--   * fixtures (usuários, funcionários, produtos, variações, cupons) fictícias;
--   * cada teste confere o SQLSTATE e a mensagem esperados, o número de linhas
--     afetadas e os valores gravados; qualquer outro erro conta como FALHA;
--   * cada cenário usa telefone e estoque próprios, para que uma validação
--     anterior (limite por telefone, estoque, quantidade) não mascare o que
--     está sendo testado;
--   * ao final, lista os resultados e aborta com erro se houver FALHA.
-- O ROLLBACK desfaz linhas e esquemas, mas NÃO desfaz o avanço de sequências
-- (order_number_seq, ids bigserial) - irrelevante no banco isolado.
--
-- NÃO cobertos aqui (exigem sessões independentes): última unidade disputada
-- por dois clientes, mesma chave de idempotência em paralelo e cupom com
-- limite usado em paralelo -> 005_concurrency_tests.sh.
-- Aplicação/reversão/reaplicação -> run_isolated_tests.sh.
--
-- Pré-requisitos: 002 aplicada. A seção 003 roda se a 003 estiver aplicada;
-- caso contrário, os itens aparecem como SKIP.
-- =============================================================================

\set ON_ERROR_STOP on

begin;

-- -----------------------------------------------------------------------------
-- Guarda: só roda em banco isolado
-- -----------------------------------------------------------------------------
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
  if zz_backup.open_run('002') is null then
    raise exception 'A migração 002 não está aplicada neste banco.';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- Infraestrutura de testes
-- -----------------------------------------------------------------------------
create schema zz_test;
create table zz_test.results (
  id serial primary key,
  label text not null,
  status text not null check (status in ('PASS', 'FAIL', 'SKIP')),
  detail text
);
create table zz_test.vars (k text primary key, v jsonb);

create function zz_test.record(p_label text, p_ok boolean, p_detail text default null)
returns void language sql security definer set search_path = '' as $$
  insert into zz_test.results (label, status, detail)
  values (p_label, case when coalesce(p_ok, false) then 'PASS' else 'FAIL' end, p_detail);
$$;
create function zz_test.skip(p_label text, p_detail text)
returns void language sql security definer set search_path = '' as $$
  insert into zz_test.results (label, status, detail) values (p_label, 'SKIP', p_detail);
$$;
create function zz_test.put(p_k text, p_v jsonb)
returns void language sql security definer set search_path = '' as $$
  insert into zz_test.vars values (p_k, p_v) on conflict (k) do update set v = excluded.v;
$$;
create function zz_test.get(p_k text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select v from zz_test.vars where k = p_k;
$$;
create function zz_test.check(p_label text, p_ok boolean, p_detail text default null)
returns void language sql as $$ select zz_test.record(p_label, p_ok, p_detail); $$;

-- Executa p_sql e exige o erro exato (SQLSTATE + mensagem LIKE).
create function zz_test.expect_error(p_label text, p_sql text, p_state text, p_like text)
returns void language plpgsql as $$
declare v_state text; v_msg text;
begin
  begin
    execute p_sql;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform zz_test.record(p_label, v_state = p_state and v_msg like p_like,
                           format('esperado %s "%s"; obtido %s "%s"', p_state, p_like, v_state, v_msg));
    return;
  end;
  perform zz_test.record(p_label, false, 'nenhum erro foi lançado');
end $$;

-- Executa p_sql e exige exatamente p_n linhas afetadas/retornadas.
create function zz_test.expect_rows(p_label text, p_sql text, p_n int)
returns void language plpgsql as $$
declare v_n int; v_state text; v_msg text;
begin
  execute p_sql;
  get diagnostics v_n = row_count;
  perform zz_test.record(p_label, v_n = p_n, format('esperado %s linha(s); obtido %s', p_n, v_n));
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  perform zz_test.record(p_label, false, format('erro inesperado %s "%s"', v_state, v_msg));
end $$;

-- Executa p_sql (que retorna jsonb); registra FALHA se lançar erro.
create function zz_test.try_json(p_label text, p_sql text)
returns jsonb language plpgsql as $$
declare v jsonb; v_state text; v_msg text;
begin
  execute p_sql into v;
  perform zz_test.record(p_label, v is not null, 'sem erro');
  return v;
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  perform zz_test.record(p_label, false, format('erro inesperado %s "%s"', v_state, v_msg));
  return null;
end $$;

create function zz_test.login(p_uid uuid)
returns void language sql as $$
  select set_config('request.jwt.claims',
                    json_build_object('sub', p_uid, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_uid::text, true),
         set_config('request.jwt.claim.role', 'authenticated', true);
$$;
create function zz_test.logout()
returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true),
         set_config('request.jwt.claim.sub', '', true),
         set_config('request.jwt.claim.role', 'anon', true);
$$;

create function zz_test.item(p_pid uuid, p_qty int, p_size text default 'Único',
                             p_color text default 'Único', p_vid uuid default null)
returns jsonb language sql immutable as $$
  select jsonb_build_object('product_id', p_pid, 'variant_id', p_vid, 'size', p_size,
                            'color', p_color, 'quantity', p_qty);
$$;

-- Chamada válida do checkout (dados fictícios, valores aceitos pelo site).
create function zz_test.co(
  p_phone text, p_items jsonb, p_payment text default 'cash', p_delivery text default 'today',
  p_coupon text default null, p_key uuid default null, p_gift boolean default false,
  p_profile uuid default null)
returns jsonb language sql as $$
  select public.create_order(
    jsonb_build_object('name', 'Maria Teste', 'email', 'maria@zz-test.invalid', 'phone', p_phone, 'cpf', ''),
    case when p_delivery = 'pickup' then null else jsonb_build_object(
      'cep', '35790-000', 'street', 'Rua das Flores', 'number', '120', 'complement', '',
      'district', 'Centro', 'city', 'Curvelo', 'state', 'MG') end,
    p_items, p_payment, p_delivery, p_gift, null, p_profile, p_coupon, p_key);
$$;

grant usage on schema zz_test to anon, authenticated;
grant execute on all functions in schema zz_test to anon, authenticated;

-- -----------------------------------------------------------------------------
-- Fixtures (fictícias)
-- owner1 ...a001 | owner2 ...a002 | staff ativo ...a003 | staff inativo ...a004
-- cliente ...a005 | cliente2 ...a006 | futuro funcionário ...a007
-- -----------------------------------------------------------------------------
insert into auth.users (id, instance_id, aud, role, email, encrypted_password,
                        email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
select ('00000000-0000-4000-a000-00000000000' || n)::uuid, '00000000-0000-0000-0000-000000000000',
       'authenticated', 'authenticated', 'u' || n || '@zz-test.invalid', '',
       now(), '{}'::jsonb, jsonb_build_object('full_name', 'Usuário Teste ' || n), now(), now()
from generate_series(1, 7) n;

-- Cargo de funcionário: primeiro valor aceito pelas restrições da tabela.
do $$
declare v_role text; v_ok boolean := false;
begin
  insert into public.admin_profiles (id, email, full_name, role, is_active) values
    ('00000000-0000-4000-a000-000000000001', 'u1@zz-test.invalid', 'Dona Um', 'owner', true),
    ('00000000-0000-4000-a000-000000000002', 'u2@zz-test.invalid', 'Dona Dois', 'owner', true);
  foreach v_role in array array['staff', 'admin', 'employee', 'cashier', 'manager', 'funcionario', 'vendedor']
  loop
    begin
      insert into public.admin_profiles (id, email, full_name, role, is_active) values
        ('00000000-0000-4000-a000-000000000003', 'u3@zz-test.invalid', 'Func Ativo', v_role, true),
        ('00000000-0000-4000-a000-000000000004', 'u4@zz-test.invalid', 'Func Inativo', v_role, false);
      v_ok := true;
      perform zz_test.put('staff_role', to_jsonb(v_role));
      exit;
    exception when check_violation or invalid_text_representation then
      null;
    end;
  end loop;
  if not v_ok then
    raise exception 'Nenhum cargo de funcionário aceito; ajuste a lista no 004.';
  end if;
end $$;

-- P1 sem variação, cores Azul/Rosa | P2 variações P e M sem cor | P3 duas
-- variações G (Azul e Rosa) | P4 com promoção | P5 inativo
insert into public.products (id, slug, name, color, price, pix_price, promo_price, stock, status) values
  ('00000000-0000-4000-b000-000000000001', 'zz-test-p1', 'Body Teste', 'Azul, Rosa', 100, 90, null, 500, 'ativo'),
  ('00000000-0000-4000-b000-000000000002', 'zz-test-p2', 'Macacão Teste', null, 50, null, null, 500, 'ativo'),
  ('00000000-0000-4000-b000-000000000003', 'zz-test-p3', 'Conjunto Teste', 'Azul, Rosa', 70, null, null, 500, 'ativo'),
  ('00000000-0000-4000-b000-000000000004', 'zz-test-p4', 'Vestido Teste', null, 100, null, 80, 500, 'ativo'),
  ('00000000-0000-4000-b000-000000000005', 'zz-test-p5', 'Inativo Teste', null, 30, null, null, 500, 'inativo');

insert into public.product_variants (id, product_id, size, color, stock) values
  ('00000000-0000-4000-c000-000000000021', '00000000-0000-4000-b000-000000000002', 'P', null, 10),
  ('00000000-0000-4000-c000-000000000022', '00000000-0000-4000-b000-000000000002', 'M', null, 100),
  ('00000000-0000-4000-c000-000000000031', '00000000-0000-4000-b000-000000000003', 'G', 'Azul', 100),
  ('00000000-0000-4000-c000-000000000032', '00000000-0000-4000-b000-000000000003', 'G', 'Rosa', 100);

insert into public.coupons (code, discount_type, discount_value, min_order, max_uses, used_count, is_active, expires_at) values
  ('ZZTEST10', 'percent', 10, 0, null, 0, true, null),
  ('ZZTESTFIX', 'fixed', 30, 200, null, 0, true, null),
  ('ZZTESTOFF', 'percent', 10, 0, null, 0, false, null);

-- =============================================================================
-- A. Estrutura e permissões efetivas (inclui herança via PUBLIC)
-- =============================================================================
select zz_test.check('A1 nenhuma política antiga em admin_profiles/orders/order_items',
  not exists (select 1 from pg_policies where schemaname = 'public'
              and tablename in ('admin_profiles', 'orders', 'order_items') and policyname not like 'zz\_%'),
  (select string_agg(tablename || '.' || policyname, ', ') from pg_policies where schemaname = 'public'
     and tablename in ('admin_profiles', 'orders', 'order_items') and policyname not like 'zz\_%'));

select zz_test.check('A2 escrita em orders/order_items só com is_admin()',
  not exists (select 1 from pg_policies where schemaname = 'public' and tablename in ('orders', 'order_items')
              and cmd <> 'SELECT' and coalesce(qual, '') || coalesce(with_check, '') not like '%is_admin()%'));

select zz_test.check('A3 get_orders_by_email sem EXECUTE para anon/authenticated',
  not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname = 'get_orders_by_email'
                and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))));
select zz_test.check('A4 increment_coupon_usage sem EXECUTE para anon/authenticated',
  not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname = 'increment_coupon_usage'
                and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))));
select zz_test.check('A5 create_order e validate_coupon executáveis por anon',
  has_function_privilege('anon', 'public.create_order(jsonb,jsonb,jsonb,text,text,boolean,text,uuid,text,uuid)', 'execute')
  and has_function_privilege('anon', 'public.validate_coupon(text,numeric)', 'execute'));
select zz_test.check('A6 claim_guest_order: não anon, sim authenticated',
  not has_function_privilege('anon', 'public.claim_guest_order(text,text)', 'execute')
  and has_function_privilege('authenticated', 'public.claim_guest_order(text,text)', 'execute'));
select zz_test.check('A7 zz_private e zz_backup sem USAGE para anon/authenticated',
  not has_schema_privilege('anon', 'zz_private', 'usage') and not has_schema_privilege('authenticated', 'zz_private', 'usage')
  and not has_schema_privilege('anon', 'zz_backup', 'usage') and not has_schema_privilege('authenticated', 'zz_backup', 'usage'));
select zz_test.check('A8 toda função SECURITY DEFINER de public tem search_path fixo',
  not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.prosecdef
                and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')),
  (select string_agg(p.proname, ', ') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prosecdef
       and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')));
select zz_test.check('A9 RPCs administrativas checam is_admin/is_owner/is_cash_operator',
  not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.prosecdef
                and (p.proname like 'admin\_%' or p.proname = 'list_cash_operators')
                and p.prosrc !~ '(is_admin|is_owner|is_cash_operator)\(\)'),
  (select string_agg(p.proname, ', ') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prosecdef and (p.proname like 'admin\_%' or p.proname = 'list_cash_operators')
       and p.prosrc !~ '(is_admin|is_owner|is_cash_operator)\(\)'));
select zz_test.check('A10 orders sem colunas de segredo (idempotency_key/claim_code_hash)',
  not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders'
              and column_name in ('idempotency_key', 'claim_code_hash')));

-- =============================================================================
-- B. Funcionários
-- =============================================================================
-- B.1 funcionário ATIVO
select zz_test.login('00000000-0000-4000-a000-000000000003');
set local role authenticated;
select zz_test.expect_rows('B1 ativo altera o próprio nome',
  $q$update public.admin_profiles set full_name = 'Func Renomeado' where id = '00000000-0000-4000-a000-000000000003'$q$, 1);
select zz_test.expect_error('B2 ativo não altera o próprio cargo',
  $q$update public.admin_profiles set role = 'owner' where id = '00000000-0000-4000-a000-000000000003'$q$,
  '42501', 'Funcionários só podem alterar o próprio nome.');
select zz_test.expect_error('B3 ativo não se desativa/altera status',
  $q$update public.admin_profiles set is_active = false where id = '00000000-0000-4000-a000-000000000003'$q$,
  '42501', 'Funcionários só podem alterar o próprio nome.');
select zz_test.expect_error('B4 ativo não altera o próprio e-mail',
  $q$update public.admin_profiles set email = 'outro@zz-test.invalid' where id = '00000000-0000-4000-a000-000000000003'$q$,
  '42501', 'Funcionários só podem alterar o próprio nome.');
select zz_test.expect_rows('B5 ativo não altera outro perfil (0 linhas)',
  $q$update public.admin_profiles set full_name = 'Hack' where id = '00000000-0000-4000-a000-000000000001'$q$, 0);
select zz_test.expect_error('B6 ativo não cria perfil administrativo',
  $q$insert into public.admin_profiles (id, email, full_name, role, is_active)
     values ('00000000-0000-4000-a000-000000000007', 'u7@zz-test.invalid', 'Novo', 'owner', true)$q$,
  '42501', 'Somente o proprietário pode cadastrar funcionários.');
select zz_test.expect_rows('B7 ativo não exclui proprietário (0 linhas)',
  $q$delete from public.admin_profiles where id = '00000000-0000-4000-a000-000000000001'$q$, 0);
reset role;
select zz_test.check('B8 valores gravados do ativo',
  (select full_name = 'Func Renomeado' and role = zz_test.get('staff_role') #>> '{}' and is_active
          and email = 'u3@zz-test.invalid'
     from public.admin_profiles where id = '00000000-0000-4000-a000-000000000003')
  and (select full_name = 'Dona Um' from public.admin_profiles where id = '00000000-0000-4000-a000-000000000001')
  and not exists (select 1 from public.admin_profiles where id = '00000000-0000-4000-a000-000000000007'));

-- B.2 funcionário DESATIVADO
select zz_test.login('00000000-0000-4000-a000-000000000004');
set local role authenticated;
select zz_test.expect_rows('B9 desativado não altera o próprio nome (0 linhas)',
  $q$update public.admin_profiles set full_name = 'X' where id = '00000000-0000-4000-a000-000000000004'$q$, 0);
select zz_test.expect_rows('B10 desativado não se reativa (0 linhas)',
  $q$update public.admin_profiles set is_active = true where id = '00000000-0000-4000-a000-000000000004'$q$, 0);
select zz_test.expect_rows('B11 desativado não lê perfis', $q$select 1 from public.admin_profiles$q$, 0);
reset role;
select zz_test.check('B12 desativado continua desativado e com o mesmo nome',
  (select not is_active and full_name = 'Func Inativo' from public.admin_profiles
    where id = '00000000-0000-4000-a000-000000000004'));

-- B.3 cliente comum
select zz_test.login('00000000-0000-4000-a000-000000000005');
set local role authenticated;
select zz_test.expect_rows('B13 cliente não lê admin_profiles', $q$select 1 from public.admin_profiles$q$, 0);
select zz_test.expect_error('B14 cliente não se cadastra como funcionário',
  $q$insert into public.admin_profiles (id, email, full_name, role, is_active)
     values ('00000000-0000-4000-a000-000000000005', 'u5@zz-test.invalid', 'Cliente', 'owner', true)$q$,
  '42501', 'Somente o proprietário pode cadastrar funcionários.');
reset role;

-- B.4 proprietário legítimo
select zz_test.login('00000000-0000-4000-a000-000000000001');
set local role authenticated;
select zz_test.expect_rows('B15 proprietário altera nome de funcionário',
  $q$update public.admin_profiles set full_name = 'Func Pela Dona' where id = '00000000-0000-4000-a000-000000000003'$q$, 1);
select zz_test.expect_rows('B16 proprietário desativa funcionário',
  $q$update public.admin_profiles set is_active = false where id = '00000000-0000-4000-a000-000000000003'$q$, 1);
select zz_test.expect_rows('B17 proprietário reativa funcionário',
  $q$update public.admin_profiles set is_active = true where id = '00000000-0000-4000-a000-000000000003'$q$, 1);
select zz_test.expect_rows('B18 proprietário cadastra funcionário',
  format($q$insert into public.admin_profiles (id, email, full_name, role, is_active)
            values ('00000000-0000-4000-a000-000000000007', 'u7@zz-test.invalid', 'Novo Func', %L, true)$q$,
         zz_test.get('staff_role') #>> '{}'), 1);
select zz_test.expect_rows('B19 proprietário exclui funcionário',
  $q$delete from public.admin_profiles where id = '00000000-0000-4000-a000-000000000007'$q$, 1);
select zz_test.expect_rows('B20 proprietário desativa a outra proprietária',
  $q$update public.admin_profiles set is_active = false where id = '00000000-0000-4000-a000-000000000002'$q$, 1);
select zz_test.expect_error('B21 último proprietário não se desativa',
  $q$update public.admin_profiles set is_active = false where id = '00000000-0000-4000-a000-000000000001'$q$,
  '42501', 'A loja precisa de pelo menos um proprietário ativo.');
select zz_test.expect_error('B22 último proprietário não deixa de ser owner',
  format($q$update public.admin_profiles set role = %L where id = '00000000-0000-4000-a000-000000000001'$q$,
         zz_test.get('staff_role') #>> '{}'),
  '42501', 'A loja precisa de pelo menos um proprietário ativo.');
select zz_test.expect_error('B23 último proprietário não se exclui',
  $q$delete from public.admin_profiles where id = '00000000-0000-4000-a000-000000000001'$q$,
  '42501', 'A loja precisa de pelo menos um proprietário ativo.');
reset role;
select zz_test.expect_error('B24 manutenção (sem JWT) também não exclui o último proprietário',
  $q$delete from public.admin_profiles where id = '00000000-0000-4000-a000-000000000001'$q$,
  '42501', 'A loja precisa de pelo menos um proprietário ativo.');
select zz_test.check('B25 valores gravados após B15-B24',
  (select is_active and full_name = 'Func Pela Dona' from public.admin_profiles where id = '00000000-0000-4000-a000-000000000003')
  and (select is_active and role = 'owner' from public.admin_profiles where id = '00000000-0000-4000-a000-000000000001')
  and (select not is_active from public.admin_profiles where id = '00000000-0000-4000-a000-000000000002'));
update public.admin_profiles set is_active = true where id = '00000000-0000-4000-a000-000000000002';

-- =============================================================================
-- C. Pedidos: acesso direto bloqueado
-- =============================================================================
select zz_test.login('00000000-0000-4000-a000-000000000005');
set local role authenticated;
select zz_test.put('c_order', zz_test.try_json('C0 cliente cria pedido pelo checkout',
  $q$select zz_test.co('38999000101', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')))$q$));
select zz_test.expect_error('C1 cliente não insere em orders',
  $q$insert into public.orders (order_number, status, payment_status, payment_method, delivery_method, customer_name,
       customer_email, customer_phone, subtotal, shipping, discount, total, profile_id)
     values ('ZZ-HACK', 'pending', 'paid', 'cash', 'pickup', 'Hack', 'h@zz-test.invalid', '38999999999', 0, 0, 0, 0,
             '00000000-0000-4000-a000-000000000005')$q$,
  '42501', '%orders%');
select zz_test.expect_rows('C2 cliente não altera total do próprio pedido',
  format($q$update public.orders set total = 0 where id = %L$q$, zz_test.get('c_order')->>'id'), 0);
select zz_test.expect_rows('C3 cliente não altera status de pagamento',
  format($q$update public.orders set payment_status = 'paid', status = 'delivered' where id = %L$q$, zz_test.get('c_order')->>'id'), 0);
select zz_test.expect_rows('C4 cliente não transfere o pedido',
  format($q$update public.orders set profile_id = '00000000-0000-4000-a000-000000000006' where id = %L$q$, zz_test.get('c_order')->>'id'), 0);
select zz_test.expect_error('C5 cliente não insere itens',
  format($q$insert into public.order_items (order_id, product_id, product_name, size, color, unit_price, quantity)
            values (%L, '00000000-0000-4000-b000-000000000001', 'Brinde', 'Único', 'Azul', 0, 5)$q$, zz_test.get('c_order')->>'id'),
  '42501', '%order_items%');
select zz_test.expect_rows('C6 cliente não altera preço dos itens',
  format($q$update public.order_items set unit_price = 0 where order_id = %L$q$, zz_test.get('c_order')->>'id'), 0);
select zz_test.expect_rows('C7 cliente não exclui o pedido',
  format($q$delete from public.orders where id = %L$q$, zz_test.get('c_order')->>'id'), 0);
select zz_test.expect_rows('C8 cliente lê o próprio pedido',
  format($q$select 1 from public.orders where id = %L$q$, zz_test.get('c_order')->>'id'), 1);
select zz_test.expect_error('C9 cliente não lê zz_private',
  $q$select * from zz_private.order_requests$q$, '42501', 'permission denied for schema zz_private');
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000006');
set local role authenticated;
select zz_test.expect_rows('C10 outro cliente não lê o pedido',
  format($q$select 1 from public.orders where id = %L$q$, zz_test.get('c_order')->>'id'), 0);
reset role;
select zz_test.logout();
set local role anon;
select zz_test.expect_error('C11 visitante não insere em orders',
  $q$insert into public.orders (order_number, customer_name) values ('ZZ-HACK2', 'Hack')$q$, '42501', '%orders%');
select zz_test.expect_rows('C12 visitante não lê pedidos', $q$select 1 from public.orders$q$, 0);
reset role;
select zz_test.check('C13 pedido intacto após tentativas',
  (select total = 100 and payment_status = 'pending' and status = 'pending'
          and profile_id = '00000000-0000-4000-a000-000000000005' and origin = 'site'
     from public.orders where id = (zz_test.get('c_order')->>'id')::uuid)
  and (select count(*) = 1 and sum(unit_price * quantity) = 100 from public.order_items
        where order_id = (zz_test.get('c_order')->>'id')::uuid));

-- Administrador (pedido manual e atualização de status) continua funcionando
select zz_test.login('00000000-0000-4000-a000-000000000003');
set local role authenticated;
select zz_test.expect_rows('C14 funcionário ativo atualiza status',
  format($q$update public.orders set status = 'processing' where id = %L$q$, zz_test.get('c_order')->>'id'), 1);
select zz_test.expect_rows('C15 funcionário ativo lê itens', $q$select 1 from public.order_items$q$, 1);
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000004');
set local role authenticated;
select zz_test.expect_rows('C16 funcionário desativado não atualiza pedido',
  format($q$update public.orders set status = 'canceled' where id = %L$q$, zz_test.get('c_order')->>'id'), 0);
reset role;

-- =============================================================================
-- D. Preços, Pix, embalagem, frete e cupom (valores recalculados no banco)
-- =============================================================================
select zz_test.logout();
set local role anon;
select zz_test.put('d1', zz_test.try_json('D1 dinheiro + hoje, com preço adulterado no item',
  $q$select zz_test.co('38999000201', jsonb_build_array(
       zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')
       || '{"price": 1, "unit_price": 1, "total": 1, "discount": 999}'::jsonb))$q$));
select zz_test.put('d2', zz_test.try_json('D2 Pix: sem desconto duplicado (pix_price não é cobrado)',
  $q$select zz_test.co('38999000202', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Rosa')), 'pix')$q$));
select zz_test.put('d3', zz_test.try_json('D3 cartão + embalagem + agendada',
  $q$select zz_test.co('38999000203', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'card', 'scheduled', null, null, true)$q$));
select zz_test.put('d4', zz_test.try_json('D4 retirada sem endereço + cupom 10%',
  $q$select zz_test.co('38999000204', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'pickup', 'zztest10')$q$));
select zz_test.put('d5', zz_test.try_json('D5 cupom fixo no mínimo exato',
  $q$select zz_test.co('38999000205', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'today', 'ZZTESTFIX')$q$));
select zz_test.put('d6', zz_test.try_json('D6 preço promocional',
  $q$select zz_test.co('38999000206', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1)))$q$));
select zz_test.expect_error('D7 cupom abaixo do mínimo',
  $q$select zz_test.co('38999000207', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')),
       'cash', 'today', 'ZZTESTFIX')$q$, 'P0001', 'Pedido mínimo de R$ 200,00 para usar este cupom.');
select zz_test.expect_error('D8 cupom inexistente',
  $q$select zz_test.co('38999000208', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')),
       'cash', 'today', 'NAOEXISTE')$q$, 'P0001', 'Cupom inválido.');
select zz_test.expect_error('D9 cupom inativo',
  $q$select zz_test.co('38999000209', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')),
       'cash', 'today', 'ZZTESTOFF')$q$, 'P0001', 'Este cupom não está mais ativo.');
select zz_test.expect_error('D10 entrega inválida',
  $q$select zz_test.co('38999000210', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')),
       'cash', 'entrega')$q$, 'P0001', 'Forma de entrega inválida.');
select zz_test.expect_error('D11 pagamento inválido',
  $q$select zz_test.co('38999000211', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')),
       'dinheiro')$q$, 'P0001', 'Forma de pagamento inválida.');
select zz_test.expect_error('D12 entrega sem endereço',
  $q$select public.create_order('{"name":"Maria Teste","email":"maria@zz-test.invalid","phone":"38999000212"}'::jsonb, null,
       jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')), 'cash', 'today')$q$,
  'P0001', 'Preencha o endereço de entrega.');
reset role;

select zz_test.check('D13 valores D1 (200, sem desconto, origin site)',
  (zz_test.get('d1')->>'total')::numeric = 200 and (zz_test.get('d1')->>'discount')::numeric = 0
  and (select total = 200 and subtotal = 200 and discount = 0 and shipping = 0 and origin = 'site' and profile_id is null
         from public.orders where id = (zz_test.get('d1')->>'id')::uuid)
  and (select unit_price = 100 and quantity = 2 from public.order_items where order_id = (zz_test.get('d1')->>'id')::uuid));
select zz_test.check('D14 valores D2 Pix = 200 e discount 0',
  (select total = 200 and discount = 0 and payment_method = 'pix' from public.orders where id = (zz_test.get('d2')->>'id')::uuid));
select zz_test.check('D15 valores D3 (gift_fee 0, frete agendado 0, total 200)',
  (select total = 200 and gift_fee = 0 and shipping = 0 and gift_wrap and delivery_method = 'scheduled'
     from public.orders where id = (zz_test.get('d3')->>'id')::uuid));
select zz_test.check('D16 valores D4 (cupom 10% = 20, total 180, sem endereço)',
  (select total = 180 and discount = 20 and coupon_code = 'ZZTEST10' and shipping_address is null
     from public.orders where id = (zz_test.get('d4')->>'id')::uuid));
select zz_test.check('D17 valores D5 (fixo 30, total 170)',
  (select total = 170 and discount = 30 from public.orders where id = (zz_test.get('d5')->>'id')::uuid));
select zz_test.check('D18 valores D6 (promoção 80)',
  (select total = 80 from public.orders where id = (zz_test.get('d6')->>'id')::uuid));
select zz_test.check('D19 uso de cupons contado uma vez cada (falhas não contam)',
  (select used_count = 1 from public.coupons where code = 'ZZTEST10')
  and (select used_count = 1 from public.coupons where code = 'ZZTESTFIX'));

select zz_test.login('00000000-0000-4000-a000-000000000005');
set local role authenticated;
select zz_test.put('d20', zz_test.try_json('D20 p_profile_id de outro cliente é ignorado',
  $q$select zz_test.co('38999000220', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')),
       'cash', 'today', null, null, false, '00000000-0000-4000-a000-000000000006')$q$));
select zz_test.expect_rows('D21 validate_coupon devolve só o código consultado',
  $q$select 1 from (select public.validate_coupon('ZZTEST10', 100) v) s where (v->>'valid')::boolean and (v->>'discount')::numeric = 10$q$, 1);
reset role;
select zz_test.check('D22 pedido D20 pertence a quem está logado',
  (select profile_id = '00000000-0000-4000-a000-000000000005' from public.orders where id = (zz_test.get('d20')->>'id')::uuid)
  and zz_test.get('d20')->>'claim_code' is null);

-- =============================================================================
-- E. Variações, cores, quantidades e estoque
-- =============================================================================
select zz_test.logout();
set local role anon;
select zz_test.expect_error('E1 variação de outro produto',
  $q$select zz_test.co('38999000301', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000002', 1, 'G', 'Azul',
       '00000000-0000-4000-c000-000000000031')))$q$, 'P0001', 'A variação escolhida de "Macacão Teste" não existe mais.');
select zz_test.expect_error('E2 tamanho não confere com a variação',
  $q$select zz_test.co('38999000302', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000002', 1, 'M', 'Único',
       '00000000-0000-4000-c000-000000000021')))$q$, 'P0001', 'O tamanho escolhido de "Macacão Teste" não confere com a variação.');
select zz_test.expect_error('E3 seleção ambígua sem variant_id é recusada',
  $q$select zz_test.co('38999000303', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000003', 1, 'G', 'Único')))$q$,
  'P0001', 'Selecione a cor de "Conjunto Teste" (tamanho G).');
select zz_test.put('e4', zz_test.try_json('E4 carrinho antigo: tamanho + cor resolve uma única variação',
  $q$select zz_test.co('38999000304', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000003', 1, 'G', 'Rosa')))$q$));
select zz_test.expect_error('E5 cor inexistente no produto',
  $q$select zz_test.co('38999000305', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Verde')))$q$,
  'P0001', 'A cor Verde não existe para "Body Teste".');
select zz_test.expect_error('E6 cor diferente da variação',
  $q$select zz_test.co('38999000306', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000003', 1, 'G', 'Rosa',
       '00000000-0000-4000-c000-000000000031')))$q$, 'P0001', 'A cor escolhida de "Conjunto Teste" não confere com a variação.');
select zz_test.expect_error('E7 cor em produto sem cores cadastradas',
  $q$select zz_test.co('38999000307', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1, 'Único', 'Roxo')))$q$,
  'P0001', 'A cor Roxo não existe para "Vestido Teste".');
select zz_test.expect_error('E8 linhas repetidas somam para o limite',
  $q$select zz_test.co('38999000308', jsonb_build_array(
       zz_test.item('00000000-0000-4000-b000-000000000001', 15, 'Único', 'Azul'),
       zz_test.item('00000000-0000-4000-b000-000000000001', 15, 'Único', 'Azul')))$q$,
  'P0001', 'Quantidade máxima de 20 unidades por produto ("Body Teste").');
select zz_test.expect_error('E9 linhas repetidas somam para o estoque da variação (estoque 10)',
  $q$select zz_test.co('38999000309', jsonb_build_array(
       zz_test.item('00000000-0000-4000-b000-000000000002', 6, 'P', 'Único', '00000000-0000-4000-c000-000000000021'),
       zz_test.item('00000000-0000-4000-b000-000000000002', 6, 'P', 'Único', '00000000-0000-4000-c000-000000000021')))$q$,
  'P0001', 'Estoque insuficiente para Macacão Teste (tam P)');
select zz_test.expect_error('E10 produto inativo',
  $q$select zz_test.co('38999000310', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000005', 1)))$q$,
  'P0001', 'Produto indisponível');
select zz_test.expect_error('E11 quantidade zero',
  $q$select zz_test.co('38999000311', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 0, 'Único', 'Azul')))$q$,
  'P0001', 'Quantidade inválida (máximo de 20 unidades por produto).');
select zz_test.expect_error('E12 quantidade acima de 20 numa linha',
  $q$select zz_test.co('38999000312', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 21, 'Único', 'Azul')))$q$,
  'P0001', 'Quantidade inválida (máximo de 20 unidades por produto).');
select zz_test.put('e13', zz_test.try_json('E13 compra válida de variação (2 + 3 do tam P)',
  $q$select zz_test.co('38999000313', jsonb_build_array(
       zz_test.item('00000000-0000-4000-b000-000000000002', 2, 'P', 'Único', '00000000-0000-4000-c000-000000000021'),
       zz_test.item('00000000-0000-4000-b000-000000000002', 3, 'P', 'Único', '00000000-0000-4000-c000-000000000021')))$q$));
reset role;
select zz_test.check('E14 E4 gravou a variação Rosa',
  (select variant_id = '00000000-0000-4000-c000-000000000032' and color = 'Rosa'
     from public.order_items where order_id = (zz_test.get('e4')->>'id')::uuid));
select zz_test.check('E15 estoque: variação P 10 -> 5; estoque geral do produto com tamanho fica em 500; falhas não baixaram',
  (select stock = 5 from public.product_variants where id = '00000000-0000-4000-c000-000000000021')
  and (select stock = 500 from public.products where id = '00000000-0000-4000-b000-000000000002'));
select zz_test.check('E16 estoque P1: 500 - (C0 1 + D1..D5 10 + D20 1) = 488',
  (select stock = 488 from public.products where id = '00000000-0000-4000-b000-000000000001'));

-- =============================================================================
-- F. Idempotência e vínculo de pedidos sem cadastro
-- =============================================================================
select zz_test.put('f_counts', jsonb_build_object(
  'orders', (select count(*) from public.orders),
  'stock', (select stock from public.products where id = '00000000-0000-4000-b000-000000000001'),
  'coupon', (select used_count from public.coupons where code = 'ZZTEST10')));
select zz_test.logout();
set local role anon;
select zz_test.put('f1', zz_test.try_json('F1 visitante compra com chave de idempotência',
  $q$select zz_test.co('38999000401', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'today', 'ZZTEST10', '11111111-1111-4111-8111-111111111111')$q$));
select zz_test.put('f2', zz_test.try_json('F2 reenvio idêntico',
  $q$select zz_test.co('38999000401', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'today', 'ZZTEST10', '11111111-1111-4111-8111-111111111111')$q$));
select zz_test.expect_error('F3 mesma chave com conteúdo diferente',
  $q$select zz_test.co('38999000401', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 3, 'Único', 'Azul')),
       'cash', 'today', 'ZZTEST10', '11111111-1111-4111-8111-111111111111')$q$,
  'P0001', 'Esta tentativa de compra não confere com a original.%');
select zz_test.expect_error('F4 mesma chave com outro telefone',
  $q$select zz_test.co('38999000499', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'today', 'ZZTEST10', '11111111-1111-4111-8111-111111111111')$q$,
  'P0001', 'Esta tentativa de compra não confere com a original.%');
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000006');
set local role authenticated;
select zz_test.expect_error('F5 mesma chave por outro comprador (logado) não devolve o pedido',
  $q$select zz_test.co('38999000401', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'today', 'ZZTEST10', '11111111-1111-4111-8111-111111111111')$q$,
  'P0001', 'Esta tentativa de compra não confere com a original.%');
reset role;
select zz_test.check('F6 reenvio: mesmo pedido, mesmo código, replayed',
  zz_test.get('f1')->>'id' = zz_test.get('f2')->>'id'
  and zz_test.get('f1')->>'claim_code' = zz_test.get('f2')->>'claim_code'
  and (zz_test.get('f2')->>'replayed')::boolean and not (zz_test.get('f1')->>'replayed')::boolean
  and zz_test.get('f1')->>'claim_code' ~ '^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$',
  zz_test.get('f1')->>'claim_code');
select zz_test.check('F7 pedidos +1, estoque -2 e cupom +1 apesar de 5 chamadas',
  (select count(*) from public.orders) = (zz_test.get('f_counts')->>'orders')::int + 1
  and (select stock from public.products where id = '00000000-0000-4000-b000-000000000001') = (zz_test.get('f_counts')->>'stock')::int - 2
  and (select used_count from public.coupons where code = 'ZZTEST10') = (zz_test.get('f_counts')->>'coupon')::int + 1);
select zz_test.check('F8 código não é armazenado em lugar nenhum',
  not exists (select 1 from zz_private.order_requests q where q.request_fingerprint like '%' || replace(zz_test.get('f1')->>'claim_code', '-', '') || '%')
  and not exists (select 1 from public.orders o where o.id = (zz_test.get('f1')->>'id')::uuid
                  and to_jsonb(o)::text like '%' || (zz_test.get('f1')->>'claim_code') || '%'));

select zz_test.logout();
set local role anon;
select zz_test.expect_error('F9 visitante não chama claim_guest_order',
  format($q$select public.claim_guest_order(%L, %L)$q$, zz_test.get('f1')->>'order_number', zz_test.get('f1')->>'claim_code'),
  '42501', 'permission denied for function claim_guest_order');
reset role;

select zz_test.login('00000000-0000-4000-a000-000000000005');
set local role authenticated;
select zz_test.expect_rows('F10 código incorreto é recusado',
  format($q$select 1 from (select public.claim_guest_order(%L, 'AAAA-BBBB-CCCC-DDDD') r) s
            where not (r->>'ok')::boolean and r->>'message' = 'Número do pedido ou código de vinculação incorreto.'$q$,
         zz_test.get('f1')->>'order_number'), 1);
select zz_test.expect_rows('F11 código correto vincula (minúsculas e sem hífens aceitos)',
  format($q$select 1 from (select public.claim_guest_order(%L, %L) r) s where (r->>'ok')::boolean$q$,
         '#' || lower(zz_test.get('f1')->>'order_number'), lower(replace(zz_test.get('f1')->>'claim_code', '-', ''))), 1);
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000006');
set local role authenticated;
select zz_test.expect_rows('F12 código reutilizado por outra conta é recusado',
  format($q$select 1 from (select public.claim_guest_order(%L, %L) r) s where not (r->>'ok')::boolean$q$,
         zz_test.get('f1')->>'order_number', zz_test.get('f1')->>'claim_code'), 1);
reset role;
select zz_test.check('F13 pedido pertence ao cliente; tentativas falhas registradas',
  (select profile_id = '00000000-0000-4000-a000-000000000005' from public.orders where id = (zz_test.get('f1')->>'id')::uuid)
  and (select not claimable and claimed_at is not null from zz_private.order_requests where order_id = (zz_test.get('f1')->>'id')::uuid)
  and (select count(*) = 2 from zz_private.order_claim_attempts));

select zz_test.logout();
set local role anon;
select zz_test.put('f14', zz_test.try_json('F14 reenvio após vínculo',
  $q$select zz_test.co('38999000401', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000001', 2, 'Único', 'Azul')),
       'cash', 'today', 'ZZTEST10', '11111111-1111-4111-8111-111111111111')$q$));
reset role;
select zz_test.check('F15 reenvio após vínculo não devolve código', zz_test.get('f14')->>'claim_code' is null
  and zz_test.get('f14')->>'id' = zz_test.get('f1')->>'id');

-- Limite de tentativas por conta (10/hora): já há 1 falha da cliente2 (F12)
select zz_test.login('00000000-0000-4000-a000-000000000006');
set local role authenticated;
select public.claim_guest_order('ZZ-000', 'AAAA-AAAA-AAAA-AAAA') from generate_series(1, 9);
select zz_test.expect_rows('F16 11ª tentativa bloqueada mesmo com código certo',
  format($q$select 1 from (select public.claim_guest_order(%L, %L) r) s
            where r->>'message' = 'Muitas tentativas. Tente novamente em 1 hora.'$q$,
         zz_test.get('c_order')->>'order_number', 'AAAA-AAAA-AAAA-AAAA'), 1);
reset role;

-- Limite por pedido (20/24h, várias contas) e limpeza (> 7 dias)
insert into zz_private.order_claim_attempts (user_id, order_ref, created_at)
select '00000000-0000-4000-a000-000000000001', 'ZZ-ALVO', now() - interval '1 hour' from generate_series(1, 20);
insert into zz_private.order_claim_attempts (user_id, order_ref, created_at)
values ('00000000-0000-4000-a000-000000000001', 'ZZ-VELHO', now() - interval '8 days');
select zz_test.login('00000000-0000-4000-a000-000000000005');
set local role authenticated;
select zz_test.expect_rows('F17 pedido com 20 falhas em 24h bloqueia novas tentativas',
  $q$select 1 from (select public.claim_guest_order('ZZ-ALVO', 'AAAA-AAAA-AAAA-AAAA') r) s
     where r->>'message' = 'Este pedido recebeu muitas tentativas. Fale conosco pelo WhatsApp.'$q$, 1);
reset role;
select zz_test.check('F18 tentativas com mais de 7 dias são removidas',
  not exists (select 1 from zz_private.order_claim_attempts where order_ref = 'ZZ-VELHO'));

-- =============================================================================
-- G. Limite de pedidos pendentes por telefone (3/hora, telefone normalizado)
-- =============================================================================
select zz_test.logout();
set local role anon;
select zz_test.try_json('G1 1º pedido', $q$select zz_test.co('38999000501', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1)))$q$);
select zz_test.try_json('G2 2º pedido (+55 e máscara)', $q$select zz_test.co('+55 (38) 99900-0501', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1)))$q$);
select zz_test.try_json('G3 3º pedido', $q$select zz_test.co('38 99900 0501', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1)))$q$);
select zz_test.expect_error('G4 4º pedido do mesmo telefone é recusado',
  $q$select zz_test.co('(38)99900-0501', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1)))$q$,
  'P0001', 'Já recebemos vários pedidos recentes com este telefone.%');
select zz_test.try_json('G5 outro telefone continua comprando',
  $q$select zz_test.co('38999000502', jsonb_build_array(zz_test.item('00000000-0000-4000-b000-000000000004', 1)))$q$);
reset role;

-- =============================================================================
-- H. Migração 003 (cupons)
-- =============================================================================
-- anon/authenticated não têm acesso a zz_backup; a checagem é feita uma vez aqui.
select set_config('zz.has_003', case when zz_backup.open_run('003') is null then 'no' else 'yes' end, false);
do $$
declare v text;
begin
  if zz_backup.open_run('003') is null then
    foreach v in array array['H1 visitante não lista cupons', 'H2 cliente não lista cupons', 'H3 cliente não cria cupom',
                             'H4 cliente não altera cupom', 'H5 cliente não exclui cupom', 'H6 visitante valida um código',
                             'H7 funcionário ativo gerencia cupons', 'H8 funcionário desativado não lê cupons',
                             'H9 nenhuma política antiga em coupons']
    loop
      perform zz_test.skip(v, '003 não aplicada neste banco');
    end loop;
  end if;
end $$;

select zz_test.check('H9 nenhuma política antiga em coupons',
  not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'coupons' and policyname not like 'zz\_%'))
where current_setting('zz.has_003') = 'yes';

select zz_test.logout();
set local role anon;
select zz_test.expect_rows('H1 visitante não lista cupons', $q$select 1 from public.coupons$q$, 0)
where current_setting('zz.has_003') = 'yes';
select zz_test.expect_rows('H6 visitante valida um código',
  $q$select 1 from (select public.validate_coupon('ZZTEST10', 100) v) s where (v->>'valid')::boolean$q$, 1)
where current_setting('zz.has_003') = 'yes';
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000005');
set local role authenticated;
select zz_test.expect_rows('H2 cliente não lista cupons', $q$select 1 from public.coupons$q$, 0)
where current_setting('zz.has_003') = 'yes';
select zz_test.expect_error('H3 cliente não cria cupom',
  $q$insert into public.coupons (code, discount_type, discount_value, min_order, is_active) values ('HACK', 'percent', 100, 0, true)$q$,
  '42501', 'new row violates row-level security policy for table "coupons"')
where current_setting('zz.has_003') = 'yes';
select zz_test.expect_rows('H4 cliente não altera cupom', $q$update public.coupons set discount_value = 100$q$, 0)
where current_setting('zz.has_003') = 'yes';
select zz_test.expect_rows('H5 cliente não exclui cupom', $q$delete from public.coupons$q$, 0)
where current_setting('zz.has_003') = 'yes';
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000003');
set local role authenticated;
select zz_test.expect_rows('H7 funcionário ativo gerencia cupons',
  $q$update public.coupons set is_active = true where code = 'ZZTESTOFF'$q$, 1)
where current_setting('zz.has_003') = 'yes';
reset role;
select zz_test.login('00000000-0000-4000-a000-000000000004');
set local role authenticated;
select zz_test.expect_rows('H8 funcionário desativado não lê cupons', $q$select 1 from public.coupons$q$, 0)
where current_setting('zz.has_003') = 'yes';
reset role;

-- =============================================================================
-- I. Chave de manutenção do checkout (store_settings.checkout_enabled)
-- =============================================================================
select zz_test.login('00000000-0000-4000-a000-000000000003');
set local role authenticated;
select zz_test.expect_error('I1 funcionário não desliga o checkout pela RPC',
  $q$select public.set_checkout_enabled(false)$q$, '42501', '%proprietário%');
do $$
begin
  begin
    insert into public.store_settings (id, checkout_enabled) values (true, false)
      on conflict (id) do update set checkout_enabled = false;
  exception when others then null;
  end;
end $$;
reset role;
select zz_test.check('I2 funcionário não desliga o checkout por escrita direta',
  not exists (select 1 from public.store_settings where checkout_enabled = false));

select zz_test.logout();
set local role anon;
select zz_test.expect_error('I3 anônimo não executa set_checkout_enabled',
  $q$select public.set_checkout_enabled(false)$q$, '42501', '%');
reset role;

select zz_test.login('00000000-0000-4000-a000-000000000001');
set local role authenticated;
select zz_test.check('I4 proprietário desliga o checkout',
  public.set_checkout_enabled(false) = false);
reset role;

select zz_test.logout();
set local role anon;
select zz_test.expect_error('I5 checkout desligado recusa pedido do site',
  $q$select zz_test.co('38999000901', jsonb_build_array(
       zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')))$q$,
  'P0001', '%manutenção%');
reset role;

select zz_test.check('I6 pedido manual do painel não depende da chave',
  pg_get_functiondef('public.admin_create_order(uuid, text, text, text, jsonb, numeric, numeric, text, text, text, text)'::regprocedure)
    not ilike '%checkout_enabled%');

select zz_test.login('00000000-0000-4000-a000-000000000001');
set local role authenticated;
select zz_test.check('I7 proprietário religa o checkout',
  public.set_checkout_enabled(true) = true);
reset role;

select zz_test.logout();
set local role anon;
select zz_test.put('i8', zz_test.try_json('I8 checkout religado aceita pedido do site',
  $q$select zz_test.co('38999000902', jsonb_build_array(
       zz_test.item('00000000-0000-4000-b000-000000000001', 1, 'Único', 'Azul')))$q$));
reset role;

-- =============================================================================
-- Resultado
-- =============================================================================
select id, status, label, detail from zz_test.results order by id;
select status, count(*) from zz_test.results group by status order by status;

do $$
declare v_fail int; v_total int;
begin
  select count(*) filter (where status = 'FAIL'), count(*) into v_fail, v_total from zz_test.results;
  if v_total < 90 then
    raise exception 'Somente % resultados registrados: algum bloco não rodou.', v_total;
  end if;
  if v_fail > 0 then
    raise exception '% teste(s) falharam. Veja a lista acima.', v_fail;
  end if;
  raise notice 'Todos os testes transacionais passaram (% resultados).', v_total;
end $$;

rollback;
