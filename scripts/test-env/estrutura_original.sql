-- =====================================================================
-- estrutura_original.sql  --  Bebe Zig Zag (somente estrutura, SEM dados)
-- Estado da producao ANTES das migracoes 002 e 003 (leitura em 08/12/2026).
-- Destino: projeto Supabase de TESTES (teste-bebe-zigzag), via SQL Editor.
-- NAO execute em producao.
-- Ajustes para o SQL Editor hospedado: removidos comandos psql (\restrict),
-- SET transaction_timeout, CREATE/COMMENT do schema public e
-- ALTER DEFAULT PRIVILEGES do papel supabase_admin (sem permissao).
-- =====================================================================

create extension if not exists unaccent with schema public;
create extension if not exists pgcrypto with schema extensions;
create extension if not exists "uuid-ossp" with schema extensions;
--
-- PostgreSQL database dump
--


-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.12

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', 'public, extensions', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: pg_database_owner
--




--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: pg_database_owner
--



--
-- Name: admin_create_order(uuid, text, text, text, jsonb, numeric, numeric, text, text, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_create_order(p_profile_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text, p_items jsonb, p_discount numeric DEFAULT 0, p_shipping numeric DEFAULT 0, p_payment_method text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_origin text DEFAULT 'whatsapp'::text, p_coupon_code text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_order_id uuid := gen_random_uuid();
  v_order_number text;
  v_subtotal numeric := 0;
  v_total numeric := 0;
  v_item jsonb;
  v_product_id uuid;
  v_variant_id uuid;
  v_qty integer;
  v_price numeric;
  v_available integer;
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores';
  end if;

  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'Adicione ao menos um produto ao pedido';
  end if;

  -- 1ª passada: validação de estoque e cálculo de subtotal
  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_product_id := nullif(v_item->>'product_id','')::uuid;
    v_variant_id := nullif(v_item->>'variant_id','')::uuid;
    v_qty := coalesce((v_item->>'quantity')::integer, 0);
    v_price := coalesce((v_item->>'unit_price')::numeric, 0);

    if v_qty <= 0 then
      raise exception 'Quantidade inválida para o item %', v_item->>'product_name';
    end if;

    if v_variant_id is not null then
      select stock into v_available from public.product_variants where id = v_variant_id for update;
      if v_available is null then
        raise exception 'Variação não encontrada para %', v_item->>'product_name';
      end if;
      if v_available < v_qty then
        raise exception 'Estoque insuficiente para % (disponível: %)', v_item->>'product_name', v_available;
      end if;
    elsif v_product_id is not null then
      select stock into v_available from public.products where id = v_product_id for update;
      if v_available is null then
        raise exception 'Produto não encontrado: %', v_item->>'product_name';
      end if;
      if v_available < v_qty then
        raise exception 'Estoque insuficiente para % (disponível: %)', v_item->>'product_name', v_available;
      end if;
    end if;

    v_subtotal := v_subtotal + (v_price * v_qty);
  end loop;

  v_total := greatest(v_subtotal - coalesce(p_discount,0) + coalesce(p_shipping,0), 0);

  -- Número de pedido único para cadastro manual
  v_order_number := 'M' || to_char(now(), 'YYMMDDHH24MISS') || lpad((floor(random()*100))::text, 2, '0');

  -- Cria o pedido
  insert into public.orders (
    id, profile_id, order_number, status, payment_method, payment_status,
    subtotal, discount, shipping, total, coupon_code,
    customer_name, customer_email, customer_phone, notes, origin
  )
  values (
    v_order_id, p_profile_id, v_order_number, 'pending', p_payment_method, 'pending',
    v_subtotal, coalesce(p_discount,0), coalesce(p_shipping,0), v_total, p_coupon_code,
    p_customer_name, nullif(trim(coalesce(p_customer_email,'')),''), p_customer_phone,
    nullif(trim(coalesce(p_notes,'')),''), coalesce(nullif(trim(coalesce(p_origin,'')),''),'whatsapp')
  );

  -- 2ª passada: itens + baixa de estoque
  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_product_id := nullif(v_item->>'product_id','')::uuid;
    v_variant_id := nullif(v_item->>'variant_id','')::uuid;
    v_qty := coalesce((v_item->>'quantity')::integer, 0);
    v_price := coalesce((v_item->>'unit_price')::numeric, 0);

    insert into public.order_items (
      id, order_id, product_id, variant_id, product_name, color, size, unit_price, quantity, image_path
    )
    values (
      gen_random_uuid(), v_order_id, v_product_id, v_variant_id,
      v_item->>'product_name', nullif(v_item->>'color',''), nullif(v_item->>'size',''),
      v_price, v_qty, nullif(v_item->>'image_path','')
    );

    if v_variant_id is not null then
      update public.product_variants set stock = stock - v_qty, updated_at = now() where id = v_variant_id;
    elsif v_product_id is not null then
      update public.products set stock = stock - v_qty, updated_at = now() where id = v_product_id;
    end if;
  end loop;

  return jsonb_build_object('id', v_order_id, 'order_number', v_order_number, 'total', v_total);
end;
$$;


ALTER FUNCTION public.admin_create_order(p_profile_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text, p_items jsonb, p_discount numeric, p_shipping numeric, p_payment_method text, p_notes text, p_origin text, p_coupon_code text) OWNER TO postgres;

--
-- Name: admin_delete_order(uuid, boolean); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_delete_order(p_order_id uuid, p_restore_stock boolean DEFAULT true) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_item record;
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores';
  end if;

  if not exists (select 1 from public.orders where id = p_order_id) then
    raise exception 'Pedido não encontrado';
  end if;

  -- Devolve o estoque de cada item, quando solicitado
  if p_restore_stock then
    for v_item in
      select variant_id, product_id, quantity
      from public.order_items
      where order_id = p_order_id
    loop
      if v_item.variant_id is not null then
        update public.product_variants
          set stock = stock + v_item.quantity, updated_at = now()
          where id = v_item.variant_id;
      elsif v_item.product_id is not null then
        update public.products
          set stock = stock + v_item.quantity, updated_at = now()
          where id = v_item.product_id;
      end if;
    end loop;
  end if;

  -- Remove itens e o pedido
  delete from public.order_items where order_id = p_order_id;
  delete from public.orders where id = p_order_id;
end;
$$;


ALTER FUNCTION public.admin_delete_order(p_order_id uuid, p_restore_stock boolean) OWNER TO postgres;

--
-- Name: admin_get_customer_detail(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_get_customer_detail(p_profile_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores';
  end if;

  select jsonb_build_object(
    'profile', (
      select to_jsonb(p) from public.profiles p where p.id = p_profile_id
    ),
    'children', coalesce((
      select jsonb_agg(to_jsonb(c) order by c.birth_date)
      from public.children_profiles c where c.profile_id = p_profile_id
    ), '[]'::jsonb),
    'addresses', coalesce((
      select jsonb_agg(to_jsonb(a) order by a.is_default desc, a.created_at asc)
      from public.addresses a where a.profile_id = p_profile_id
    ), '[]'::jsonb),
    'orders', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', o.id,
        'order_number', o.order_number,
        'status', o.status,
        'total', o.total,
        'created_at', o.created_at,
        'payment_method', o.payment_method,
        'items_count', (
          select coalesce(sum(oi.quantity), 0)
          from public.order_items oi where oi.order_id = o.id
        )
      ) order by o.created_at desc)
      from public.orders o where o.profile_id = p_profile_id
    ), '[]'::jsonb),
    'favorites', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', fav.id,
        'product_id', fav.product_id,
        'product_name', pr.name,
        'price', pr.price
      ) order by fav.created_at desc)
      from public.favorites fav
      left join public.products pr on pr.id = fav.product_id
      where fav.profile_id = p_profile_id
    ), '[]'::jsonb),
    'total_spent', coalesce((
      select sum(case when status not in ('canceled','returned') then total else 0 end)
      from public.orders where profile_id = p_profile_id
    ), 0)
  ) into result;

  return result;
end;
$$;


ALTER FUNCTION public.admin_get_customer_detail(p_profile_id uuid) OWNER TO postgres;

