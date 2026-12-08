-- =============================================================================
-- Zig Zag Baby - 002 Endurecimento de segurança (FASE A)
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
--
-- Ordem: 1) backup  2) ESTE ARQUIVO  3) publicar frontend  4) 003_*.sql
-- Reversão: 002_rollback.sql
--
-- Este arquivo:
--   * não exclui nenhum registro;
--   * guarda a definição original de cada função/política alterada em
--     zz_backup.security_hardening (usada pelo rollback);
--   * é compatível com o frontend ATUAL (a nova create_order aceita a mesma
--     chamada antiga), então o site continua vendendo entre os passos 2 e 3.
-- Tudo roda numa única transação: se qualquer passo falhar, nada é aplicado.
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- 0. Ponto de restauração das definições alteradas
-- -----------------------------------------------------------------------------
create schema if not exists zz_backup;
revoke all on schema zz_backup from public, anon, authenticated;

create table if not exists zz_backup.security_hardening (
  id bigserial primary key,
  kind text not null,          -- function | grant | policy
  name text not null,
  ddl text not null,
  saved_at timestamptz not null default now()
);
revoke all on zz_backup.security_hardening from public, anon, authenticated;

-- Impede aplicar duas vezes por cima do próprio backup.
do $$
begin
  if exists (select 1 from zz_backup.security_hardening) then
    raise exception 'Migração 002 já aplicada (backup existente). Rode o rollback antes de reaplicar.';
  end if;
end $$;

-- Funções que serão substituídas ou terão permissões alteradas
insert into zz_backup.security_hardening (kind, name, ddl)
select 'function', p.oid::regprocedure::text, pg_get_functiondef(p.oid)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in ('create_order', 'get_orders_by_email', 'increment_coupon_usage');

insert into zz_backup.security_hardening (kind, name, ddl)
select 'grant', p.oid::regprocedure::text,
       format('grant execute on function %s to %s;',
              p.oid::regprocedure,
              case when a.grantee = 0 then 'public' else quote_ident(r.rolname) end)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
left join pg_roles r on r.oid = a.grantee
where n.nspname = 'public'
  and p.proname in ('create_order', 'get_orders_by_email', 'increment_coupon_usage')
  and a.privilege_type = 'EXECUTE';

-- Políticas que serão removidas/substituídas nesta fase
insert into zz_backup.security_hardening (kind, name, ddl)
select 'policy', format('%I.%I.%I', schemaname, tablename, policyname),
       format('create policy %I on %I.%I as %s for %s to %s%s%s;',
              policyname, schemaname, tablename, permissive, cmd,
              array_to_string(roles, ', '),
              case when qual is not null then ' using (' || qual || ')' else '' end,
              case when with_check is not null then ' with check (' || with_check || ')' else '' end)
from pg_policies
where schemaname = 'public'
  and (
    (tablename in ('orders', 'order_items') and cmd = 'INSERT')
    or (tablename = 'admin_profiles' and cmd = 'UPDATE')
  );

-- -----------------------------------------------------------------------------
-- 1. Funcionários: cargo, status, ID e e-mail só pelo proprietário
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

create or replace function public.zz_guard_admin_profile_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- SQL Editor / service role (sem JWT de usuário): manutenção liberada.
  if coalesce(auth.role(), '') not in ('anon', 'authenticated') then
    return new;
  end if;

  if new.id is distinct from old.id or new.created_at is distinct from old.created_at then
    raise exception 'Alteração não permitida.' using errcode = '42501';
  end if;

  if public.is_owner() then
    -- Não deixa a loja sem nenhum proprietário ativo.
    if old.role = 'owner' and old.is_active
       and (new.role is distinct from 'owner' or not new.is_active)
       and not exists (
         select 1 from public.admin_profiles a
         where a.role = 'owner' and a.is_active and a.id <> old.id
       ) then
      raise exception 'A loja precisa de pelo menos um proprietário ativo.' using errcode = '42501';
    end if;
    return new;
  end if;

  -- Funcionário comum: só a própria linha, só se ativo, só campos pessoais.
  if old.id is distinct from auth.uid() or not old.is_active then
    raise exception 'Sem permissão para alterar este perfil.' using errcode = '42501';
  end if;
  if new.role is distinct from old.role
     or new.is_active is distinct from old.is_active
     or new.email is distinct from old.email then
    raise exception 'Somente o proprietário pode alterar cargo, status ou e-mail.' using errcode = '42501';
  end if;
  return new;
