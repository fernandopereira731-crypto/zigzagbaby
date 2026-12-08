-- =============================================================================
-- Zig Zag Baby - 002 Endurecimento de segurança
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
-- Antes de produção: aplicar, reverter e reaplicar em ambiente isolado
-- (ver scripts/security/LEIA-ME.md).
--
-- Implantação:  backup -> 002 -> publicar frontend -> 003
-- Reversão:     003_rollback -> reverter frontend -> 002_rollback
-- Emergência:   002_emergency_checkout.sql (ver LEIA-ME.md)
--
-- Garantias:
--   * Transação única: qualquer falha desfaz tudo.
--   * Não exclui nem altera registros de pedidos, clientes, estoque, cupons,
--     caixa ou financeiro. Não remove colunas.
--   * Controle de aplicação em zz_backup.migration_runs (índice único impede
--     duas aplicações abertas, inclusive simultâneas).
--   * Backup de cada função (DDL, dono, ACL com opções de concessão) e de cada
--     política das tabelas alteradas, mantido mesmo após o rollback.
--   * Compatível com o frontend atual e com o novo.
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- 0. Infraestrutura de controle e backup (reutilizada por 003 e rollbacks)
-- -----------------------------------------------------------------------------
create schema if not exists zz_backup;
revoke all on schema zz_backup from public, anon, authenticated;

create table if not exists zz_backup.migration_runs (
  id bigserial primary key,
  migration text not null,
  applied_at timestamptz not null default now(),
  applied_by text not null default current_user,
  emergency_checkout_at timestamptz,
  rolled_back_at timestamptz,
  recovery_confirmed_at timestamptz
);
create unique index if not exists migration_runs_one_open_uidx
  on zz_backup.migration_runs (migration) where rolled_back_at is null;

create table if not exists zz_backup.objects (
  id bigserial primary key,
  run_id bigint not null references zz_backup.migration_runs (id),
  kind text not null check (kind in ('function', 'policy', 'created')),
  object_name text not null,
  ddl text not null,
  owner_name text,
  acl aclitem[],
  saved_at timestamptz not null default now()
);

revoke all on all tables in schema zz_backup from public, anon, authenticated;
revoke all on all sequences in schema zz_backup from public, anon, authenticated;

lock table zz_backup.migration_runs in exclusive mode;

create or replace function zz_backup.open_run(p_migration text)
returns bigint
language sql
stable
set search_path = ''
as $$
  select r.id from zz_backup.migration_runs r
  where r.migration = p_migration and r.rolled_back_at is null;
$$;

create or replace function zz_backup.role_sql(p_role oid)
returns text
language sql
stable
set search_path = ''
as $$
  select case when p_role = 0 then 'public'
              else pg_catalog.quote_ident(pg_catalog.pg_get_userbyid(p_role)) end;
$$;

create or replace function zz_backup.capture_functions(p_run bigint, p_schema text, p_names text[])
returns integer
language plpgsql
set search_path = ''
as $$
declare n integer;
begin
  insert into zz_backup.objects (run_id, kind, object_name, ddl, owner_name, acl)
  select p_run, 'function', p.oid::pg_catalog.regprocedure::text,
         pg_catalog.pg_get_functiondef(p.oid),
         pg_catalog.pg_get_userbyid(p.proowner), p.proacl
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname = p_schema and p.proname = any (p_names);
  get diagnostics n = row_count;
  return n;
end;
$$;

create or replace function zz_backup.capture_policies(p_run bigint, p_schema text, p_table text)
returns integer
language plpgsql
set search_path = ''
as $$
declare n integer;
begin
  insert into zz_backup.objects (run_id, kind, object_name, ddl)
  select p_run, 'policy',
         pg_catalog.format('%I.%I.%I', pol.schemaname, pol.tablename, pol.policyname),
         pg_catalog.format('create policy %I on %I.%I as %s for %s to %s%s%s',
           pol.policyname, pol.schemaname, pol.tablename, pol.permissive, pol.cmd,
           (select pg_catalog.string_agg(case when r::text = 'public' then 'public'
                                              else pg_catalog.quote_ident(r::text) end, ', ')
              from pg_catalog.unnest(pol.roles) r),
           case when pol.qual is not null then ' using (' || pol.qual || ')' else '' end,
           case when pol.with_check is not null then ' with check (' || pol.with_check || ')' else '' end)
  from pg_catalog.pg_policies pol
  where pol.schemaname = p_schema and pol.tablename = p_table;
  get diagnostics n = row_count;
  return n;
end;
$$;

create or replace function zz_backup.drop_policies(p_schema text, p_table text)
returns integer
language plpgsql
set search_path = ''
as $$
declare r record; n integer := 0;
begin
  for r in select pol.policyname from pg_catalog.pg_policies pol
           where pol.schemaname = p_schema and pol.tablename = p_table
  loop
    execute pg_catalog.format('drop policy %I on %I.%I', r.policyname, p_schema, p_table);
    n := n + 1;
  end loop;
  return n;
end;
$$;

-- Registra um objeto criado pela migração com o comando que o desfaz.
create or replace function zz_backup.record_created(p_run bigint, p_name text, p_drop_ddl text)
returns void
language sql
set search_path = ''
as $$
  insert into zz_backup.objects (run_id, kind, object_name, ddl)
  values (p_run, 'created', p_name, p_drop_ddl);
$$;

create or replace function zz_backup.record_created_function(p_run bigint, p_sig text)
returns void
language plpgsql
set search_path = ''
as $$
declare v_sig text := p_sig::pg_catalog.regprocedure::text;
begin
  perform zz_backup.record_created(p_run, v_sig, pg_catalog.format('drop function if exists %s', v_sig));
end;
$$;

-- Restaura dono e ACL exatos de uma função (inclui WITH GRANT OPTION).
create or replace function zz_backup.restore_function_acl(p_sig text, p_owner text, p_acl aclitem[])
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_oid oid := p_sig::pg_catalog.regprocedure;
  v_owner oid;
  g record;
begin
  select r.oid into strict v_owner from pg_catalog.pg_roles r where r.rolname = p_owner;
  execute pg_catalog.format('alter function %s owner to %I', p_sig, p_owner);

  for g in select distinct a.grantee
           from pg_catalog.pg_proc p,
                pg_catalog.aclexplode(coalesce(p.proacl, pg_catalog.acldefault('f', p.proowner))) a
           where p.oid = v_oid
  loop
    execute pg_catalog.format('revoke all on function %s from %s cascade', p_sig, zz_backup.role_sql(g.grantee));
  end loop;

  for g in select a.grantee, a.privilege_type, a.is_grantable
           from pg_catalog.aclexplode(coalesce(p_acl, pg_catalog.acldefault('f', v_owner))) a
  loop
    execute pg_catalog.format('grant %s on function %s to %s%s',
      g.privilege_type, p_sig, zz_backup.role_sql(g.grantee),
      case when g.is_grantable then ' with grant option' else '' end);
  end loop;
end;
$$;