--
-- Name: admin_list_customers(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_list_customers() RETURNS TABLE(id uuid, full_name text, email text, phone text, created_at timestamp with time zone, city text, orders_count bigint, total_spent numeric, last_purchase timestamp with time zone, favorites_count bigint, children_count bigint)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores';
  end if;

  return query
  select
    p.id,
    p.full_name,
    p.email,
    p.phone,
    p.created_at,
    (
      select a.city ||
             case when a.state is not null and a.state <> '' then ' - ' || a.state else '' end
      from public.addresses a
      where a.profile_id = p.id
      order by a.is_default desc, a.created_at asc
      limit 1
    ) as city,
    coalesce(o.orders_count, 0) as orders_count,
    coalesce(o.total_spent, 0) as total_spent,
    o.last_purchase,
    coalesce(f.favorites_count, 0) as favorites_count,
    coalesce(ch.children_count, 0) as children_count
  from public.profiles p
  left join lateral (
    select
      count(*) as orders_count,
      sum(case when ord.status not in ('canceled','returned') then ord.total else 0 end) as total_spent,
      max(ord.created_at) as last_purchase
    from public.orders ord
    where ord.profile_id = p.id
  ) o on true
  left join lateral (
    select count(*) as favorites_count
    from public.favorites fv where fv.profile_id = p.id
  ) f on true
  left join lateral (
    select count(*) as children_count
    from public.children_profiles cp where cp.profile_id = p.id
  ) ch on true
  where not exists (
    select 1 from public.admin_profiles ap where ap.id = p.id
  )
  order by p.created_at desc;
end;
$$;


ALTER FUNCTION public.admin_list_customers() OWNER TO postgres;

--
-- Name: admin_marketing_segments(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_marketing_segments() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  result jsonb;
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores';
  end if;

  result := jsonb_build_object(
    -- Aniversariantes do mês (crianças que fazem aniversário no mês atual)
    'birthday', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select
          p.full_name as customer_name,
          p.phone,
          cp.child_name,
          cp.birth_date,
          extract(day from cp.birth_date)::int as day
        from public.children_profiles cp
        join public.profiles p on p.id = cp.profile_id
        where extract(month from cp.birth_date) = extract(month from now())
          and not exists (select 1 from public.admin_profiles ap where ap.id = p.id)
        order by extract(day from cp.birth_date)
      ) t
    ), '[]'::jsonb),

    -- Clientes sem nenhuma compra
    'no_purchase', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select p.full_name as customer_name, p.phone, p.email, p.created_at
        from public.profiles p
        where not exists (select 1 from public.orders o where o.profile_id = p.id)
          and not exists (select 1 from public.admin_profiles ap where ap.id = p.id)
        order by p.created_at desc
      ) t
    ), '[]'::jsonb),

    -- Clientes novos (cadastrados nos últimos 30 dias)
    'recent', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select p.full_name as customer_name, p.phone, p.email, p.created_at
        from public.profiles p
        where p.created_at >= now() - interval '30 days'
          and not exists (select 1 from public.admin_profiles ap where ap.id = p.id)
        order by p.created_at desc
      ) t
    ), '[]'::jsonb),

    -- Compradores recorrentes (2 ou mais pedidos)
    'repeat', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select p.full_name as customer_name, p.phone,
               count(o.id) as orders_count,
               sum(o.total) as total_spent
        from public.profiles p
        join public.orders o on o.profile_id = p.id
        where not exists (select 1 from public.admin_profiles ap where ap.id = p.id)
        group by p.id, p.full_name, p.phone
        having count(o.id) >= 2
        order by count(o.id) desc
      ) t
    ), '[]'::jsonb)
  );

  return result;
end;
$$;


ALTER FUNCTION public.admin_marketing_segments() OWNER TO postgres;

--
-- Name: admin_reports(integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.admin_reports(p_days integer DEFAULT 30) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  result jsonb;
  v_start timestamptz := now() - (p_days || ' days')::interval;
begin
  if not public.is_admin() then
    raise exception 'Acesso restrito a administradores';
  end if;

  result := jsonb_build_object(
    -- KPIs do período
    'kpis', (
      select jsonb_build_object(
        'revenue', coalesce(sum(o.total), 0),
        'orders', count(*),
        'avg_ticket', case when count(*) > 0 then coalesce(sum(o.total),0)/count(*) else 0 end,
        'items_sold', coalesce((
          select sum(oi.quantity) from public.order_items oi
          join public.orders o2 on o2.id = oi.order_id
          where o2.created_at >= v_start and o2.status not in ('canceled','returned')
        ), 0)
      )
      from public.orders o
      where o.created_at >= v_start and o.status not in ('canceled','returned')
    ),

    -- Faturamento por dia
    'sales_by_day', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select to_char(d.day, 'DD/MM') as label,
               coalesce(sum(o.total), 0) as revenue,
               count(o.id) as orders
        from generate_series(v_start::date, now()::date, interval '1 day') as d(day)
        left join public.orders o
          on o.created_at::date = d.day and o.status not in ('canceled','returned')
        group by d.day
        order by d.day
      ) t
    ), '[]'::jsonb),

    -- Top produtos por quantidade vendida
    'top_products', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select oi.product_name as name,
               sum(oi.quantity) as quantity,
               sum(oi.unit_price * oi.quantity) as revenue
        from public.order_items oi
        join public.orders o on o.id = oi.order_id
        where o.created_at >= v_start and o.status not in ('canceled','returned')
        group by oi.product_name
        order by sum(oi.quantity) desc
        limit 8
      ) t
    ), '[]'::jsonb),

    -- Vendas por categoria
    'by_category', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select coalesce(c.name, 'Sem categoria') as name,
               sum(oi.unit_price * oi.quantity) as revenue
        from public.order_items oi
        join public.orders o on o.id = oi.order_id
        left join public.products pr on pr.id = oi.product_id
        left join public.categories c on c.id = pr.category_id
        where o.created_at >= v_start and o.status not in ('canceled','returned')
        group by c.name
        order by sum(oi.unit_price * oi.quantity) desc
      ) t
    ), '[]'::jsonb),

    -- Distribuição por método de pagamento
    'by_payment', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select coalesce(o.payment_method, 'Não informado') as name,
               count(*) as orders,
               sum(o.total) as revenue
        from public.orders o
        where o.created_at >= v_start and o.status not in ('canceled','returned')
        group by o.payment_method
        order by count(*) desc
      ) t
    ), '[]'::jsonb),

    -- Novos clientes por dia
    'new_customers', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select to_char(d.day, 'DD/MM') as label,
               count(p.id) as customers
        from generate_series(v_start::date, now()::date, interval '1 day') as d(day)
        left join public.profiles p
          on p.created_at::date = d.day
          and not exists (select 1 from public.admin_profiles ap where ap.id = p.id)
        group by d.day
        order by d.day
      ) t
    ), '[]'::jsonb),

    -- Distribuição por status de pedido
    'by_status', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select o.status as name, count(*) as orders
        from public.orders o
        where o.created_at >= v_start
        group by o.status
        order by count(*) desc
      ) t
    ), '[]'::jsonb)
  );

  return result;
end;
$$;


ALTER FUNCTION public.admin_reports(p_days integer) OWNER TO postgres;

