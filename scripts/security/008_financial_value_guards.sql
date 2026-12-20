-- 008: recusa valores financeiros inválidos (NaN, Infinity, negativos, acima do limite)
-- em pedidos e itens de pedido. Vale para qualquer caminho de gravação
-- (checkout do site e pedido manual), porque a restrição fica na tabela.
-- Como as funções de pedido rodam numa única transação, a violação desfaz
-- também a baixa de estoque e qualquer lançamento feito antes do insert.
--
-- Observação do Postgres: 'NaN' é considerado MAIOR que qualquer número, então
-- checagens como "valor >= 0" deixam NaN passar. Por isso o limite superior
-- e a comparação explícita com 'NaN'.
--
-- Limite: 99.999.999,99 (máximo de numeric(10,2), tipo das colunas de pedido).
-- Rollback: 008_rollback.sql

do $$
declare v_bad int;
begin
  select count(*) into v_bad from public.orders
   where not (subtotal is null or (subtotal <> 'NaN'::numeric and subtotal between 0 and 99999999.99))
      or not (discount is null or (discount <> 'NaN'::numeric and discount between 0 and 99999999.99))
      or not (shipping is null or (shipping <> 'NaN'::numeric and shipping between 0 and 99999999.99))
      or not (total    is null or (total    <> 'NaN'::numeric and total    between 0 and 99999999.99))
      or not (gift_fee is null or (gift_fee <> 'NaN'::numeric and gift_fee between 0 and 99999999.99));
  if v_bad > 0 then
    raise exception '008: % pedido(s) com valores inválidos. Corrija antes de aplicar.', v_bad;
  end if;

  select count(*) into v_bad from public.order_items
   where not (unit_price is null or (unit_price <> 'NaN'::numeric and unit_price between 0 and 99999999.99));
  if v_bad > 0 then
    raise exception '008: % item(ns) com preço inválido. Corrija antes de aplicar.', v_bad;
  end if;
end $$;

alter table public.orders
  drop constraint if exists zz_orders_valores_financeiros_validos;
alter table public.orders
  add constraint zz_orders_valores_financeiros_validos check (
        (subtotal is null or (subtotal <> 'NaN'::numeric and subtotal between 0 and 99999999.99))
    and (discount is null or (discount <> 'NaN'::numeric and discount between 0 and 99999999.99))
    and (shipping is null or (shipping <> 'NaN'::numeric and shipping between 0 and 99999999.99))
    and (total    is null or (total    <> 'NaN'::numeric and total    between 0 and 99999999.99))
    and (gift_fee is null or (gift_fee <> 'NaN'::numeric and gift_fee between 0 and 99999999.99))
  );

alter table public.order_items
  drop constraint if exists zz_order_items_preco_valido;
alter table public.order_items
  add constraint zz_order_items_preco_valido check (
    unit_price is null or (unit_price <> 'NaN'::numeric and unit_price between 0 and 99999999.99)
  );