revoke all on all functions in schema zz_backup from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 1. Verificações prévias (falham fechado; nada é alterado se falharem)
-- -----------------------------------------------------------------------------
do $$
declare
  v_t text;
  v_def text;
  v_fn record;
  v_type text;
begin
  if zz_backup.open_run('002') is not null then
    raise exception 'A migração 002 já está aplicada (zz_backup.migration_runs). Para reaplicar, execute antes o 002_rollback.sql.';
  end if;
  if to_regclass('zz_backup.security_hardening') is not null then
    raise exception 'Existe zz_backup.security_hardening de uma versão anterior desta migração. Revise o estado do banco antes de continuar.';
  end if;

  foreach v_t in array array['admin_profiles', 'orders', 'order_items', 'products', 'product_variants', 'coupons', 'product_images']
  loop
    if to_regclass('public.' || v_t) is null then
      raise exception 'Tabela public.% não encontrada.', v_t;
    end if;
  end loop;
  foreach v_t in array array['admin_profiles', 'orders', 'order_items', 'coupons']
  loop
    if not (select c.relrowsecurity from pg_class c where c.oid = ('public.' || v_t)::regclass) then
      raise exception 'RLS desativada em public.%. Revise antes de aplicar.', v_t;
    end if;
  end loop;

  select data_type into v_type from information_schema.columns
   where table_schema = 'public' and table_name = 'orders' and column_name = 'origin';
  if v_type is null or v_type not in ('text', 'character varying') then
    raise exception 'Coluna public.orders.origin ausente ou de tipo inesperado (%).', coalesce(v_type, 'ausente');
  end if;
  for v_def in select pg_get_constraintdef(c.oid) from pg_constraint c
               where c.conrelid = 'public.orders'::regclass and c.contype = 'c'
                 and pg_get_constraintdef(c.oid) ~ '\morigin\M'
  loop
    if v_def !~ '''site''' then
      raise exception 'Restrição de public.orders.origin não aceita ''site'': %', v_def;
    end if;
  end loop;

  select p.prosecdef, p.prosrc into v_fn from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'is_admin' and p.pronargs = 0;
  if not found then
    raise exception 'Função public.is_admin() não encontrada.';
  end if;
  if not v_fn.prosecdef then
    raise exception 'public.is_admin() precisa ser SECURITY DEFINER (evita recursão de RLS em admin_profiles).';
  end if;
  if v_fn.prosrc !~* 'is_active' then
    raise exception 'public.is_admin() não verifica is_active: funcionários desativados manteriam acesso. Revise antes de aplicar.';
  end if;

  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where (n.nspname = 'public' and p.proname like 'zz\_%') or n.nspname = 'zz_private') then
    raise exception 'Existem funções zz_* de uma aplicação anterior. Revise antes de aplicar.';
  end if;
  if to_regclass('public.order_number_seq') is null then
    raise exception 'Sequência public.order_number_seq não encontrada.';
  end if;
end $$;

insert into zz_backup.migration_runs (migration) values ('002');

-- -----------------------------------------------------------------------------
-- 2. Backup das definições atuais
-- -----------------------------------------------------------------------------
select zz_backup.capture_functions(zz_backup.open_run('002'), 'public',
  array['create_order', 'get_orders_by_email', 'increment_coupon_usage',
        'is_owner', 'validate_coupon', 'claim_guest_order', 'admin_create_order',
        'set_checkout_enabled']);
select zz_backup.capture_policies(zz_backup.open_run('002'), 'public', t)
  from unnest(array['admin_profiles', 'orders', 'order_items']) t;

-- -----------------------------------------------------------------------------
-- 3. Schema privado: segredos e dados de controle fora do alcance da API
--    (não exposto pelo PostgREST; sem USAGE para anon/authenticated).
--    Mantido após rollback para não perder vínculos e chaves já emitidas.
-- -----------------------------------------------------------------------------
create schema if not exists zz_private;
revoke all on schema zz_private from public, anon, authenticated;

create table if not exists zz_private.app_secrets (
  name text primary key,
  value bytea not null,
  created_at timestamptz not null default now()
);
-- 2 UUIDs v4 (gen_random_uuid usa o gerador criptográfico do PostgreSQL).
insert into zz_private.app_secrets (name, value)
values ('order_claim', decode(replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''), 'hex'))
on conflict (name) do nothing;