--
-- Name: audit_cash_event(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.audit_cash_event() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_actor text;
  v_reg uuid;
  v_row jsonb;
begin
  select coalesce(full_name, email) into v_actor
  from public.admin_profiles where id = auth.uid();

  v_row := to_jsonb(new);

  if tg_table_name = 'cash_registers' then
    v_reg := (v_row->>'id')::uuid;
  else
    v_reg := (v_row->>'register_id')::uuid;
  end if;

  insert into public.cash_audit_log
    (register_id, action, entity, entity_id, actor_id, actor_name, snapshot)
  values
    (v_reg, tg_op, tg_table_name, (v_row->>'id')::uuid, auth.uid(), v_actor, v_row);

  return new;
end;
$$;


ALTER FUNCTION public.audit_cash_event() OWNER TO postgres;

--
-- Name: block_mutations(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.block_mutations() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  raise exception 'Registro imutável: alteração/remoção não permitida (%).', tg_table_name;
end;
$$;


ALTER FUNCTION public.block_mutations() OWNER TO postgres;

--
-- Name: create_order(jsonb, jsonb, jsonb, text, text, boolean, text, uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_order(p_customer jsonb, p_address jsonb, p_items jsonb, p_payment_method text, p_delivery_method text, p_gift_wrap boolean DEFAULT false, p_notes text DEFAULT NULL::text, p_profile_id uuid DEFAULT NULL::uuid, p_coupon_code text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_item jsonb;
  v_product public.products%rowtype;
  v_variant public.product_variants%rowtype;
  v_variant_id uuid;
  v_qty int;
  v_unit numeric;
  v_subtotal numeric := 0;
  v_items_count int := 0;
  v_order_id uuid;
  v_order_number text;
  v_delivery_fee numeric := 0;
  v_gift_fee numeric := 0;
  v_coupon public.coupons%rowtype;
  v_coupon_code text;
  v_coupon_applied boolean := false;
  v_coupon_disc numeric := 0;
  v_pix_disc numeric := 0;
  v_discount numeric := 0;
  v_base_total numeric := 0;
  v_total numeric := 0;
  v_pix boolean := (p_payment_method = 'pix');
  c_pix_rate numeric := 0;
  c_gift_fee numeric := 0;
  c_scheduled_fee numeric := 0;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'Carrinho vazio' using errcode = 'P0001';
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_qty := coalesce((v_item->>'quantity')::int, 0);
    if v_qty <= 0 then
      raise exception 'Quantidade inválida' using errcode = 'P0001';
    end if;

    select * into v_product from public.products
      where id = (v_item->>'product_id')::uuid and status = 'ativo'
      for update;
    if not found then
      raise exception 'Produto indisponível' using errcode = 'P0001';
    end if;

    v_unit := coalesce(v_product.promo_price, v_product.price);

    if v_item ? 'size' and coalesce(v_item->>'size','') <> '' then
      select * into v_variant from public.product_variants
        where product_id = v_product.id and size = (v_item->>'size')
        limit 1 for update;
      if found then
        if v_variant.stock < v_qty then
          raise exception 'Estoque insuficiente para % (tam %)', v_product.name, v_variant.size
            using errcode = 'P0001';
        end if;
        update public.product_variants set stock = stock - v_qty where id = v_variant.id;
      end if;
    end if;

    if coalesce(v_product.stock,0) < v_qty then
      raise exception 'Estoque insuficiente para %', v_product.name using errcode = 'P0001';
    end if;
    update public.products set stock = stock - v_qty where id = v_product.id;

    v_subtotal := v_subtotal + (v_unit * v_qty);
    v_items_count := v_items_count + v_qty;
  end loop;

  if p_delivery_method = 'scheduled' then
    v_delivery_fee := c_scheduled_fee;
  else
    v_delivery_fee := 0;
  end if;

  if p_gift_wrap then v_gift_fee := c_gift_fee; end if;

  -- Cupom: só aplica desconto quando um código válido é informado.
  -- Sem cupom (NULL/vazio), nenhum desconto é aplicado.
  v_coupon_code := nullif(btrim(coalesce(p_coupon_code, '')), '');
  if v_coupon_code is not null then
    select * into v_coupon from public.coupons
      where upper(code) = upper(v_coupon_code)
      limit 1 for update;
    if found
       and v_coupon.is_active
       and (v_coupon.expires_at is null or v_coupon.expires_at >= now())
       and (v_coupon.max_uses is null or v_coupon.used_count < v_coupon.max_uses)
       and v_subtotal >= v_coupon.min_order then
      if v_coupon.discount_type = 'fixed' then
        v_coupon_disc := least(v_coupon.discount_value, v_subtotal);
      else
        v_coupon_disc := round(v_subtotal * v_coupon.discount_value / 100, 2);
      end if;
      v_coupon_applied := true;
    end if;
  end if;

  v_base_total := v_subtotal - v_coupon_disc + v_delivery_fee + v_gift_fee;
  if v_pix then
    v_pix_disc := round(v_base_total * c_pix_rate, 2);
    v_total := v_base_total - v_pix_disc;
  else
    v_total := v_base_total;
  end if;
  v_discount := v_coupon_disc + v_pix_disc;

  v_order_number := 'ZZ-' || nextval('public.order_number_seq')::text;

  insert into public.orders (
    order_number, status, payment_status, payment_method, delivery_method,
    customer_name, customer_email, customer_phone, shipping_address,
    subtotal, shipping, discount, gift_wrap, gift_fee, total, notes, profile_id
  ) values (
    v_order_number, 'pending', 'pending', p_payment_method, p_delivery_method,
    p_customer->>'name', p_customer->>'email', p_customer->>'phone', p_address,
    v_subtotal, v_delivery_fee, v_discount, p_gift_wrap, v_gift_fee, v_total, p_notes, p_profile_id
  ) returning id into v_order_id;

  if v_coupon_applied then
    update public.coupons set used_count = used_count + 1 where id = v_coupon.id;
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'quantity')::int;
    select * into v_product from public.products where id = (v_item->>'product_id')::uuid;
    v_unit := coalesce(v_product.promo_price, v_product.price);
    v_variant_id := null;
    if v_item ? 'size' and coalesce(v_item->>'size','') <> '' then
      select id into v_variant_id from public.product_variants
        where product_id = v_product.id and size = (v_item->>'size') limit 1;
    end if;
    insert into public.order_items (
      order_id, product_id, variant_id, product_name, image_path,
      size, color, unit_price, quantity
    ) values (
      v_order_id, v_product.id, v_variant_id, v_product.name,
      (select image_path from public.product_images where product_id = v_product.id order by sort_order limit 1),
      nullif(v_item->>'size',''), nullif(v_item->>'color',''), v_unit, v_qty
    );
  end loop;

  return jsonb_build_object(
    'id', v_order_id, 'order_number', v_order_number,
    'subtotal', v_subtotal, 'discount', v_discount,
    'shipping', v_delivery_fee, 'gift_fee', v_gift_fee,
    'total', v_total, 'items_count', v_items_count
  );
end;
$$;


ALTER FUNCTION public.create_order(p_customer jsonb, p_address jsonb, p_items jsonb, p_payment_method text, p_delivery_method text, p_gift_wrap boolean, p_notes text, p_profile_id uuid, p_coupon_code text) OWNER TO postgres;

--
-- Name: f_unaccent(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.f_unaccent(text) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    AS $_$
  select public.unaccent('public.unaccent'::regdictionary, $1)
$_$;


ALTER FUNCTION public.f_unaccent(text) OWNER TO postgres;

--
-- Name: get_my_orders(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_my_orders() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(jsonb_agg(o order by o.created_at desc), '[]'::jsonb)
  from (
    select
      ord.id, ord.order_number, ord.status, ord.payment_status,
      ord.payment_method, ord.delivery_method,
      ord.subtotal, ord.shipping, ord.discount, ord.gift_fee, ord.total,
      ord.created_at, ord.shipping_address,
      coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', oi.id, 'product_name', oi.product_name, 'image_path', oi.image_path,
          'size', oi.size, 'color', oi.color, 'unit_price', oi.unit_price,
          'quantity', oi.quantity
        ) order by oi.created_at)
        from public.order_items oi where oi.order_id = ord.id
      ), '[]'::jsonb) as items
    from public.orders ord
    where ord.profile_id = auth.uid()
  ) o;
$$;


ALTER FUNCTION public.get_my_orders() OWNER TO postgres;

--
-- Name: get_orders_by_email(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_orders_by_email(p_email text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(jsonb_agg(o order by o.created_at desc), '[]'::jsonb)
  from (
    select
      ord.id, ord.order_number, ord.status, ord.payment_status,
      ord.payment_method, ord.delivery_method,
      ord.subtotal, ord.shipping, ord.discount, ord.gift_fee, ord.total,
      ord.created_at, ord.shipping_address,
      coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', oi.id, 'product_name', oi.product_name, 'image_path', oi.image_path,
          'size', oi.size, 'color', oi.color, 'unit_price', oi.unit_price,
          'quantity', oi.quantity
        ) order by oi.created_at)
        from public.order_items oi where oi.order_id = ord.id
      ), '[]'::jsonb) as items
    from public.orders ord
    where lower(ord.customer_email) = lower(p_email)
  ) o;
$$;


ALTER FUNCTION public.get_orders_by_email(p_email text) OWNER TO postgres;

--
-- Name: guard_register_update(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.guard_register_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  if old.status = 'closed' then
    raise exception 'Caixa já fechado é imutável.';
  end if;
  if new.operator_id <> old.operator_id
     or new.opening_amount <> old.opening_amount
     or new.opened_at <> old.opened_at then
    raise exception 'Dados de abertura do caixa não podem ser alterados.';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.guard_register_update() OWNER TO postgres;

--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  insert into public.profiles (id, email, full_name, first_name, last_name, phone)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'full_name', null),
    coalesce(new.raw_user_meta_data ->> 'first_name', null),
    coalesce(new.raw_user_meta_data ->> 'last_name', null),
    coalesce(new.raw_user_meta_data ->> 'phone', null)
  )
  on conflict (id) do nothing;
  return new;
end;
$$;


ALTER FUNCTION public.handle_new_user() OWNER TO postgres;