end;
$$;
revoke all on function public.zz_guard_admin_profile_update() from public, anon, authenticated;

drop trigger if exists zz_guard_admin_profile_update on public.admin_profiles;
create trigger zz_guard_admin_profile_update
  before update on public.admin_profiles
  for each row execute function public.zz_guard_admin_profile_update();

do $$
declare r record;
begin
  for r in select policyname from pg_policies
           where schemaname = 'public' and tablename = 'admin_profiles' and cmd = 'UPDATE'
  loop
    execute format('drop policy %I on public.admin_profiles', r.policyname);
  end loop;
end $$;

create policy admin_profiles_update_self_active on public.admin_profiles
  for update to authenticated
  using (id = auth.uid() and is_active)
  with check (id = auth.uid() and is_active);

create policy admin_profiles_update_owner on public.admin_profiles
  for update to authenticated
  using (public.is_owner())
  with check (public.is_owner());

create policy admin_profiles_select_owner on public.admin_profiles
  for select to authenticated
  using (public.is_owner());

-- -----------------------------------------------------------------------------
-- 2. Pedidos: nada de INSERT direto vindo do site
-- -----------------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select tablename, policyname from pg_policies
           where schemaname = 'public' and tablename in ('orders', 'order_items') and cmd = 'INSERT'
  loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- Pedidos manuais do painel continuam funcionando para administradores.
create policy orders_insert_admin on public.orders
  for insert to authenticated with check (public.is_admin());
create policy order_items_insert_admin on public.order_items
  for insert to authenticated with check (public.is_admin());

-- Colunas novas (não alteram pedidos existentes)
alter table public.orders add column if not exists idempotency_key uuid;
alter table public.orders add column if not exists claim_code_hash text;

create unique index if not exists orders_idempotency_key_uidx
  on public.orders (idempotency_key) where idempotency_key is not null;

-- Configurações de preço da loja (valores atuais da create_order: tudo 0)
alter table public.store_settings add column if not exists pix_discount_rate numeric(5,4) not null default 0;
alter table public.store_settings add column if not exists gift_wrap_fee numeric(10,2) not null default 0;
alter table public.store_settings add column if not exists scheduled_delivery_fee numeric(10,2) not null default 0;

-- Telefone normalizado (só dígitos, sem DDI 55)
create or replace function public.zz_normalize_phone(p text)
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