-- Uma linha por pedido do site: chave de idempotência vinculada ao comprador e
-- ao conteúdo, e se o pedido pode ser vinculado por código.
create table if not exists zz_private.order_requests (
  order_id uuid primary key references public.orders (id) on delete cascade,
  idempotency_key uuid unique,
  request_fingerprint text not null,
  requester_id uuid,
  claimable boolean not null default false,
  claimed_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists zz_private.order_claim_attempts (
  id bigserial primary key,
  user_id uuid not null,
  order_ref text not null,
  created_at timestamptz not null default now()
);
create index if not exists order_claim_attempts_user_idx on zz_private.order_claim_attempts (user_id, created_at);
create index if not exists order_claim_attempts_order_idx on zz_private.order_claim_attempts (order_ref, created_at);
create index if not exists order_claim_attempts_created_idx on zz_private.order_claim_attempts (created_at);

revoke all on all tables in schema zz_private from public, anon, authenticated;
revoke all on all sequences in schema zz_private from public, anon, authenticated;

-- Telefone normalizado (só dígitos, sem DDI 55). Público: função pura usada no índice.
create function public.zz_normalize_phone(p text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select case when length(d) in (12, 13) and left(d, 2) = '55' then substr(d, 3) else d end
  from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') as d) s;
$$;

create index if not exists orders_pending_phone_idx
  on public.orders (public.zz_normalize_phone(customer_phone), created_at)
  where status = 'pending';

create function zz_private.normalize_claim_code(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g'));
$$;

-- Código de vinculação derivado do ID do pedido com um segredo do servidor:
-- estável entre reenvios, nunca armazenado, 80 bits (16 símbolos de 32).
create function zz_private.claim_code_for(p_order_id uuid)
returns text
language sql
stable
set search_path = ''
as $$
  select regexp_replace(
           string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', (get_byte(h.d, i) & 31) + 1, 1), '' order by i),
           '^(.{4})(.{4})(.{4})(.{4})$', '\1-\2-\3-\4')
  from (select sha256(s.value || sha256(s.value || convert_to(p_order_id::text, 'UTF8'))) as d
          from zz_private.app_secrets s where s.name = 'order_claim') h
  cross join generate_series(0, 15) as i;
$$;

-- -----------------------------------------------------------------------------
-- 4. Funcionários (admin_profiles)
-- -----------------------------------------------------------------------------
create or replace function public.is_owner()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.admin_profiles a
    where a.id = auth.uid() and a.role = 'owner' and a.is_active
  );
$$;
revoke all on function public.is_owner() from public, anon;
grant execute on function public.is_owner() to authenticated;

create function zz_private.guard_admin_profiles()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_api boolean := coalesce(auth.role(), '') in ('anon', 'authenticated');
begin
  -- Serializa toda alteração de funcionários: a checagem do último
  -- proprietário vê o resultado de transações concorrentes já confirmadas.
  perform pg_advisory_xact_lock(hashtextextended('zz_admin_profiles', 0));

  if v_api then
    if tg_op = 'INSERT' then
      if not public.is_owner() then
        raise exception 'Somente o proprietário pode cadastrar funcionários.' using errcode = '42501';
      end if;
    elsif tg_op = 'DELETE' then
      if not public.is_owner() then
        raise exception 'Somente o proprietário pode remover funcionários.' using errcode = '42501';
      end if;
    else
      if new.id is distinct from old.id or new.created_at is distinct from old.created_at then
        raise exception 'Alteração não permitida.' using errcode = '42501';
      end if;
      if not public.is_owner() then
        if old.id is distinct from auth.uid() or not old.is_active then
          raise exception 'Sem permissão para alterar este perfil.' using errcode = '42501';
        end if;
        -- Lista explícita: funcionário só altera o próprio nome.
        if (to_jsonb(new) - array['full_name', 'updated_at']) is distinct from
           (to_jsonb(old) - array['full_name', 'updated_at']) then
          raise exception 'Funcionários só podem alterar o próprio nome.' using errcode = '42501';
        end if;
        if new.full_name is null or length(btrim(new.full_name)) not between 2 and 120 then
          raise exception 'Nome inválido.' using errcode = '22023';
        end if;
      end if;
    end if;
  end if;

  -- Vale para todos (inclusive manutenção): sempre resta um proprietário ativo.
  if tg_op in ('UPDATE', 'DELETE') and old.role = 'owner' and old.is_active
     and (tg_op = 'DELETE' or new.role is distinct from 'owner' or not new.is_active)
     and not exists (
       select 1 from public.admin_profiles a
       where a.role = 'owner' and a.is_active and a.id <> old.id
     ) then
    raise exception 'A loja precisa de pelo menos um proprietário ativo.' using errcode = '42501';
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

create trigger zz_guard_admin_profiles
  before insert or update or delete on public.admin_profiles
  for each row execute function zz_private.guard_admin_profiles();

-- Todas as políticas antigas (inclusive FOR ALL) saem; o backup guarda cada uma.
select zz_backup.drop_policies('public', 'admin_profiles');

create policy zz_admin_profiles_select on public.admin_profiles
  for select to authenticated using (public.is_admin());
create policy zz_admin_profiles_insert_owner on public.admin_profiles
  for insert to authenticated with check (public.is_owner());
create policy zz_admin_profiles_update_self on public.admin_profiles
  for update to authenticated
  using (id = auth.uid() and is_active)
  with check (id = auth.uid() and is_active);
create policy zz_admin_profiles_update_owner on public.admin_profiles
  for update to authenticated using (public.is_owner()) with check (public.is_owner());
create policy zz_admin_profiles_delete_owner on public.admin_profiles
  for delete to authenticated using (public.is_owner());

-- -----------------------------------------------------------------------------
-- 5. Pedidos: só administradores escrevem; cliente só lê o que é seu
-- -----------------------------------------------------------------------------
select zz_backup.drop_policies('public', 'orders');
select zz_backup.drop_policies('public', 'order_items');

create policy zz_orders_select_admin on public.orders
  for select to authenticated using (public.is_admin());
create policy zz_orders_select_own on public.orders
  for select to authenticated using (profile_id = auth.uid());
create policy zz_orders_insert_admin on public.orders
  for insert to authenticated with check (public.is_admin());
create policy zz_orders_update_admin on public.orders
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy zz_orders_delete_admin on public.orders
  for delete to authenticated using (public.is_admin());

create policy zz_order_items_select_admin on public.order_items
  for select to authenticated using (public.is_admin());
create policy zz_order_items_select_own on public.order_items
  for select to authenticated using (
    exists (select 1 from public.orders o where o.id = order_id and o.profile_id = auth.uid()));
create policy zz_order_items_insert_admin on public.order_items
  for insert to authenticated with check (public.is_admin());
create policy zz_order_items_update_admin on public.order_items
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy zz_order_items_delete_admin on public.order_items
  for delete to authenticated using (public.is_admin());

-- -----------------------------------------------------------------------------
-- 6. Cupons: avaliação única no servidor
-- -----------------------------------------------------------------------------
create function zz_private.eval_coupon(
  p_code text, p_subtotal numeric,
  out coupon_id uuid, out coupon_code text, out discount numeric, out ok boolean, out message text)
language plpgsql
stable
set search_path = ''
as $$
declare
  c public.coupons%rowtype;
  v_code text := upper(btrim(coalesce(p_code, '')));
begin
  ok := false;
  discount := 0;
  if v_code = '' or length(v_code) > 40 then
    message := 'Cupom inválido.';
    return;
  end if;
  select * into c from public.coupons x where upper(x.code) = v_code order by x.created_at limit 1;
  if not found then
    message := 'Cupom inválido.';
    return;
  end if;
  if not c.is_active then
    message := 'Este cupom não está mais ativo.';
    return;
  end if;
  if c.expires_at is not null and c.expires_at < now() then
    message := 'Este cupom expirou.';
    return;
  end if;
  if c.max_uses is not null and c.used_count >= c.max_uses then
    message := 'Este cupom atingiu o limite de usos.';
    return;
  end if;
  if coalesce(p_subtotal, 0) < coalesce(c.min_order, 0) then
    message := 'Pedido mínimo de R$ ' || replace(to_char(c.min_order, 'FM999999990.00'), '.', ',') || ' para usar este cupom.';
    return;
  end if;
  coupon_id := c.id;
  coupon_code := c.code;
  if c.discount_type = 'fixed' then
    discount := least(c.discount_value, p_subtotal);
  else
    discount := round(p_subtotal * c.discount_value / 100, 2);
  end if;
  discount := greatest(0, least(discount, p_subtotal));
  ok := true;
  message := 'Cupom aplicado!';
end;
$$;

-- Validação pública de UM código digitado (não lista cupons).
create or replace function public.validate_coupon(p_code text, p_subtotal numeric)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  r record;
  c record;
begin
  select * into r from zz_private.eval_coupon(p_code, greatest(coalesce(p_subtotal, 0), 0));
  if not r.ok then
    return jsonb_build_object('valid', false, 'message', r.message);
  end if;
  select x.code, x.discount_type, x.discount_value, x.min_order into c
    from public.coupons x where x.id = r.coupon_id;
  return jsonb_build_object(
    'valid', true, 'message', r.message, 'code', c.code,
    'discount_type', c.discount_type, 'discount_value', c.discount_value,
    'min_order', c.min_order, 'discount', r.discount);
end;
$$;
revoke all on function public.validate_coupon(text, numeric) from public;
grant execute on function public.validate_coupon(text, numeric) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 6b. Chave de manutenção do checkout (store_settings.checkout_enabled)
-- Desligada pelo painel, a create_order recusa novos pedidos do site sem
-- afrouxar nenhuma proteção. Pedidos manuais do painel continuam funcionando.
-- -----------------------------------------------------------------------------
alter table public.store_settings
  add column if not exists checkout_enabled boolean not null default true;

-- Só o proprietário liga/desliga a chave. A RLS de store_settings libera a
-- escrita para qualquer admin, então a regra fica num gatilho que vale também
-- para chamadas diretas à API (PostgREST). Conexões de serviço (postgres,
-- service_role) continuam podendo alterar, para recuperação.
create or replace function zz_private.guard_checkout_switch()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if current_user in ('anon', 'authenticated')
     and (case when tg_op = 'INSERT' then new.checkout_enabled is distinct from true
               else new.checkout_enabled is distinct from old.checkout_enabled end)
     and not public.is_owner() then
    raise exception 'Somente o proprietário pode ligar ou desligar o checkout.'
      using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists zz_guard_checkout_switch on public.store_settings;
create trigger zz_guard_checkout_switch
  before insert or update on public.store_settings
  for each row execute function zz_private.guard_checkout_switch();

create or replace function public.set_checkout_enabled(p_enabled boolean)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_enabled is null then
    raise exception 'Valor inválido.' using errcode = 'P0001';
  end if;
  if not public.is_owner() then
    raise exception 'Somente o proprietário pode ligar ou desligar o checkout.'
      using errcode = '42501';
  end if;
  insert into public.store_settings (id, checkout_enabled, updated_at)
  values (true, p_enabled, now())
  on conflict (id) do update
    set checkout_enabled = excluded.checkout_enabled, updated_at = now();
  return p_enabled;
end;
$$;
revoke all on function public.set_checkout_enabled(boolean) from public, anon;
grant execute on function public.set_checkout_enabled(boolean) to authenticated;

-- -----------------------------------------------------------------------------
-- 7. Nova create_order
-- -----------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname = 'create_order'
  loop
    execute format('drop function %s', r.sig);
  end loop;
end $$;

create function public.create_order(
  p_customer jsonb,
  p_address jsonb,
  p_items jsonb,
  p_payment_method text,
  p_delivery_method text,
  p_gift_wrap boolean default false,
  p_notes text default null,
  p_profile_id uuid default null,        -- ignorado: o dono vem de auth.uid()
  p_coupon_code text default null,
  p_idempotency_key uuid default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  -- Valores comerciais vigentes: iguais ao checkout (todas as entregas grátis,
  -- sem embrulho e sem desconto Pix no pedido) e à create_order anterior.
  -- O painel não possui configuração para eles; alterar aqui exige alterar o
  -- checkout junto. pix_price do produto é apenas exibido no catálogo.
  c_pix_discount_rate constant numeric := 0;
  c_gift_wrap_fee constant numeric := 0;
  c_scheduled_fee constant numeric := 0;
  c_max_lines constant int := 30;
  c_max_units_per_product constant int := 20;

  v_uid uuid := auth.uid();
  v_name text := btrim(coalesce(p_customer->>'name', ''));
  v_email text := lower(btrim(coalesce(p_customer->>'email', '')));
  v_phone_raw text := left(btrim(coalesce(p_customer->>'phone', '')), 30);
  v_phone text := public.zz_normalize_phone(p_customer->>'phone');
  v_notes text := nullif(btrim(coalesce(p_notes, '')), '');
  v_gift boolean := coalesce(p_gift_wrap, false);
  v_coupon_in text := nullif(upper(btrim(coalesce(p_coupon_code, ''))), '');
  v_address jsonb := null;
  v_fp text;
  v_req record;
  v_existing record;
  c record;
  r record;
  v_item jsonb;
  v_product public.products%rowtype;
  v_variant public.product_variants%rowtype;
  v_pid uuid;
  v_vid uuid;
  v_qty int;
  v_size text;
  v_color text;
  v_color_match text;
  v_colors text[];
  v_cnt int;
  v_unit numeric;
  v_parsed jsonb := '[]'::jsonb;
  v_lines jsonb := '[]'::jsonb;
  v_distinct int;
  v_locked int;
  v_subtotal numeric := 0;
  v_items_count int := 0;
  v_delivery_fee numeric := 0;
  v_gift_fee numeric := 0;
  v_coupon_disc numeric := 0;
  v_coupon_code text := null;
  v_pix_disc numeric := 0;
  v_base_total numeric;
  v_total numeric;
  v_discount numeric;
  v_recent int;
  v_order_id uuid;
  v_order_number text;
begin
  -- ---------- manutenção ----------
  if exists (select 1 from public.store_settings s where s.checkout_enabled = false) then
    raise exception 'O checkout está temporariamente em manutenção. Tente novamente em instantes.'
      using errcode = 'P0001';
  end if;

  -- ---------- dados do cliente ----------
  if p_customer is null or jsonb_typeof(p_customer) <> 'object' then
    raise exception 'Dados do cliente inválidos.' using errcode = 'P0001';
  end if;
  if length(v_name) < 2 or length(v_name) > 120 then
    raise exception 'Informe seu nome completo.' using errcode = 'P0001';
  end if;
  if length(v_phone) not in (10, 11) then
    raise exception 'Informe um telefone válido com DDD.' using errcode = 'P0001';
  end if;
  if length(v_email) > 254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'Informe um e-mail válido.' using errcode = 'P0001';
  end if;
  if v_notes is not null and length(v_notes) > 1000 then
    raise exception 'As observações podem ter no máximo 1000 caracteres.' using errcode = 'P0001';
  end if;
  if v_coupon_in is not null and length(v_coupon_in) > 40 then
    raise exception 'Cupom inválido.' using errcode = 'P0001';
  end if;
  if p_payment_method is null or p_payment_method not in ('cash', 'pix', 'card') then
    raise exception 'Forma de pagamento inválida.' using errcode = 'P0001';
  end if;
  if p_delivery_method is null or p_delivery_method not in ('today', 'pickup', 'scheduled') then
    raise exception 'Forma de entrega inválida.' using errcode = 'P0001';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Carrinho vazio' using errcode = 'P0001';
  end if;
  if jsonb_array_length(p_items) > c_max_lines then
    raise exception 'O carrinho tem itens demais. Divida a compra em mais de um pedido.' using errcode = 'P0001';
  end if;

  if p_delivery_method <> 'pickup' then
    if p_address is null or jsonb_typeof(p_address) <> 'object' then
      raise exception 'Preencha o endereço de entrega.' using errcode = 'P0001';
    end if;
    v_address := jsonb_build_object(
      'cep',        left(btrim(coalesce(p_address->>'cep', '')), 9),
      'street',     left(btrim(coalesce(p_address->>'street', '')), 200),
      'number',     left(btrim(coalesce(p_address->>'number', '')), 20),
      'complement', nullif(left(btrim(coalesce(p_address->>'complement', '')), 120), ''),
      'district',   left(btrim(coalesce(p_address->>'district', '')), 120),
      'city',       left(btrim(coalesce(p_address->>'city', '')), 120),
      'state',      left(btrim(coalesce(p_address->>'state', '')), 30)
    );
    if v_address->>'street' = '' or v_address->>'number' = ''
       or v_address->>'district' = '' or v_address->>'city' = '' then
      raise exception 'Preencha o endereço de entrega completo.' using errcode = 'P0001';
    end if;
  end if;

  -- ---------- leitura dos itens (sem acesso ao banco) ----------
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    if jsonb_typeof(v_item) <> 'object' then
      raise exception 'Item do carrinho inválido.' using errcode = 'P0001';
    end if;
    begin
      v_pid := (v_item->>'product_id')::uuid;
      v_vid := nullif(btrim(coalesce(v_item->>'variant_id', '')), '')::uuid;
      v_qty := (v_item->>'quantity')::int;
    exception when others then
      raise exception 'Item do carrinho inválido.' using errcode = 'P0001';
    end;
    if v_pid is null then
      raise exception 'Item do carrinho inválido.' using errcode = 'P0001';
    end if;
    if v_qty is null or v_qty < 1 or v_qty > c_max_units_per_product then
      raise exception 'Quantidade inválida (máximo de % unidades por produto).', c_max_units_per_product using errcode = 'P0001';
    end if;
    v_parsed := v_parsed || jsonb_build_array(jsonb_build_object(
      'product_id', v_pid, 'variant_id', v_vid, 'qty', v_qty,
      'size', nullif(left(btrim(coalesce(v_item->>'size', '')), 40), ''),
      'color', nullif(left(btrim(coalesce(v_item->>'color', '')), 60), '')));
  end loop;

  -- ---------- idempotência vinculada ao comprador e ao conteúdo ----------
  v_fp := encode(sha256(convert_to(jsonb_build_object(
            'buyer', coalesce(v_uid::text, 'guest'),
            'name', lower(v_name), 'email', v_email, 'phone', v_phone,
            'address', v_address,
            'items', (select jsonb_agg(x order by x::text) from jsonb_array_elements(v_parsed) x),
            'payment', p_payment_method, 'delivery', p_delivery_method,
            'gift', v_gift, 'coupon', v_coupon_in, 'notes', v_notes)::text, 'UTF8')), 'hex');

  if p_idempotency_key is not null then
    perform pg_advisory_xact_lock(hashtextextended('zz_order_key:' || p_idempotency_key::text, 0));
    select q.order_id, q.request_fingerprint, q.requester_id, q.claimable into v_req
      from zz_private.order_requests q where q.idempotency_key = p_idempotency_key;
    if found then
      -- A chave sozinha não basta: mesmo comprador e mesma compra.
      if v_req.request_fingerprint <> v_fp or v_req.requester_id is distinct from v_uid then
        raise exception 'Esta tentativa de compra não confere com a original. Recarregue a página e tente novamente.'
          using errcode = 'P0001';
      end if;
      select o.id, o.order_number, o.subtotal, o.discount, o.shipping, o.gift_fee, o.total, o.profile_id
        into v_existing from public.orders o where o.id = v_req.order_id;
      return jsonb_build_object(
        'id', v_existing.id, 'order_number', v_existing.order_number,
        'subtotal', v_existing.subtotal, 'discount', v_existing.discount,
        'shipping', v_existing.shipping, 'gift_fee', v_existing.gift_fee,
        'total', v_existing.total,
        'items_count', (select coalesce(sum(oi.quantity), 0) from public.order_items oi where oi.order_id = v_existing.id),
        'claim_code', case when v_req.claimable and v_existing.profile_id is null
                           then zz_private.claim_code_for(v_existing.id) end,
        'replayed', true);
    end if;
  end if;

  -- ---------- limite: 3 pedidos pendentes por telefone / hora ----------
  perform pg_advisory_xact_lock(hashtextextended('zz_order_phone:' || v_phone, 0));
  select count(*) into v_recent
    from public.orders o
   where o.status = 'pending'
     and o.created_at > now() - interval '1 hour'
     and public.zz_normalize_phone(o.customer_phone) = v_phone;
  if v_recent >= 3 then
    raise exception 'Já recebemos vários pedidos recentes com este telefone. Aguarde nosso contato pelo WhatsApp ou fale conosco para concluir a compra.'
      using errcode = 'P0001';
  end if;

  -- ---------- trava produtos em ordem de ID (evita deadlock) ----------
  select count(distinct x->>'product_id') into v_distinct from jsonb_array_elements(v_parsed) x;
  select count(*) into v_locked from (
    select p.id from public.products p
     where p.id in (select distinct (x->>'product_id')::uuid from jsonb_array_elements(v_parsed) x)
       and p.status = 'ativo'
     order by p.id
     for update
  ) l;
  if v_locked <> v_distinct then
    raise exception 'Produto indisponível' using errcode = 'P0001';
  end if;

  -- ---------- resolve variação, tamanho, cor e preço de cada linha ----------
  for v_item in select value from jsonb_array_elements(v_parsed)
  loop
    v_pid := (v_item->>'product_id')::uuid;
    v_vid := (v_item->>'variant_id')::uuid;
    v_qty := (v_item->>'qty')::int;
    v_size := v_item->>'size';
    v_color := v_item->>'color';
    v_color_match := case when lower(coalesce(v_color, '')) in ('', 'único', 'unico') then null else v_color end;

    select * into v_product from public.products p where p.id = v_pid;
    select array_agg(lower(btrim(x))) into v_colors
      from unnest(string_to_array(coalesce(v_product.color, ''), ',')) x
     where btrim(x) <> '';

    v_variant := null;
    if v_vid is not null then
      select * into v_variant from public.product_variants v where v.id = v_vid and v.product_id = v_pid;
      if not found then
        raise exception 'A variação escolhida de "%" não existe mais.', v_product.name using errcode = 'P0001';
      end if;
      if v_size is not null and v_variant.size is not null and lower(btrim(v_variant.size)) <> lower(v_size) then
        raise exception 'O tamanho escolhido de "%" não confere com a variação.', v_product.name using errcode = 'P0001';
      end if;
    elsif exists (select 1 from public.product_variants v where v.product_id = v_pid) then
      -- Carrinhos antigos sem variant_id: aceita só se houver exatamente uma opção.
      if v_size is null then
        raise exception 'Selecione o tamanho de "%".', v_product.name using errcode = 'P0001';
      end if;
      select count(*), (array_agg(v.id))[1] into v_cnt, v_vid
        from public.product_variants v
       where v.product_id = v_pid and lower(btrim(v.size)) = lower(v_size)
         and (v_color_match is null or v.color is null or lower(btrim(v.color)) = lower(v_color_match));
      if v_cnt = 0 then
        raise exception 'O tamanho % de "%" não está disponível.', v_size, v_product.name using errcode = 'P0001';
      elsif v_cnt > 1 then
        raise exception 'Selecione a cor de "%" (tamanho %).', v_product.name, v_size using errcode = 'P0001';
      end if;
      select * into v_variant from public.product_variants v where v.id = v_vid;
    elsif v_size is not null and lower(v_size) not in ('único', 'unico', 'u') then
      raise exception 'O tamanho % não existe para "%".', v_size, v_product.name using errcode = 'P0001';
    end if;

    -- Cor: precisa existir na variação ou no produto.
    if v_variant.id is not null and v_variant.color is not null then
      if v_color_match is not null and lower(btrim(v_variant.color)) <> lower(v_color_match) then
        raise exception 'A cor escolhida de "%" não confere com a variação.', v_product.name using errcode = 'P0001';
      end if;
      if v_color_match is null and v_color is not null and v_colors is not null then
        raise exception 'Selecione a cor de "%".', v_product.name using errcode = 'P0001';
      end if;
      v_color := v_variant.color;
    elsif v_color_match is not null then
      if v_colors is null or not (lower(v_color_match) = any (v_colors)) then
        raise exception 'A cor % não existe para "%".', v_color, v_product.name using errcode = 'P0001';
      end if;
    elsif v_color is not null and v_colors is not null then
      raise exception 'Selecione a cor de "%".', v_product.name using errcode = 'P0001';
    end if;

    v_unit := coalesce(v_product.promo_price, v_product.price);
    if v_unit is null or v_unit < 0 then
      raise exception 'Preço indisponível para "%".', v_product.name using errcode = 'P0001';
    end if;

    v_subtotal := v_subtotal + v_unit * v_qty;
    v_items_count := v_items_count + v_qty;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'product_id', v_product.id,
      'variant_id', v_variant.id,
      'name', v_product.name,
      'image_path', (select pi.image_path from public.product_images pi
                      where pi.product_id = v_product.id order by pi.sort_order limit 1),
      'size', coalesce(v_variant.size, v_size),
      'color', v_color,
      'unit', v_unit,
      'qty', v_qty));
  end loop;

  -- ---------- trava variações em ordem de ID ----------
  perform 1 from public.product_variants v
   where v.id in (select distinct (l->>'variant_id')::uuid from jsonb_array_elements(v_lines) l
                   where l->>'variant_id' is not null)
   order by v.id
   for update;

  -- ---------- limites e estoque sobre quantidades somadas ----------
  for r in select (l->>'product_id')::uuid as pid, sum((l->>'qty')::int) as qty, min(l->>'name') as name
             from jsonb_array_elements(v_lines) l group by 1 order by 1
  loop
    if r.qty > c_max_units_per_product then
      raise exception 'Quantidade máxima de % unidades por produto ("%").', c_max_units_per_product, r.name using errcode = 'P0001';
    end if;
  end loop;

  for r in select (l->>'variant_id')::uuid as vid, sum((l->>'qty')::int) as qty,
                  min(l->>'name') as name, min(l->>'size') as size
             from jsonb_array_elements(v_lines) l
            where l->>'variant_id' is not null group by 1 order by 1
  loop
    update public.product_variants v set stock = v.stock - r.qty
     where v.id = r.vid and coalesce(v.stock, 0) >= r.qty;
    if not found then
      raise exception 'Estoque insuficiente para % (tam %)', r.name, r.size using errcode = 'P0001';
    end if;
  end loop;

  -- Regra única de estoque (igual à admin_create_order e à admin_delete_order):
  -- produto com variação baixa só a variação; produto sem variação baixa o geral.
  for r in select (l->>'product_id')::uuid as pid, sum((l->>'qty')::int) as qty, min(l->>'name') as name
             from jsonb_array_elements(v_lines) l
            where l->>'variant_id' is null group by 1 order by 1
  loop
    update public.products p set stock = p.stock - r.qty
     where p.id = r.pid and coalesce(p.stock, 0) >= r.qty;
    if not found then
      raise exception 'Estoque insuficiente para %', r.name using errcode = 'P0001';
    end if;
  end loop;

  -- ---------- taxas ----------
  v_delivery_fee := case when p_delivery_method = 'scheduled' then c_scheduled_fee else 0 end;
  v_gift_fee := case when v_gift then c_gift_wrap_fee else 0 end;

  -- ---------- cupom: trava a linha e confere o limite ----------
  if v_coupon_in is not null then
    perform 1 from public.coupons x where upper(x.code) = v_coupon_in for update;
    select * into c from zz_private.eval_coupon(v_coupon_in, v_subtotal);
    if not c.ok then
      raise exception '%', c.message using errcode = 'P0001';
    end if;
    update public.coupons x set used_count = x.used_count + 1
     where x.id = c.coupon_id and (x.max_uses is null or x.used_count < x.max_uses);
    if not found then
      raise exception 'Este cupom atingiu o limite de usos.' using errcode = 'P0001';
    end if;
    v_coupon_code := c.coupon_code;
    v_coupon_disc := c.discount;
  end if;

  -- ---------- totais: Pix (taxa vigente) aplicado uma única vez ----------
  v_base_total := v_subtotal - v_coupon_disc + v_delivery_fee + v_gift_fee;
  if p_payment_method = 'pix' then
    v_pix_disc := round(v_base_total * c_pix_discount_rate, 2);
  end if;
  v_total := greatest(v_base_total - v_pix_disc, 0);
  v_discount := v_coupon_disc + v_pix_disc;

  v_order_number := 'ZZ-' || nextval('public.order_number_seq')::text;

  insert into public.orders (
    order_number, status, payment_status, payment_method, delivery_method, origin,
    customer_name, customer_email, customer_phone, shipping_address,
    subtotal, shipping, discount, coupon_code, gift_wrap, gift_fee, total,
    notes, profile_id
  ) values (
    v_order_number, 'pending', 'pending', p_payment_method, p_delivery_method, 'site',
    v_name, v_email, v_phone_raw, v_address,
    v_subtotal, v_delivery_fee, v_discount, v_coupon_code, v_gift, v_gift_fee, v_total,
    v_notes, v_uid
  ) returning id into v_order_id;

  insert into public.order_items (
    order_id, product_id, variant_id, product_name, image_path,
    size, color, unit_price, quantity
  )
  select v_order_id,
         (l->>'product_id')::uuid,
         nullif(l->>'variant_id', '')::uuid,
         l->>'name',
         l->>'image_path',
         l->>'size',
         l->>'color',
         (l->>'unit')::numeric,
         (l->>'qty')::int
    from jsonb_array_elements(v_lines) l;

  insert into zz_private.order_requests (order_id, idempotency_key, request_fingerprint, requester_id, claimable)
  values (v_order_id, p_idempotency_key, v_fp, v_uid, v_uid is null);

  return jsonb_build_object(
    'id', v_order_id, 'order_number', v_order_number,
    'subtotal', v_subtotal, 'discount', v_discount,
    'shipping', v_delivery_fee, 'gift_fee', v_gift_fee,
    'total', v_total, 'items_count', v_items_count,
    'claim_code', case when v_uid is null then zz_private.claim_code_for(v_order_id) end,
    'replayed', false);
end;
$$;

revoke all on function public.create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text, uuid) from public;
grant execute on function public.create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text, uuid) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 7b. admin_create_order (pedido manual pelo painel)
-- Mesma assinatura e mesmo retorno da versão atual. Mudanças:
--   * trava produtos e depois variações, sempre em ordem de ID (a mesma ordem
--     da create_order), evitando deadlock entre painel e site;
--   * soma linhas repetidas do mesmo item antes de conferir o estoque;
--   * confere que a variação pertence ao produto informado;
--   * produto com tamanhos exige a variação (só a variação conta no estoque);
--   * valida quantidade, preço, desconto e frete.
-- O preço unitário continua vindo do painel (negociação manual) e a chave de
-- manutenção do checkout NÃO se aplica aqui.
-- -----------------------------------------------------------------------------
create or replace function public.admin_create_order(
  p_profile_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_customer_email text,
  p_items jsonb,
  p_discount numeric default 0,
  p_shipping numeric default 0,
  p_payment_method text default null,
  p_notes text default null,
  p_origin text default 'whatsapp',
  p_coupon_code text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_id uuid := gen_random_uuid();
  v_order_number text;
  v_lines jsonb := '[]'::jsonb;
  v_item jsonb;
  v_product_id uuid;
  v_variant_id uuid;
  v_variant_product uuid;
  v_qty integer;
  v_price numeric;
  v_subtotal numeric := 0;
  v_total numeric;
  v_discount numeric := coalesce(p_discount, 0);
  v_shipping numeric := coalesce(p_shipping, 0);
  r record;
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores' using errcode = '42501';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Adicione ao menos um produto ao pedido' using errcode = 'P0001';
  end if;
  if jsonb_array_length(p_items) > 100 then
    raise exception 'Pedido com itens demais.' using errcode = 'P0001';
  end if;
  if v_discount < 0 or v_shipping < 0 then
    raise exception 'Desconto e frete não podem ser negativos.' using errcode = 'P0001';
  end if;

  -- ---------- leitura e validação dos itens (sem travar nada ainda) ----------
  for v_item in select * from jsonb_array_elements(p_items)
  loop
    if jsonb_typeof(v_item) <> 'object' then
      raise exception 'Item inválido.' using errcode = 'P0001';
    end if;
    begin
      v_product_id := nullif(v_item->>'product_id', '')::uuid;
      v_variant_id := nullif(v_item->>'variant_id', '')::uuid;
      v_qty := coalesce((v_item->>'quantity')::integer, 0);
      v_price := coalesce((v_item->>'unit_price')::numeric, 0);
    exception when others then
      raise exception 'Item inválido: %', coalesce(v_item->>'product_name', '?') using errcode = 'P0001';
    end;
    if v_qty <= 0 or v_qty > 999 then
      raise exception 'Quantidade inválida para o item %', v_item->>'product_name' using errcode = 'P0001';
    end if;
    if v_price < 0 then
      raise exception 'Preço inválido para o item %', v_item->>'product_name' using errcode = 'P0001';
    end if;

    if v_variant_id is not null then
      select v.product_id into v_variant_product from public.product_variants v where v.id = v_variant_id;
      if v_variant_product is null then
        raise exception 'Variação não encontrada para %', v_item->>'product_name' using errcode = 'P0001';
      end if;
      if v_product_id is null then
        v_product_id := v_variant_product;
      elsif v_product_id <> v_variant_product then
        raise exception 'A variação não pertence ao produto %', v_item->>'product_name' using errcode = 'P0001';
      end if;
    end if;

    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'product_id', v_product_id, 'variant_id', v_variant_id,
      'qty', v_qty, 'unit', v_price,
      'name', v_item->>'product_name',
      'color', nullif(v_item->>'color', ''),
      'size', nullif(v_item->>'size', ''),
      'image_path', nullif(v_item->>'image_path', '')));
    v_subtotal := v_subtotal + v_price * v_qty;
  end loop;

  -- ---------- trava produtos em ordem de ID ----------
  perform 1 from public.products p
   where p.id in (select (l->>'product_id')::uuid from jsonb_array_elements(v_lines) l
                   where l->>'product_id' is not null)
   order by p.id
   for update;

  -- ---------- trava variações em ordem de ID ----------
  perform 1 from public.product_variants v
   where v.id in (select (l->>'variant_id')::uuid from jsonb_array_elements(v_lines) l
                   where l->>'variant_id' is not null)
   order by v.id
   for update;

  -- ---------- estoque sobre quantidades somadas ----------
  for r in select (l->>'variant_id')::uuid as id, sum((l->>'qty')::int) as qty, min(l->>'name') as name
             from jsonb_array_elements(v_lines) l
            where l->>'variant_id' is not null group by 1 order by 1
  loop
    if (select v.stock from public.product_variants v where v.id = r.id) < r.qty then
      raise exception 'Estoque insuficiente para % (disponível: %)', r.name,
        (select v.stock from public.product_variants v where v.id = r.id) using errcode = 'P0001';
    end if;
  end loop;

  for r in select (l->>'product_id')::uuid as id, sum((l->>'qty')::int) as qty, min(l->>'name') as name
             from jsonb_array_elements(v_lines) l
            where l->>'variant_id' is null and l->>'product_id' is not null group by 1 order by 1
  loop
    if not exists (select 1 from public.products p where p.id = r.id) then
      raise exception 'Produto não encontrado: %', r.name using errcode = 'P0001';
    end if;
    if exists (select 1 from public.product_variants v where v.product_id = r.id) then
      raise exception 'Selecione o tamanho de %', r.name using errcode = 'P0001';
    end if;
    if (select p.stock from public.products p where p.id = r.id) < r.qty then
      raise exception 'Estoque insuficiente para % (disponível: %)', r.name,
        (select p.stock from public.products p where p.id = r.id) using errcode = 'P0001';
    end if;
  end loop;

  v_total := greatest(v_subtotal - v_discount + v_shipping, 0);

  loop
    v_order_number := 'M' || to_char(now(), 'YYMMDDHH24MISS')
                      || lpad((floor(random() * 10000))::int::text, 4, '0');
    exit when not exists (select 1 from public.orders o where o.order_number = v_order_number);
  end loop;

  insert into public.orders (
    id, profile_id, order_number, status, payment_method, payment_status,
    subtotal, discount, shipping, total, coupon_code,
    customer_name, customer_email, customer_phone, notes, origin
  ) values (
    v_order_id, p_profile_id, v_order_number, 'pending', p_payment_method, 'pending',
    v_subtotal, v_discount, v_shipping, v_total, p_coupon_code,
    p_customer_name, nullif(trim(coalesce(p_customer_email, '')), ''), p_customer_phone,
    nullif(trim(coalesce(p_notes, '')), ''), coalesce(nullif(trim(coalesce(p_origin, '')), ''), 'whatsapp')
  );

  insert into public.order_items (
    id, order_id, product_id, variant_id, product_name, color, size, unit_price, quantity, image_path
  )
  select gen_random_uuid(), v_order_id,
         nullif(l->>'product_id', '')::uuid, nullif(l->>'variant_id', '')::uuid,
         l->>'name', l->>'color', l->>'size', (l->>'unit')::numeric, (l->>'qty')::int, l->>'image_path'
    from jsonb_array_elements(v_lines) l;

  update public.product_variants v
     set stock = v.stock - s.qty, updated_at = now()
    from (select (l->>'variant_id')::uuid as id, sum((l->>'qty')::int) as qty
            from jsonb_array_elements(v_lines) l
           where l->>'variant_id' is not null group by 1) s
   where v.id = s.id;

  update public.products p
     set stock = p.stock - s.qty, updated_at = now()
    from (select (l->>'product_id')::uuid as id, sum((l->>'qty')::int) as qty
            from jsonb_array_elements(v_lines) l
           where l->>'variant_id' is null and l->>'product_id' is not null group by 1) s
   where p.id = s.id;

  return jsonb_build_object('id', v_order_id, 'order_number', v_order_number, 'total', v_total);