--
-- Name: increment_coupon_usage(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.increment_coupon_usage(p_code text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  update public.coupons
  set used_count = used_count + 1
  where upper(code) = upper(p_code)
    and is_active = true
    and (max_uses is null or used_count < max_uses);
end;
$$;


ALTER FUNCTION public.increment_coupon_usage(p_code text) OWNER TO postgres;

--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from public.admin_profiles
    where id = auth.uid() and is_active = true
  );
$$;


ALTER FUNCTION public.is_admin() OWNER TO postgres;

--
-- Name: is_cash_operator(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.is_cash_operator() RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from public.admin_profiles ap
    where ap.id = auth.uid()
      and ap.is_active = true
      and ap.role in ('owner','admin','manager','gerente','caixa')
  );
$$;


ALTER FUNCTION public.is_cash_operator() OWNER TO postgres;

--
-- Name: list_cash_operators(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.list_cash_operators() RETURNS TABLE(id uuid, full_name text, email text, role text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select ap.id, ap.full_name, ap.email, ap.role
  from public.admin_profiles ap
  where ap.is_active = true
    and ap.role in ('owner','admin','manager','gerente','caixa')
    and public.is_cash_operator()  -- só devolve dados se o solicitante for operador
  order by ap.full_name nulls last;
$$;


ALTER FUNCTION public.list_cash_operators() OWNER TO postgres;

--
-- Name: search_product_ids(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.search_product_ids(term text) RETURNS SETOF uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select p.id
  from public.products p
  where p.status = 'ativo'
    and (
      term is null
      or btrim(term) = ''
      or lower(public.f_unaccent(coalesce(p.name, '')))        like '%' || lower(public.f_unaccent(term)) || '%'
      or lower(public.f_unaccent(coalesce(p.brand, '')))       like '%' || lower(public.f_unaccent(term)) || '%'
      or lower(public.f_unaccent(coalesce(p.sku, '')))         like '%' || lower(public.f_unaccent(term)) || '%'
      or lower(public.f_unaccent(coalesce(p.color, '')))       like '%' || lower(public.f_unaccent(term)) || '%'
      or lower(public.f_unaccent(coalesce(p.description, ''))) like '%' || lower(public.f_unaccent(term)) || '%'
    )
  order by
    (lower(public.f_unaccent(coalesce(p.name, ''))) like lower(public.f_unaccent(term)) || '%') desc,
    p.created_at desc;
$$;


ALTER FUNCTION public.search_product_ids(term text) OWNER TO postgres;

--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


ALTER FUNCTION public.set_updated_at() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: addresses; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.addresses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    profile_id uuid NOT NULL,
    label text,
    recipient_name text,
    street text NOT NULL,
    number text,
    complement text,
    neighborhood text,
    city text NOT NULL,
    state text NOT NULL,
    zip_code text NOT NULL,
    is_default boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.addresses OWNER TO postgres;

--
-- Name: admin_profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.admin_profiles (
    id uuid NOT NULL,
    full_name text,
    email text,
    role text DEFAULT 'admin'::text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT admin_profiles_role_check CHECK ((role = ANY (ARRAY['admin'::text, 'owner'::text, 'staff'::text])))
);


ALTER TABLE public.admin_profiles OWNER TO postgres;

--
-- Name: cart_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cart_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    profile_id uuid NOT NULL,
    product_id uuid NOT NULL,
    variant_id uuid,
    quantity integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT cart_items_quantity_check CHECK ((quantity > 0))
);


ALTER TABLE public.cart_items OWNER TO postgres;

--
-- Name: cash_audit_log; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cash_audit_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    register_id uuid,
    action text NOT NULL,
    entity text NOT NULL,
    entity_id uuid,
    actor_id uuid DEFAULT auth.uid() NOT NULL,
    actor_name text,
    snapshot jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.cash_audit_log OWNER TO postgres;

--
-- Name: cash_closings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cash_closings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    register_id uuid NOT NULL,
    opening_amount numeric(12,2) DEFAULT 0 NOT NULL,
    total_sales_cash numeric(12,2) DEFAULT 0 NOT NULL,
    total_sales_pix numeric(12,2) DEFAULT 0 NOT NULL,
    total_sales_card numeric(12,2) DEFAULT 0 NOT NULL,
    total_supply numeric(12,2) DEFAULT 0 NOT NULL,
    total_withdrawal numeric(12,2) DEFAULT 0 NOT NULL,
    total_expense numeric(12,2) DEFAULT 0 NOT NULL,
    total_refund numeric(12,2) DEFAULT 0 NOT NULL,
    expected_cash numeric(12,2) DEFAULT 0 NOT NULL,
    counted_cash numeric(12,2) DEFAULT 0 NOT NULL,
    difference numeric(12,2) DEFAULT 0 NOT NULL,
    notes text,
    closed_by uuid DEFAULT auth.uid() NOT NULL,
    operator_name text NOT NULL,
    closed_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.cash_closings OWNER TO postgres;

--
-- Name: cash_movements; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cash_movements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    register_id uuid NOT NULL,
    type text NOT NULL,
    direction text NOT NULL,
    amount numeric(12,2) NOT NULL,
    description text,
    order_id uuid,
    payment_method text,
    created_by uuid DEFAULT auth.uid() NOT NULL,
    operator_name text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT cash_movements_amount_check CHECK ((amount > (0)::numeric)),
    CONSTRAINT cash_movements_direction_check CHECK ((direction = ANY (ARRAY['in'::text, 'out'::text]))),
    CONSTRAINT cash_movements_type_check CHECK ((type = ANY (ARRAY['sale_cash'::text, 'sale_pix'::text, 'sale_card'::text, 'supply'::text, 'withdrawal'::text, 'expense'::text, 'refund'::text])))
);


ALTER TABLE public.cash_movements OWNER TO postgres;

--
-- Name: cash_registers; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cash_registers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    operator_id uuid NOT NULL,
    operator_name text NOT NULL,
    opening_amount numeric(12,2) DEFAULT 0 NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    opened_at timestamp with time zone DEFAULT now() NOT NULL,
    opened_by uuid DEFAULT auth.uid() NOT NULL,
    closed_at timestamp with time zone,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT cash_registers_status_check CHECK ((status = ANY (ARRAY['open'::text, 'closed'::text])))
);


ALTER TABLE public.cash_registers OWNER TO postgres;

--
-- Name: categories; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    slug text NOT NULL,
    name text NOT NULL,
    description text,
    image_path text,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.categories OWNER TO postgres;

--
-- Name: children_profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.children_profiles (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    profile_id uuid NOT NULL,
    child_name text NOT NULL,
    birth_date date,
    preferred_style text DEFAULT 'nao-informar'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    sex text DEFAULT 'nao-informar'::text NOT NULL,
    CONSTRAINT children_profiles_preferred_style_check CHECK ((preferred_style = ANY (ARRAY['menina'::text, 'menino'::text, 'unissex'::text, 'nao-informar'::text]))),
    CONSTRAINT children_profiles_sex_check CHECK ((sex = ANY (ARRAY['menino'::text, 'menina'::text, 'nao-informar'::text])))
);


ALTER TABLE public.children_profiles OWNER TO postgres;

--
-- Name: coupons; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.coupons (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    description text,
    discount_type text DEFAULT 'percent'::text NOT NULL,
    discount_value numeric(10,2) NOT NULL,
    min_order numeric(10,2) DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    max_uses integer,
    used_count integer DEFAULT 0 NOT NULL,
    CONSTRAINT coupons_discount_type_check CHECK ((discount_type = ANY (ARRAY['percent'::text, 'fixed'::text]))),
    CONSTRAINT coupons_discount_value_check CHECK ((discount_value >= (0)::numeric))
);


ALTER TABLE public.coupons OWNER TO postgres;

--
-- Name: expenses; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.expenses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    register_id uuid,
    movement_id uuid,
    description text NOT NULL,
    category text NOT NULL,
    amount numeric(12,2) NOT NULL,
    payment_method text NOT NULL,
    supplier text,
    notes text,
    receipt_url text,
    created_by uuid DEFAULT auth.uid() NOT NULL,
    operator_name text NOT NULL,
    incurred_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT expenses_amount_check CHECK ((amount > (0)::numeric)),
    CONSTRAINT expenses_category_check CHECK ((category = ANY (ARRAY['fornecedor'::text, 'embalagem'::text, 'frete'::text, 'combustivel'::text, 'manutencao'::text, 'aluguel'::text, 'agua'::text, 'energia'::text, 'internet'::text, 'marketing'::text, 'outros'::text])))
);


ALTER TABLE public.expenses OWNER TO postgres;

--
-- Name: favorites; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.favorites (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    profile_id uuid NOT NULL,
    product_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.favorites OWNER TO postgres;

--
-- Name: order_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.order_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    order_id uuid NOT NULL,
    product_id uuid,
    variant_id uuid,
    product_name text NOT NULL,
    color text,
    size text,
    unit_price numeric(10,2) NOT NULL,
    quantity integer NOT NULL,
    image_path text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT order_items_quantity_check CHECK ((quantity > 0)),
    CONSTRAINT order_items_unit_price_check CHECK ((unit_price >= (0)::numeric))
);


ALTER TABLE public.order_items OWNER TO postgres;

--
-- Name: order_number_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.order_number_seq
    START WITH 1043
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.order_number_seq OWNER TO postgres;

--
-- Name: orders; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.orders (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    profile_id uuid,
    order_number text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    payment_method text,
    subtotal numeric(10,2) DEFAULT 0 NOT NULL,
    discount numeric(10,2) DEFAULT 0 NOT NULL,
    shipping numeric(10,2) DEFAULT 0 NOT NULL,
    total numeric(10,2) DEFAULT 0 NOT NULL,
    coupon_code text,
    shipping_address jsonb,
    customer_name text,
    customer_email text,
    customer_phone text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    payment_status text DEFAULT 'pending'::text NOT NULL,
    gift_wrap boolean DEFAULT false NOT NULL,
    gift_fee numeric DEFAULT 0 NOT NULL,
    notes text,
    delivery_method text,
    origin text,
    payment_reference text,
    paid_at timestamp with time zone,
    CONSTRAINT orders_payment_status_check CHECK ((payment_status = ANY (ARRAY['pending'::text, 'paid'::text, 'refunded'::text, 'canceled'::text]))),
    CONSTRAINT orders_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'paid'::text, 'processing'::text, 'out_for_delivery'::text, 'shipped'::text, 'delivered'::text, 'canceled'::text, 'returned'::text])))
);


ALTER TABLE public.orders OWNER TO postgres;

--
-- Name: COLUMN orders.payment_reference; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.orders.payment_reference IS 'ID do pagamento no gateway (ex.: Mercado Pago). Usado para idempotência do webhook.';