create or replace function public.zz_claim_hash(p_code text)
returns text
language sql
immutable
set search_path = ''
as $$
  select encode(sha256(convert_to(upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g')), 'UTF8')), 'hex');
$$;
revoke all on function public.zz_claim_hash(text) from public, anon, authenticated;

create or replace function public.zz_new_claim_code()
returns text
language sql
volatile
set search_path = ''
as $$
  select regexp_replace(upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)),
                        '(.{4})(.{4})(.{4})', '\1-\2-\3');
$$;
revoke all on function public.zz_new_claim_code() from public, anon, authenticated;

-- Configurações de preço (lidas pela create_order)
create or replace function public.zz_pricing_settings(
  out pix_rate numeric, out gift_fee numeric, out scheduled_fee numeric)
language sql
stable
security definer
set search_path = ''
as $$
  select
    coalesce((select least(greatest(s.pix_discount_rate, 0), 0.5) from public.store_settings s where s.id = true), 0),
    coalesce((select greatest(s.gift_wrap_fee, 0) from public.store_settings s where s.id = true), 0),
    coalesce((select greatest(s.scheduled_delivery_fee, 0) from public.store_settings s where s.id = true), 0);
$$;
revoke all on function public.zz_pricing_settings() from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 3. Cupons: avaliação única no servidor
-- -----------------------------------------------------------------------------
create or replace function public.zz_eval_coupon(
  p_code text, p_subtotal numeric,
  out coupon_id uuid, out coupon_code text, out discount numeric, out ok boolean, out message text)
language plpgsql
stable
security definer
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

  select * into c from public.coupons x where upper(x.code) = v_code limit 1;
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
revoke all on function public.zz_eval_coupon(text, numeric) from public, anon, authenticated;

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
  select * into r from public.zz_eval_coupon(p_code, greatest(coalesce(p_subtotal, 0), 0));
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

-- Incremento direto de uso: só interno (a create_order faz o controle).
revoke execute on function public.increment_coupon_usage(text) from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. Nova create_order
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
  v_uid uuid := auth.uid();
  v_name text := btrim(coalesce(p_customer->>'name', ''));
  v_email text := lower(btrim(coalesce(p_customer->>'email', '')));
  v_phone_raw text := left(btrim(coalesce(p_customer->>'phone', '')), 30);
  v_phone text := public.zz_normalize_phone(p_customer->>'phone');
  v_notes text := nullif(btrim(coalesce(p_notes, '')), '');
  v_gift boolean := coalesce(p_gift_wrap, false);
  v_pix boolean := (p_payment_method = 'pix');
  v_address jsonb := null;
  s record;
  c record;
  v_existing record;
  v_item jsonb;
  v_product public.products%rowtype;
  v_variant public.product_variants%rowtype;
  v_pid uuid;
  v_vid uuid;
  v_qty int;
  v_size text;
  v_color text;
  v_colors text[];
  v_unit numeric;
  v_lines jsonb := '[]'::jsonb;
  v_subtotal numeric := 0;
  v_items_count int := 0;
  v_delivery_fee numeric := 0;
  v_gift_fee numeric := 0;
  v_coupon_disc numeric := 0;
  v_coupon_id uuid := null;
  v_coupon_code text := null;
  v_pix_disc numeric := 0;
  v_base_total numeric := 0;
  v_total numeric := 0;
  v_discount numeric := 0;
  v_recent int;
  v_order_id uuid;
  v_order_number text;
  v_claim_code text := null;
begin
  -- ---------- validação dos dados do cliente ----------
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
  if p_payment_method is null or p_payment_method not in ('cash', 'pix', 'card') then
    raise exception 'Forma de pagamento inválida.' using errcode = 'P0001';
  end if;
  if p_delivery_method is null or p_delivery_method not in ('today', 'pickup', 'scheduled') then
    raise exception 'Forma de entrega inválida.' using errcode = 'P0001';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Carrinho vazio' using errcode = 'P0001';
  end if;
  if jsonb_array_length(p_items) > 30 then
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

  -- ---------- idempotência: mesma chave = mesmo pedido ----------
  if p_idempotency_key is not null then
    perform pg_advisory_xact_lock(hashtextextended('zz_order_key:' || p_idempotency_key::text, 0));
    select o.id, o.order_number, o.subtotal, o.discount, o.shipping, o.gift_fee,
           o.total, o.customer_phone, o.profile_id
      into v_existing
      from public.orders o
     where o.idempotency_key = p_idempotency_key;
    if found then
      -- A chave sozinha não basta: precisa ser o mesmo comprador.
      if public.zz_normalize_phone(v_existing.customer_phone) <> v_phone
         or (v_existing.profile_id is not null and v_existing.profile_id is distinct from v_uid) then
        raise exception 'Não foi possível concluir o pedido. Recarregue a página e tente novamente.' using errcode = 'P0001';
      end if;
      if v_existing.profile_id is null then
        v_claim_code := public.zz_new_claim_code();
        update public.orders set claim_code_hash = public.zz_claim_hash(v_claim_code)
         where id = v_existing.id;
      end if;
      return jsonb_build_object(
        'id', v_existing.id, 'order_number', v_existing.order_number,
        'subtotal', v_existing.subtotal, 'discount', v_existing.discount,
        'shipping', v_existing.shipping, 'gift_fee', v_existing.gift_fee,
        'total', v_existing.total,
        'items_count', (select coalesce(sum(oi.quantity), 0) from public.order_items oi where oi.order_id = v_existing.id),
        'claim_code', v_claim_code,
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

  select * into s from public.zz_pricing_settings();

  -- ---------- itens: variação, preço do banco e estoque ----------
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
    if v_qty is null or v_qty < 1 or v_qty > 20 then
      raise exception 'Quantidade inválida (máximo de 20 unidades por item).' using errcode = 'P0001';
    end if;
    v_size := nullif(left(btrim(coalesce(v_item->>'size', '')), 40), '');
    v_color := nullif(left(btrim(coalesce(v_item->>'color', '')), 60), '');

    select * into v_product from public.products p
     where p.id = v_pid and p.status = 'ativo'
     for update;
    if not found then
      raise exception 'Produto indisponível' using errcode = 'P0001';
    end if;

    v_variant := null;
    if v_vid is not null then
      select * into v_variant from public.product_variants v
       where v.id = v_vid and v.product_id = v_pid
       for update;
      if not found then
        raise exception 'A variação escolhida de "%" não existe mais.', v_product.name using errcode = 'P0001';
      end if;
      if v_size is not null and v_variant.size is not null
         and lower(btrim(v_variant.size)) <> lower(v_size) then
        raise exception 'A variação escolhida de "%" não confere.', v_product.name using errcode = 'P0001';
      end if;
    elsif exists (select 1 from public.product_variants v where v.product_id = v_pid) then
      -- Compatibilidade: carrinhos antigos sem variant_id (casamento por tamanho).
      if v_size is null then
        raise exception 'Selecione o tamanho de "%".', v_product.name using errcode = 'P0001';
      end if;
      select * into v_variant from public.product_variants v
       where v.product_id = v_pid and lower(btrim(v.size)) = lower(v_size)
         and (v_color is null or v.color is null or lower(btrim(v.color)) = lower(v_color))
       order by (v.color is not null and lower(btrim(v.color)) = lower(coalesce(v_color, ''))) desc,
                v.created_at
       limit 1
       for update;
      if not found then
        raise exception 'O tamanho % de "%" não está disponível.', v_size, v_product.name using errcode = 'P0001';
      end if;
    elsif v_size is not null and lower(v_size) not in ('único', 'unico', 'u') then
      raise exception 'O tamanho % não existe para "%".', v_size, v_product.name using errcode = 'P0001';
    end if;

    -- Cor: da variação quando houver; senão precisa estar nas cores do produto.
    if v_variant.id is not null and v_variant.color is not null then
      if v_color is not null and lower(btrim(v_variant.color)) <> lower(v_color) then
        raise exception 'A cor escolhida de "%" não confere.', v_product.name using errcode = 'P0001';
      end if;
      v_color := v_variant.color;
    elsif v_color is not null and lower(v_color) not in ('único', 'unico') then
      select array_agg(lower(btrim(x))) into v_colors
        from unnest(string_to_array(coalesce(v_product.color, ''), ',')) x
       where btrim(x) <> '';
      if v_colors is not null and not (lower(v_color) = any (v_colors)) then
        raise exception 'A cor % não existe para "%".', v_color, v_product.name using errcode = 'P0001';
      end if;
    end if;

    -- Estoque: mesma regra de antes (variação, se houver, e produto).
    if v_variant.id is not null then
      if coalesce(v_variant.stock, 0) < v_qty then
        raise exception 'Estoque insuficiente para % (tam %)', v_product.name, v_variant.size using errcode = 'P0001';
      end if;
      update public.product_variants set stock = stock - v_qty where id = v_variant.id;
    end if;
    if coalesce(v_product.stock, 0) < v_qty then
      raise exception 'Estoque insuficiente para %', v_product.name using errcode = 'P0001';
    end if;
    update public.products set stock = stock - v_qty where id = v_product.id;

    v_unit := coalesce(v_product.promo_price, v_product.price);
    if v_unit is null or v_unit < 0 then
      raise exception 'Preço indisponível para "%".', v_product.name using errcode = 'P0001';
    end if;

    v_subtotal := v_subtotal + v_unit * v_qty;
    v_items_count := v_items_count + v_qty;
    v_lines := v_lines || jsonb_build_object(
      'product_id', v_product.id,
      'variant_id', v_variant.id,
      'name', v_product.name,
      'image_path', (select pi.image_path from public.product_images pi
                      where pi.product_id = v_product.id order by pi.sort_order limit 1),
      'size', coalesce(v_variant.size, v_size),
      'color', v_color,
      'unit', v_unit,
      'qty', v_qty);
  end loop;

  -- ---------- taxas (configuração da loja) ----------
  v_delivery_fee := case when p_delivery_method = 'scheduled' then s.scheduled_fee else 0 end;
  v_gift_fee := case when v_gift then s.gift_fee else 0 end;

  -- ---------- cupom: trava a linha e confere o limite ----------
  if nullif(btrim(coalesce(p_coupon_code, '')), '') is not null then
    perform 1 from public.coupons x
     where upper(x.code) = upper(btrim(p_coupon_code))
     for update;
    select * into c from public.zz_eval_coupon(p_coupon_code, v_subtotal);
    if not c.ok then
      raise exception '%', c.message using errcode = 'P0001';
    end if;
    update public.coupons x set used_count = x.used_count + 1
     where x.id = c.coupon_id and (x.max_uses is null or x.used_count < x.max_uses);
    if not found then
      raise exception 'Este cupom atingiu o limite de usos.' using errcode = 'P0001';
    end if;
    v_coupon_id := c.coupon_id;
    v_coupon_code := c.coupon_code;
    v_coupon_disc := c.discount;
  end if;

  -- ---------- totais (mesma fórmula da versão anterior) ----------
  v_base_total := v_subtotal - v_coupon_disc + v_delivery_fee + v_gift_fee;
  if v_pix then
    v_pix_disc := round(v_base_total * s.pix_rate, 2);
  end if;
  v_total := greatest(v_base_total - v_pix_disc, 0);
  v_discount := v_coupon_disc + v_pix_disc;

  if v_uid is null then
    v_claim_code := public.zz_new_claim_code();
  end if;

  v_order_number := 'ZZ-' || nextval('public.order_number_seq')::text;

  insert into public.orders (
    order_number, status, payment_status, payment_method, delivery_method,
    customer_name, customer_email, customer_phone, shipping_address,
    subtotal, shipping, discount, coupon_code, gift_wrap, gift_fee, total,
    notes, profile_id, idempotency_key, claim_code_hash
  ) values (
    v_order_number, 'pending', 'pending', p_payment_method, p_delivery_method,
    v_name, v_email, v_phone_raw, v_address,
    v_subtotal, v_delivery_fee, v_discount, v_coupon_code, v_gift, v_gift_fee, v_total,
    v_notes, v_uid, p_idempotency_key,
    case when v_claim_code is null then null else public.zz_claim_hash(v_claim_code) end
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

  return jsonb_build_object(
    'id', v_order_id, 'order_number', v_order_number,
    'subtotal', v_subtotal, 'discount', v_discount,
    'shipping', v_delivery_fee, 'gift_fee', v_gift_fee,
    'total', v_total, 'items_count', v_items_count,
    'claim_code', v_claim_code,
    'replayed', false);
end;
$$;

revoke all on function public.create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text, uuid) from public;
grant execute on function public.create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text, uuid) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 5. Histórico: só pelo ID do usuário; pedidos sem cadastro com código
-- -----------------------------------------------------------------------------
-- Busca por e-mail desligada (não é prova de propriedade). Função mantida
-- (sem permissão) para facilitar o rollback.
revoke execute on function public.get_orders_by_email(text) from public, anon, authenticated;

create table if not exists public.zz_order_claim_attempts (
  id bigserial primary key,
  user_id uuid not null,
  created_at timestamptz not null default now()
);
alter table public.zz_order_claim_attempts enable row level security;
revoke all on public.zz_order_claim_attempts from public, anon, authenticated;
create index if not exists zz_order_claim_attempts_user_idx
  on public.zz_order_claim_attempts (user_id, created_at);

create or replace function public.claim_guest_order(p_order_number text, p_claim_code text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_fails int;
  v_order record;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'message', 'Entre na sua conta para vincular o pedido.');
  end if;

  perform pg_advisory_xact_lock(hashtextextended('zz_claim:' || v_uid::text, 0));
  select count(*) into v_fails from public.zz_order_claim_attempts a
   where a.user_id = v_uid and a.created_at > now() - interval '1 hour';
  if v_fails >= 10 then
    return jsonb_build_object('ok', false, 'message', 'Muitas tentativas. Tente novamente em 1 hora.');
  end if;

  select o.id, o.order_number into v_order
    from public.orders o
   where upper(o.order_number) = upper(btrim(coalesce(p_order_number, '')))
     and o.profile_id is null
     and o.claim_code_hash is not null
     and o.claim_code_hash = public.zz_claim_hash(p_claim_code)
   for update;

  if not found then
    -- Retorna (não lança) para que a tentativa falha fique registrada.
    insert into public.zz_order_claim_attempts (user_id) values (v_uid);
    return jsonb_build_object('ok', false, 'message', 'Número do pedido ou código de vinculação incorreto.');
  end if;

  update public.orders set profile_id = v_uid, claim_code_hash = null where id = v_order.id;
  return jsonb_build_object('ok', true, 'order_number', v_order.order_number,
                            'message', 'Pedido vinculado à sua conta.');
end;
$$;
revoke all on function public.claim_guest_order(text, text) from public, anon;
grant execute on function public.claim_guest_order(text, text) to authenticated;

-- zz_normalize_phone fica executável: é pura (sem leitura de dados) e é usada
-- no índice orders_pending_phone_idx, avaliado também em inserts do painel.

commit;