end;
$$;

revoke all on function public.admin_create_order(uuid, text, text, text, jsonb, numeric, numeric, text, text, text, text) from public, anon;
grant execute on function public.admin_create_order(uuid, text, text, text, jsonb, numeric, numeric, text, text, text, text) to authenticated;

-- -----------------------------------------------------------------------------
-- 8. Funções antigas: busca por e-mail e incremento de cupom ficam sem acesso
--    público (mantidas para o rollback).
-- -----------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('get_orders_by_email', 'increment_coupon_usage')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
  end loop;
end $$;

-- -----------------------------------------------------------------------------
-- 9. Vínculo de pedidos sem cadastro
-- -----------------------------------------------------------------------------
create or replace function public.claim_guest_order(p_order_number text, p_claim_code text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_ref text := left(regexp_replace(upper(btrim(coalesce(p_order_number, ''))), '^#', ''), 40);
  v_code text := zz_private.normalize_claim_code(p_claim_code);
  v_fails int;
  v_order record;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'message', 'Entre na sua conta para vincular o pedido.');
  end if;

  -- Limpeza: tentativas com mais de 7 dias não servem para nenhum limite.
  delete from zz_private.order_claim_attempts a where a.created_at < now() - interval '7 days';

  -- Ordem fixa (usuário, depois pedido): sem ciclo de espera.
  perform pg_advisory_xact_lock(hashtextextended('zz_claim_user:' || v_uid::text, 0));
  perform pg_advisory_xact_lock(hashtextextended('zz_claim_order:' || v_ref, 0));

  select count(*) into v_fails from zz_private.order_claim_attempts a
   where a.user_id = v_uid and a.created_at > now() - interval '1 hour';
  if v_fails >= 10 then
    return jsonb_build_object('ok', false, 'message', 'Muitas tentativas. Tente novamente em 1 hora.');
  end if;
  select count(*) into v_fails from zz_private.order_claim_attempts a
   where a.order_ref = v_ref and a.created_at > now() - interval '24 hours';
  if v_fails >= 20 then
    return jsonb_build_object('ok', false, 'message', 'Este pedido recebeu muitas tentativas. Fale conosco pelo WhatsApp.');
  end if;

  select o.id, o.order_number into v_order
    from public.orders o
    join zz_private.order_requests q on q.order_id = o.id
   where upper(o.order_number) = v_ref
     and o.profile_id is null
     and q.claimable
     and length(v_code) = 16
     and v_code = zz_private.normalize_claim_code(zz_private.claim_code_for(o.id))
   for update of o, q;

  if not found then
    -- Retorna (não lança) para que a tentativa falha fique registrada.
    insert into zz_private.order_claim_attempts (user_id, order_ref) values (v_uid, v_ref);
    return jsonb_build_object('ok', false, 'message', 'Número do pedido ou código de vinculação incorreto.');
  end if;

  update public.orders set profile_id = v_uid where id = v_order.id;
  update zz_private.order_requests set claimable = false, claimed_at = now() where order_id = v_order.id;
  return jsonb_build_object('ok', true, 'order_number', v_order.order_number,
                            'message', 'Pedido vinculado à sua conta.');