--
-- Name: COLUMN orders.paid_at; Type: COMMENT; Schema: public; Owner: postgres
--

COMMENT ON COLUMN public.orders.paid_at IS 'Momento em que o pagamento foi confirmado.';


--
-- Name: product_costs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.product_costs (
    product_id uuid NOT NULL,
    cost_price numeric(10,2) DEFAULT 0 NOT NULL,
    mp_fee numeric(10,2) DEFAULT 0 NOT NULL,
    shipping_cost numeric(10,2) DEFAULT 0 NOT NULL,
    packaging_cost numeric(10,2) DEFAULT 0 NOT NULL,
    tax_cost numeric(10,2) DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.product_costs OWNER TO postgres;

--
-- Name: product_images; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.product_images (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    product_id uuid NOT NULL,
    image_path text NOT NULL,
    alt text,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.product_images OWNER TO postgres;

--
-- Name: product_reviews; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.product_reviews (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    product_id uuid NOT NULL,
    profile_id uuid,
    author_name text,
    rating integer NOT NULL,
    title text,
    body text,
    is_published boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT product_reviews_rating_check CHECK (((rating >= 1) AND (rating <= 5)))
);


ALTER TABLE public.product_reviews OWNER TO postgres;

--
-- Name: product_variants; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.product_variants (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    product_id uuid NOT NULL,
    color text,
    size text,
    sku text,
    stock integer DEFAULT 0 NOT NULL,
    price_override numeric(10,2),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT product_variants_price_override_check CHECK ((price_override >= (0)::numeric)),
    CONSTRAINT product_variants_stock_check CHECK ((stock >= 0))
);


ALTER TABLE public.product_variants OWNER TO postgres;

--
-- Name: products; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.products (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    category_id uuid,
    slug text NOT NULL,
    name text NOT NULL,
    description text,
    price numeric(10,2) NOT NULL,
    compare_at_price numeric(10,2),
    sku text,
    stock integer DEFAULT 0 NOT NULL,
    rating numeric(2,1) DEFAULT 0 NOT NULL,
    review_count integer DEFAULT 0 NOT NULL,
    is_featured boolean DEFAULT false NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    brand text,
    color text,
    pix_price numeric(10,2),
    promo_price numeric(10,2),
    barcode text,
    weight_kg numeric(10,3),
    dimensions text,
    status text DEFAULT 'ativo'::text NOT NULL,
    low_stock_threshold integer DEFAULT 5 NOT NULL,
    CONSTRAINT products_compare_at_price_check CHECK ((compare_at_price >= (0)::numeric)),
    CONSTRAINT products_pix_price_check CHECK ((pix_price >= (0)::numeric)),
    CONSTRAINT products_price_check CHECK ((price >= (0)::numeric)),
    CONSTRAINT products_promo_price_check CHECK ((promo_price >= (0)::numeric)),
    CONSTRAINT products_status_check CHECK ((status = ANY (ARRAY['ativo'::text, 'inativo'::text, 'esgotado'::text]))),
    CONSTRAINT products_stock_check CHECK ((stock >= 0)),
    CONSTRAINT products_weight_kg_check CHECK ((weight_kg >= (0)::numeric))
);


ALTER TABLE public.products OWNER TO postgres;

--
-- Name: profiles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    full_name text,
    first_name text,
    last_name text,
    email text,
    phone text,
    cpf text,
    birth_date date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    origin text,
    notes text
);


ALTER TABLE public.profiles OWNER TO postgres;

--
-- Name: store_settings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.store_settings (
    id boolean DEFAULT true NOT NULL,
    store_name text DEFAULT 'Zig Zag Baby'::text NOT NULL,
    logo_url text,
    cnpj text,
    address text,
    city text,
    state text,
    zip_code text,
    phone text,
    whatsapp text,
    instagram text,
    exchange_days integer DEFAULT 10 NOT NULL,
    exchange_policy text DEFAULT 'Trocas em até 10 dias mediante apresentação deste comprovante. A peça deve estar sem sinais de uso, com etiqueta e em perfeito estado.'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT store_settings_singleton CHECK ((id = true))
);


ALTER TABLE public.store_settings OWNER TO postgres;

--
-- Name: addresses addresses_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.addresses
    ADD CONSTRAINT addresses_pkey PRIMARY KEY (id);


--
-- Name: admin_profiles admin_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.admin_profiles
    ADD CONSTRAINT admin_profiles_pkey PRIMARY KEY (id);


--
-- Name: cart_items cart_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_pkey PRIMARY KEY (id);


--
-- Name: cart_items cart_items_profile_id_product_id_variant_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_profile_id_product_id_variant_id_key UNIQUE (profile_id, product_id, variant_id);


--
-- Name: cash_audit_log cash_audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_audit_log
    ADD CONSTRAINT cash_audit_log_pkey PRIMARY KEY (id);


--
-- Name: cash_closings cash_closings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_closings
    ADD CONSTRAINT cash_closings_pkey PRIMARY KEY (id);


--
-- Name: cash_closings cash_closings_register_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_closings
    ADD CONSTRAINT cash_closings_register_id_key UNIQUE (register_id);


--
-- Name: cash_movements cash_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_movements
    ADD CONSTRAINT cash_movements_pkey PRIMARY KEY (id);


--
-- Name: cash_registers cash_registers_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_registers
    ADD CONSTRAINT cash_registers_pkey PRIMARY KEY (id);


--
-- Name: categories categories_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_pkey PRIMARY KEY (id);


--
-- Name: categories categories_slug_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_slug_key UNIQUE (slug);


--
-- Name: children_profiles children_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.children_profiles
    ADD CONSTRAINT children_profiles_pkey PRIMARY KEY (id);


--
-- Name: coupons coupons_code_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.coupons
    ADD CONSTRAINT coupons_code_key UNIQUE (code);


--
-- Name: coupons coupons_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.coupons
    ADD CONSTRAINT coupons_pkey PRIMARY KEY (id);


--
-- Name: expenses expenses_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_pkey PRIMARY KEY (id);


--
-- Name: favorites favorites_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.favorites
    ADD CONSTRAINT favorites_pkey PRIMARY KEY (id);


--
-- Name: favorites favorites_profile_id_product_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.favorites
    ADD CONSTRAINT favorites_profile_id_product_id_key UNIQUE (profile_id, product_id);


--
-- Name: order_items order_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_pkey PRIMARY KEY (id);


--
-- Name: orders orders_order_number_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_order_number_key UNIQUE (order_number);


--
-- Name: orders orders_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (id);


--
-- Name: product_costs product_costs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_costs
    ADD CONSTRAINT product_costs_pkey PRIMARY KEY (product_id);


--
-- Name: product_images product_images_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_pkey PRIMARY KEY (id);


--
-- Name: product_reviews product_reviews_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_reviews
    ADD CONSTRAINT product_reviews_pkey PRIMARY KEY (id);


--
-- Name: product_variants product_variants_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_variants
    ADD CONSTRAINT product_variants_pkey PRIMARY KEY (id);


--
-- Name: product_variants product_variants_sku_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_variants
    ADD CONSTRAINT product_variants_sku_key UNIQUE (sku);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: products products_sku_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_sku_key UNIQUE (sku);


--
-- Name: products products_slug_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_slug_key UNIQUE (slug);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: store_settings store_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.store_settings
    ADD CONSTRAINT store_settings_pkey PRIMARY KEY (id);


--
-- Name: idx_addresses_profile_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_addresses_profile_id ON public.addresses USING btree (profile_id);


--
-- Name: idx_audit_register; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_audit_register ON public.cash_audit_log USING btree (register_id);


--
-- Name: idx_cart_items_profile_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_cart_items_profile_id ON public.cart_items USING btree (profile_id);


--
-- Name: idx_children_profiles_profile_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_children_profiles_profile_id ON public.children_profiles USING btree (profile_id);


--
-- Name: idx_expenses_category; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_expenses_category ON public.expenses USING btree (category);


--
-- Name: idx_expenses_register; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_expenses_register ON public.expenses USING btree (register_id);


--
-- Name: idx_favorites_profile_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_favorites_profile_id ON public.favorites USING btree (profile_id);


--
-- Name: idx_movements_created; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_movements_created ON public.cash_movements USING btree (created_at);


--
-- Name: idx_movements_register; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_movements_register ON public.cash_movements USING btree (register_id);


--
-- Name: idx_order_items_order_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_order_items_order_id ON public.order_items USING btree (order_id);


--
-- Name: idx_orders_profile_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_orders_profile_id ON public.orders USING btree (profile_id);


--
-- Name: idx_orders_status; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_orders_status ON public.orders USING btree (status);


--
-- Name: idx_product_images_product_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_product_images_product_id ON public.product_images USING btree (product_id);


--
-- Name: idx_product_reviews_product_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_product_reviews_product_id ON public.product_reviews USING btree (product_id);


--
-- Name: idx_product_variants_product_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_product_variants_product_id ON public.product_variants USING btree (product_id);


--
-- Name: idx_products_category_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_products_category_id ON public.products USING btree (category_id);


--
-- Name: idx_products_is_featured; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_products_is_featured ON public.products USING btree (is_featured);


--
-- Name: idx_products_name_unaccent; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_products_name_unaccent ON public.products USING btree (lower(public.f_unaccent(name)));


--
-- Name: orders_profile_id_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX orders_profile_id_idx ON public.orders USING btree (profile_id);


--
-- Name: uq_movement_order; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX uq_movement_order ON public.cash_movements USING btree (order_id) WHERE (order_id IS NOT NULL);


--
-- Name: uq_open_register_per_operator; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX uq_open_register_per_operator ON public.cash_registers USING btree (operator_id) WHERE (status = 'open'::text);


--
-- Name: cash_closings audit_cc; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_cc AFTER INSERT ON public.cash_closings FOR EACH ROW EXECUTE FUNCTION public.audit_cash_event();


--
-- Name: cash_movements audit_cm; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_cm AFTER INSERT ON public.cash_movements FOR EACH ROW EXECUTE FUNCTION public.audit_cash_event();


--
-- Name: cash_registers audit_cr; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_cr AFTER INSERT OR UPDATE ON public.cash_registers FOR EACH ROW EXECUTE FUNCTION public.audit_cash_event();


--
-- Name: expenses audit_ex; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_ex AFTER INSERT ON public.expenses FOR EACH ROW EXECUTE FUNCTION public.audit_cash_event();


--
-- Name: cash_registers guard_cr_update; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER guard_cr_update BEFORE UPDATE ON public.cash_registers FOR EACH ROW EXECUTE FUNCTION public.guard_register_update();


--
-- Name: cash_closings no_mut_closings; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER no_mut_closings BEFORE DELETE OR UPDATE ON public.cash_closings FOR EACH ROW EXECUTE FUNCTION public.block_mutations();


--
-- Name: expenses no_mut_expenses; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER no_mut_expenses BEFORE DELETE OR UPDATE ON public.expenses FOR EACH ROW EXECUTE FUNCTION public.block_mutations();


--
-- Name: cash_movements no_mut_movements; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER no_mut_movements BEFORE DELETE OR UPDATE ON public.cash_movements FOR EACH ROW EXECUTE FUNCTION public.block_mutations();


--
-- Name: addresses set_addresses_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_addresses_updated_at BEFORE UPDATE ON public.addresses FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: admin_profiles set_admin_profiles_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_admin_profiles_updated_at BEFORE UPDATE ON public.admin_profiles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: cart_items set_cart_items_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_cart_items_updated_at BEFORE UPDATE ON public.cart_items FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: categories set_categories_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_categories_updated_at BEFORE UPDATE ON public.categories FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: children_profiles set_children_profiles_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_children_profiles_updated_at BEFORE UPDATE ON public.children_profiles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: coupons set_coupons_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_coupons_updated_at BEFORE UPDATE ON public.coupons FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: orders set_orders_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_orders_updated_at BEFORE UPDATE ON public.orders FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: product_reviews set_product_reviews_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_product_reviews_updated_at BEFORE UPDATE ON public.product_reviews FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: product_variants set_product_variants_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_product_variants_updated_at BEFORE UPDATE ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: products set_products_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_products_updated_at BEFORE UPDATE ON public.products FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: profiles set_profiles_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER set_profiles_updated_at BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: addresses addresses_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.addresses
    ADD CONSTRAINT addresses_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: admin_profiles admin_profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.admin_profiles
    ADD CONSTRAINT admin_profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: cart_items cart_items_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: cart_items cart_items_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: cart_items cart_items_variant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_variant_id_fkey FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE SET NULL;


--
-- Name: cash_closings cash_closings_register_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_closings
    ADD CONSTRAINT cash_closings_register_id_fkey FOREIGN KEY (register_id) REFERENCES public.cash_registers(id) ON DELETE RESTRICT;


--
-- Name: cash_movements cash_movements_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_movements
    ADD CONSTRAINT cash_movements_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id);


