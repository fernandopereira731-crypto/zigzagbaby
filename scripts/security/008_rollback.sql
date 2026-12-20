-- Desfaz a 008. Não mexe em dados nem nas proteções das migrações anteriores.
alter table public.orders      drop constraint if exists zz_orders_valores_financeiros_validos;
alter table public.order_items drop constraint if exists zz_order_items_preco_valido;