end;
$$;
revoke all on function public.claim_guest_order(text, text) from public, anon;
grant execute on function public.claim_guest_order(text, text) to authenticated;

revoke all on all functions in schema zz_private from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 10. Registro do que foi criado (o rollback desfaz na ordem inversa)
-- -----------------------------------------------------------------------------
select zz_backup.record_created_function(zz_backup.open_run('002'), s)
  from unnest(array[
    'public.zz_normalize_phone(text)',
    'zz_private.normalize_claim_code(text)',
    'zz_private.claim_code_for(uuid)',
    'public.is_owner()',
    'zz_private.guard_admin_profiles()',
    'zz_private.eval_coupon(text, numeric)',
    'public.validate_coupon(text, numeric)',
    'public.create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text, uuid)',
    'public.claim_guest_order(text, text)',
    'zz_private.guard_checkout_switch()',
    'public.set_checkout_enabled(boolean)'
  ]) with ordinality as t(s, n) order by n;

select zz_backup.record_created(zz_backup.open_run('002'), 'trigger zz_guard_checkout_switch',
  'drop trigger if exists zz_guard_checkout_switch on public.store_settings');

select zz_backup.record_created(zz_backup.open_run('002'), 'trigger zz_guard_admin_profiles',
  'drop trigger if exists zz_guard_admin_profiles on public.admin_profiles');