--
-- Name: cash_movements cash_movements_register_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_movements
    ADD CONSTRAINT cash_movements_register_id_fkey FOREIGN KEY (register_id) REFERENCES public.cash_registers(id) ON DELETE RESTRICT;


--
-- Name: cash_registers cash_registers_operator_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cash_registers
    ADD CONSTRAINT cash_registers_operator_id_fkey FOREIGN KEY (operator_id) REFERENCES public.admin_profiles(id);


--
-- Name: children_profiles children_profiles_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.children_profiles
    ADD CONSTRAINT children_profiles_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: expenses expenses_movement_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_movement_id_fkey FOREIGN KEY (movement_id) REFERENCES public.cash_movements(id) ON DELETE SET NULL;


--
-- Name: expenses expenses_register_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_register_id_fkey FOREIGN KEY (register_id) REFERENCES public.cash_registers(id) ON DELETE RESTRICT;


--
-- Name: favorites favorites_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.favorites
    ADD CONSTRAINT favorites_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: favorites favorites_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.favorites
    ADD CONSTRAINT favorites_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: order_items order_items_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id) ON DELETE CASCADE;


--
-- Name: order_items order_items_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE SET NULL;


--
-- Name: order_items order_items_variant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_variant_id_fkey FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE SET NULL;


--
-- Name: orders orders_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: product_costs product_costs_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_costs
    ADD CONSTRAINT product_costs_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: product_images product_images_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: product_reviews product_reviews_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_reviews
    ADD CONSTRAINT product_reviews_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: product_reviews product_reviews_profile_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_reviews
    ADD CONSTRAINT product_reviews_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: product_variants product_variants_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.product_variants
    ADD CONSTRAINT product_variants_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: products products_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.categories(id) ON DELETE SET NULL;


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: addresses; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.addresses ENABLE ROW LEVEL SECURITY;

--
-- Name: addresses addresses_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY addresses_delete ON public.addresses FOR DELETE USING ((auth.uid() = profile_id));


--
-- Name: addresses addresses_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY addresses_insert ON public.addresses FOR INSERT WITH CHECK ((auth.uid() = profile_id));


--
-- Name: addresses addresses_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY addresses_select ON public.addresses FOR SELECT USING (((auth.uid() = profile_id) OR public.is_admin()));


--
-- Name: addresses addresses_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY addresses_update ON public.addresses FOR UPDATE USING ((auth.uid() = profile_id));


--
-- Name: admin_profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.admin_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: admin_profiles admin_profiles_select_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY admin_profiles_select_own ON public.admin_profiles FOR SELECT USING ((auth.uid() = id));


--
-- Name: admin_profiles admin_profiles_update_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY admin_profiles_update_own ON public.admin_profiles FOR UPDATE USING ((auth.uid() = id));


--
-- Name: cash_audit_log al_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY al_select ON public.cash_audit_log FOR SELECT USING (public.is_cash_operator());


--
-- Name: cart_items cart_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cart_delete ON public.cart_items FOR DELETE USING ((auth.uid() = profile_id));


--
-- Name: cart_items cart_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cart_insert ON public.cart_items FOR INSERT WITH CHECK ((auth.uid() = profile_id));


--
-- Name: cart_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cart_items ENABLE ROW LEVEL SECURITY;

--
-- Name: cart_items cart_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cart_select ON public.cart_items FOR SELECT USING ((auth.uid() = profile_id));


--
-- Name: cart_items cart_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cart_update ON public.cart_items FOR UPDATE USING ((auth.uid() = profile_id));


--
-- Name: cash_audit_log; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cash_audit_log ENABLE ROW LEVEL SECURITY;

--
-- Name: cash_closings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cash_closings ENABLE ROW LEVEL SECURITY;

--
-- Name: cash_movements; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cash_movements ENABLE ROW LEVEL SECURITY;

--
-- Name: cash_registers; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cash_registers ENABLE ROW LEVEL SECURITY;

--
-- Name: categories; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.categories ENABLE ROW LEVEL SECURITY;

--
-- Name: categories categories_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY categories_admin_write ON public.categories USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: categories categories_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY categories_read ON public.categories FOR SELECT USING (true);


--
-- Name: cash_closings cc_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cc_insert ON public.cash_closings FOR INSERT WITH CHECK ((public.is_cash_operator() AND (closed_by = auth.uid())));


--
-- Name: cash_closings cc_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cc_select ON public.cash_closings FOR SELECT USING (public.is_cash_operator());


--
-- Name: children_profiles children_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY children_delete ON public.children_profiles FOR DELETE USING ((EXISTS ( SELECT 1
   FROM public.profiles p
  WHERE ((p.id = children_profiles.profile_id) AND (p.id = auth.uid())))));


--
-- Name: children_profiles children_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY children_insert ON public.children_profiles FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM public.profiles p
  WHERE ((p.id = children_profiles.profile_id) AND (p.id = auth.uid())))));


--
-- Name: children_profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.children_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: children_profiles children_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY children_select ON public.children_profiles FOR SELECT USING (((EXISTS ( SELECT 1
   FROM public.profiles p
  WHERE ((p.id = children_profiles.profile_id) AND (p.id = auth.uid())))) OR public.is_admin()));


--
-- Name: children_profiles children_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY children_update ON public.children_profiles FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM public.profiles p
  WHERE ((p.id = children_profiles.profile_id) AND (p.id = auth.uid())))));


--
-- Name: cash_movements cm_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cm_insert ON public.cash_movements FOR INSERT WITH CHECK ((public.is_cash_operator() AND (created_by = auth.uid()) AND (EXISTS ( SELECT 1
   FROM public.cash_registers r
  WHERE ((r.id = cash_movements.register_id) AND (r.status = 'open'::text))))));


--
-- Name: cash_movements cm_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cm_select ON public.cash_movements FOR SELECT USING (public.is_cash_operator());


--
-- Name: coupons; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.coupons ENABLE ROW LEVEL SECURITY;

--
-- Name: coupons coupons_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY coupons_admin_write ON public.coupons USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: coupons coupons_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY coupons_read ON public.coupons FOR SELECT USING ((is_active OR public.is_admin()));


--
-- Name: cash_registers cr_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cr_insert ON public.cash_registers FOR INSERT WITH CHECK ((public.is_cash_operator() AND (opened_by = auth.uid())));


--
-- Name: cash_registers cr_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cr_select ON public.cash_registers FOR SELECT USING (public.is_cash_operator());


--
-- Name: cash_registers cr_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cr_update ON public.cash_registers FOR UPDATE USING (public.is_cash_operator()) WITH CHECK (public.is_cash_operator());


--
-- Name: expenses ex_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY ex_insert ON public.expenses FOR INSERT WITH CHECK ((public.is_cash_operator() AND (created_by = auth.uid())));


--
-- Name: expenses ex_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY ex_select ON public.expenses FOR SELECT USING (public.is_cash_operator());


--
-- Name: expenses; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;

--
-- Name: favorites; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.favorites ENABLE ROW LEVEL SECURITY;

--
-- Name: favorites favorites_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY favorites_delete ON public.favorites FOR DELETE USING ((auth.uid() = profile_id));


--
-- Name: favorites favorites_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY favorites_insert ON public.favorites FOR INSERT WITH CHECK ((auth.uid() = profile_id));


--
-- Name: favorites favorites_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY favorites_select ON public.favorites FOR SELECT USING ((auth.uid() = profile_id));


--
-- Name: order_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;

--
-- Name: order_items order_items_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY order_items_admin_write ON public.order_items USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: order_items order_items_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY order_items_insert ON public.order_items FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM public.orders o
  WHERE ((o.id = order_items.order_id) AND ((o.profile_id = auth.uid()) OR public.is_admin())))));


--
-- Name: order_items order_items_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY order_items_select ON public.order_items FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.orders o
  WHERE ((o.id = order_items.order_id) AND ((o.profile_id = auth.uid()) OR public.is_admin())))));


--
-- Name: orders; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;

--
-- Name: orders orders_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY orders_insert ON public.orders FOR INSERT WITH CHECK (((auth.uid() = profile_id) OR public.is_admin()));


--
-- Name: orders orders_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY orders_select ON public.orders FOR SELECT USING (((auth.uid() = profile_id) OR public.is_admin()));


--
-- Name: orders orders_select_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY orders_select_own ON public.orders FOR SELECT USING ((auth.uid() = profile_id));


--
-- Name: orders orders_update_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY orders_update_admin ON public.orders FOR UPDATE USING (public.is_admin());


--
-- Name: product_costs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.product_costs ENABLE ROW LEVEL SECURITY;

--
-- Name: product_costs product_costs_admin_delete; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_costs_admin_delete ON public.product_costs FOR DELETE USING (public.is_admin());


--
-- Name: product_costs product_costs_admin_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_costs_admin_insert ON public.product_costs FOR INSERT WITH CHECK (public.is_admin());


--
-- Name: product_costs product_costs_admin_select; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_costs_admin_select ON public.product_costs FOR SELECT USING (public.is_admin());


--
-- Name: product_costs product_costs_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_costs_admin_update ON public.product_costs FOR UPDATE USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: product_images; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.product_images ENABLE ROW LEVEL SECURITY;

--
-- Name: product_images product_images_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_images_admin_write ON public.product_images USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: product_images product_images_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_images_read ON public.product_images FOR SELECT USING (true);


--
-- Name: product_reviews; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.product_reviews ENABLE ROW LEVEL SECURITY;

--
-- Name: product_variants; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;

--
-- Name: product_variants product_variants_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_variants_admin_write ON public.product_variants USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: product_variants product_variants_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY product_variants_read ON public.product_variants FOR SELECT USING (true);


--
-- Name: products; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;

--
-- Name: products products_admin_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY products_admin_write ON public.products USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: products products_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY products_read ON public.products FOR SELECT USING (true);


--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles profiles_delete_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_delete_own ON public.profiles FOR DELETE USING ((auth.uid() = id));


--
-- Name: profiles profiles_insert_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_insert_own ON public.profiles FOR INSERT WITH CHECK ((auth.uid() = id));


--
-- Name: profiles profiles_select_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_select_own ON public.profiles FOR SELECT USING (((auth.uid() = id) OR public.is_admin()));


--
-- Name: profiles profiles_update_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY profiles_update_own ON public.profiles FOR UPDATE USING ((auth.uid() = id));


--
-- Name: product_reviews reviews_delete_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY reviews_delete_own ON public.product_reviews FOR DELETE USING (((auth.uid() = profile_id) OR public.is_admin()));


--
-- Name: product_reviews reviews_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY reviews_insert ON public.product_reviews FOR INSERT WITH CHECK ((auth.uid() = profile_id));


--
-- Name: product_reviews reviews_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY reviews_read ON public.product_reviews FOR SELECT USING ((is_published OR public.is_admin() OR (auth.uid() = profile_id)));


--
-- Name: product_reviews reviews_update_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY reviews_update_own ON public.product_reviews FOR UPDATE USING (((auth.uid() = profile_id) OR public.is_admin()));


--
-- Name: store_settings; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.store_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: store_settings store_settings_select_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY store_settings_select_all ON public.store_settings FOR SELECT USING (true);