select zz_backup.record_created(zz_backup.open_run('002'), 'index public.orders_pending_phone_idx',
  'drop index if exists public.orders_pending_phone_idx');

select zz_backup.record_created(zz_backup.open_run('002'), format('public.%s.%s', t, p),
  format('drop policy if exists %I on public.%I', p, t))
  from (values
    ('admin_profiles', 'zz_admin_profiles_select', 1),
    ('admin_profiles', 'zz_admin_profiles_insert_owner', 2),
    ('admin_profiles', 'zz_admin_profiles_update_self', 3),
    ('admin_profiles', 'zz_admin_profiles_update_owner', 4),
    ('admin_profiles', 'zz_admin_profiles_delete_owner', 5),
    ('orders', 'zz_orders_select_admin', 6),
    ('orders', 'zz_orders_select_own', 7),
    ('orders', 'zz_orders_insert_admin', 8),
    ('orders', 'zz_orders_update_admin', 9),
    ('orders', 'zz_orders_delete_admin', 10),
    ('order_items', 'zz_order_items_select_admin', 11),
    ('order_items', 'zz_order_items_select_own', 12),
    ('order_items', 'zz_order_items_insert_admin', 13),
    ('order_items', 'zz_order_items_update_admin', 14),
    ('order_items', 'zz_order_items_delete_admin', 15)
  ) v(t, p, n) order by n;

commit;