--
-- Name: store_settings store_settings_write_admin; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY store_settings_write_admin ON public.store_settings USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: pg_database_owner
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION admin_create_order(p_profile_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text, p_items jsonb, p_discount numeric, p_shipping numeric, p_payment_method text, p_notes text, p_origin text, p_coupon_code text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_create_order(p_profile_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text, p_items jsonb, p_discount numeric, p_shipping numeric, p_payment_method text, p_notes text, p_origin text, p_coupon_code text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_create_order(p_profile_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text, p_items jsonb, p_discount numeric, p_shipping numeric, p_payment_method text, p_notes text, p_origin text, p_coupon_code text) TO authenticated;
GRANT ALL ON FUNCTION public.admin_create_order(p_profile_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text, p_items jsonb, p_discount numeric, p_shipping numeric, p_payment_method text, p_notes text, p_origin text, p_coupon_code text) TO service_role;


--
-- Name: FUNCTION admin_delete_order(p_order_id uuid, p_restore_stock boolean); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_delete_order(p_order_id uuid, p_restore_stock boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_delete_order(p_order_id uuid, p_restore_stock boolean) TO authenticated;
GRANT ALL ON FUNCTION public.admin_delete_order(p_order_id uuid, p_restore_stock boolean) TO service_role;


--
-- Name: FUNCTION admin_get_customer_detail(p_profile_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_get_customer_detail(p_profile_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_customer_detail(p_profile_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.admin_get_customer_detail(p_profile_id uuid) TO service_role;


--
-- Name: FUNCTION admin_list_customers(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_list_customers() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_list_customers() TO authenticated;
GRANT ALL ON FUNCTION public.admin_list_customers() TO service_role;


--
-- Name: FUNCTION admin_marketing_segments(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_marketing_segments() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_marketing_segments() TO authenticated;
GRANT ALL ON FUNCTION public.admin_marketing_segments() TO service_role;


--
-- Name: FUNCTION admin_reports(p_days integer); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.admin_reports(p_days integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_reports(p_days integer) TO authenticated;
GRANT ALL ON FUNCTION public.admin_reports(p_days integer) TO service_role;


--
-- Name: FUNCTION audit_cash_event(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.audit_cash_event() TO anon;
GRANT ALL ON FUNCTION public.audit_cash_event() TO authenticated;
GRANT ALL ON FUNCTION public.audit_cash_event() TO service_role;


--
-- Name: FUNCTION block_mutations(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.block_mutations() TO anon;
GRANT ALL ON FUNCTION public.block_mutations() TO authenticated;
GRANT ALL ON FUNCTION public.block_mutations() TO service_role;


--
-- Name: FUNCTION create_order(p_customer jsonb, p_address jsonb, p_items jsonb, p_payment_method text, p_delivery_method text, p_gift_wrap boolean, p_notes text, p_profile_id uuid, p_coupon_code text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.create_order(p_customer jsonb, p_address jsonb, p_items jsonb, p_payment_method text, p_delivery_method text, p_gift_wrap boolean, p_notes text, p_profile_id uuid, p_coupon_code text) TO anon;
GRANT ALL ON FUNCTION public.create_order(p_customer jsonb, p_address jsonb, p_items jsonb, p_payment_method text, p_delivery_method text, p_gift_wrap boolean, p_notes text, p_profile_id uuid, p_coupon_code text) TO authenticated;
GRANT ALL ON FUNCTION public.create_order(p_customer jsonb, p_address jsonb, p_items jsonb, p_payment_method text, p_delivery_method text, p_gift_wrap boolean, p_notes text, p_profile_id uuid, p_coupon_code text) TO service_role;


--
-- Name: FUNCTION f_unaccent(text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.f_unaccent(text) TO anon;
GRANT ALL ON FUNCTION public.f_unaccent(text) TO authenticated;
GRANT ALL ON FUNCTION public.f_unaccent(text) TO service_role;


--
-- Name: FUNCTION get_my_orders(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.get_my_orders() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_my_orders() TO anon;
GRANT ALL ON FUNCTION public.get_my_orders() TO authenticated;
GRANT ALL ON FUNCTION public.get_my_orders() TO service_role;


--
-- Name: FUNCTION get_orders_by_email(p_email text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.get_orders_by_email(p_email text) TO anon;
GRANT ALL ON FUNCTION public.get_orders_by_email(p_email text) TO authenticated;
GRANT ALL ON FUNCTION public.get_orders_by_email(p_email text) TO service_role;


--
-- Name: FUNCTION guard_register_update(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.guard_register_update() TO anon;
GRANT ALL ON FUNCTION public.guard_register_update() TO authenticated;
GRANT ALL ON FUNCTION public.guard_register_update() TO service_role;


--
-- Name: FUNCTION handle_new_user(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC;
GRANT ALL ON FUNCTION public.handle_new_user() TO service_role;


--
-- Name: FUNCTION increment_coupon_usage(p_code text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.increment_coupon_usage(p_code text) TO anon;
GRANT ALL ON FUNCTION public.increment_coupon_usage(p_code text) TO authenticated;
GRANT ALL ON FUNCTION public.increment_coupon_usage(p_code text) TO service_role;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_admin() TO service_role;
GRANT ALL ON FUNCTION public.is_admin() TO anon;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;


--
-- Name: FUNCTION is_cash_operator(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.is_cash_operator() TO anon;
GRANT ALL ON FUNCTION public.is_cash_operator() TO authenticated;
GRANT ALL ON FUNCTION public.is_cash_operator() TO service_role;


--
-- Name: FUNCTION list_cash_operators(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.list_cash_operators() TO anon;
GRANT ALL ON FUNCTION public.list_cash_operators() TO authenticated;
GRANT ALL ON FUNCTION public.list_cash_operators() TO service_role;


--
-- Name: FUNCTION search_product_ids(term text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.search_product_ids(term text) TO anon;
GRANT ALL ON FUNCTION public.search_product_ids(term text) TO authenticated;
GRANT ALL ON FUNCTION public.search_product_ids(term text) TO service_role;


--
-- Name: FUNCTION set_updated_at(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.set_updated_at() TO anon;
GRANT ALL ON FUNCTION public.set_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.set_updated_at() TO service_role;


--
-- Name: TABLE addresses; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.addresses TO anon;
GRANT ALL ON TABLE public.addresses TO authenticated;
GRANT ALL ON TABLE public.addresses TO service_role;


--
-- Name: TABLE admin_profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.admin_profiles TO anon;
GRANT ALL ON TABLE public.admin_profiles TO authenticated;
GRANT ALL ON TABLE public.admin_profiles TO service_role;


--
-- Name: TABLE cart_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cart_items TO anon;
GRANT ALL ON TABLE public.cart_items TO authenticated;
GRANT ALL ON TABLE public.cart_items TO service_role;


--
-- Name: TABLE cash_audit_log; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cash_audit_log TO anon;
GRANT ALL ON TABLE public.cash_audit_log TO authenticated;
GRANT ALL ON TABLE public.cash_audit_log TO service_role;


--
-- Name: TABLE cash_closings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cash_closings TO anon;
GRANT ALL ON TABLE public.cash_closings TO authenticated;
GRANT ALL ON TABLE public.cash_closings TO service_role;


--
-- Name: TABLE cash_movements; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cash_movements TO anon;
GRANT ALL ON TABLE public.cash_movements TO authenticated;
GRANT ALL ON TABLE public.cash_movements TO service_role;


--
-- Name: TABLE cash_registers; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cash_registers TO anon;
GRANT ALL ON TABLE public.cash_registers TO authenticated;
GRANT ALL ON TABLE public.cash_registers TO service_role;


--
-- Name: TABLE categories; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.categories TO anon;
GRANT ALL ON TABLE public.categories TO authenticated;
GRANT ALL ON TABLE public.categories TO service_role;


--
-- Name: TABLE children_profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.children_profiles TO anon;
GRANT ALL ON TABLE public.children_profiles TO authenticated;
GRANT ALL ON TABLE public.children_profiles TO service_role;


--
-- Name: TABLE coupons; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.coupons TO anon;
GRANT ALL ON TABLE public.coupons TO authenticated;
GRANT ALL ON TABLE public.coupons TO service_role;


--
-- Name: TABLE expenses; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.expenses TO anon;
GRANT ALL ON TABLE public.expenses TO authenticated;
GRANT ALL ON TABLE public.expenses TO service_role;


--
-- Name: TABLE favorites; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.favorites TO anon;
GRANT ALL ON TABLE public.favorites TO authenticated;
GRANT ALL ON TABLE public.favorites TO service_role;


--
-- Name: TABLE order_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.order_items TO anon;
GRANT ALL ON TABLE public.order_items TO authenticated;
GRANT ALL ON TABLE public.order_items TO service_role;


--
-- Name: SEQUENCE order_number_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.order_number_seq TO anon;
GRANT ALL ON SEQUENCE public.order_number_seq TO authenticated;
GRANT ALL ON SEQUENCE public.order_number_seq TO service_role;


--
-- Name: TABLE orders; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.orders TO anon;
GRANT ALL ON TABLE public.orders TO authenticated;
GRANT ALL ON TABLE public.orders TO service_role;


--
-- Name: TABLE product_costs; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.product_costs TO anon;
GRANT ALL ON TABLE public.product_costs TO authenticated;
GRANT ALL ON TABLE public.product_costs TO service_role;


--
-- Name: TABLE product_images; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.product_images TO anon;
GRANT ALL ON TABLE public.product_images TO authenticated;
GRANT ALL ON TABLE public.product_images TO service_role;


--
-- Name: TABLE product_reviews; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.product_reviews TO anon;
GRANT ALL ON TABLE public.product_reviews TO authenticated;
GRANT ALL ON TABLE public.product_reviews TO service_role;


--
-- Name: TABLE product_variants; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.product_variants TO anon;
GRANT ALL ON TABLE public.product_variants TO authenticated;
GRANT ALL ON TABLE public.product_variants TO service_role;


--
-- Name: TABLE products; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.products TO anon;
GRANT ALL ON TABLE public.products TO authenticated;
GRANT ALL ON TABLE public.products TO service_role;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.profiles TO anon;
GRANT ALL ON TABLE public.profiles TO authenticated;
GRANT ALL ON TABLE public.profiles TO service_role;


--
-- Name: TABLE store_settings; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.store_settings TO anon;
GRANT ALL ON TABLE public.store_settings TO authenticated;
GRANT ALL ON TABLE public.store_settings TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--



--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--



--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--



--
-- PostgreSQL database dump complete
--



-- =====================================================================
-- Personalizacoes nos schemas auth e storage
-- =====================================================================

-- auth: gatilho que cria o perfil ao cadastrar usuario
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- storage: buckets (apenas configuracao, sem arquivos)
insert into storage.buckets (id, name, public)
values ('product-images', 'product-images', true),
       ('expense-receipts', 'expense-receipts', false)
on conflict (id) do nothing;

-- storage: politicas RLS em storage.objects
drop policy if exists er_insert on storage.objects;
create policy er_insert on storage.objects for insert to public
  with check ((bucket_id = 'expense-receipts'::text) and public.is_cash_operator());
drop policy if exists er_select on storage.objects;
create policy er_select on storage.objects for select to public
  using ((bucket_id = 'expense-receipts'::text) and public.is_cash_operator());
drop policy if exists product_images_admin_delete on storage.objects;
create policy product_images_admin_delete on storage.objects for delete to public
  using ((bucket_id = 'product-images'::text) and public.is_admin());
drop policy if exists product_images_admin_insert on storage.objects;
create policy product_images_admin_insert on storage.objects for insert to public
  with check ((bucket_id = 'product-images'::text) and public.is_admin());
drop policy if exists product_images_admin_update on storage.objects;
create policy product_images_admin_update on storage.objects for update to public
  using ((bucket_id = 'product-images'::text) and public.is_admin());
drop policy if exists product_images_public_read on storage.objects;
create policy product_images_public_read on storage.objects for select to public
  using ((bucket_id = 'product-images'::text) and ((storage.foldername(name))[1] = 'products'::text));
