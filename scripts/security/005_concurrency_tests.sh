#!/usr/bin/env bash
# =============================================================================
# Zig Zag Baby - 005 Testes de concorrência (sessões independentes)
# -----------------------------------------------------------------------------
# NUNCA EXECUTAR EM PRODUÇÃO. Chamado pelo run_isolated_tests.sh.
# Uma única transação não prova concorrência: aqui cada compra roda numa
# conexão psql própria, em paralelo, com commit real (banco isolado).
#
# Cenários:
#   1. Última unidade disputada por 2 clientes -> 1 pedido, estoque 0.
#   2. Mesma chave de idempotência enviada 5x em paralelo -> 1 pedido,
#      estoque baixa uma vez, mesmo código de vinculação em todas as respostas.
#   3. Cupom com limite 1 usado por 4 compradores em paralelo -> 1 uso.
# Ao final, remove as fixtures e os pedidos criados (só e-mails @zz-test.invalid).
# =============================================================================
set -euo pipefail

: "${ZZ_TEST_DB_URL:?Defina ZZ_TEST_DB_URL (banco local do Supabase CLI)}"
case "$ZZ_TEST_DB_URL" in
  *@127.0.0.1:*|*@localhost:*) ;;
  *) echo "Recusado: ZZ_TEST_DB_URL precisa apontar para 127.0.0.1/localhost." >&2; exit 2 ;;
esac
export PGOPTIONS="-c zz.isolated_test=yes"
PSQL=(psql "$ZZ_TEST_DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A)
OUT="$(mktemp -d)"
FAIL=0

P_LAST=00000000-0000-4000-b000-0000000000c1
P_IDEM=00000000-0000-4000-b000-0000000000c2
P_COUP=00000000-0000-4000-b000-0000000000c3
KEY=22222222-2222-4222-8222-222222222222

check() { # rótulo, condição SQL
  local ok
  ok="$("${PSQL[@]}" -c "select ($2)::text")"
  if [ "$ok" = "true" ]; then echo "PASS  $1"; else echo "FAIL  $1"; FAIL=1; fi
}

cleanup() {
  "${PSQL[@]}" <<SQL >/dev/null
delete from public.order_items where order_id in (select id from public.orders where customer_email like '%@zz-test.invalid');
delete from public.orders where customer_email like '%@zz-test.invalid';
delete from public.coupons where code = 'ZZCONC1';
delete from public.products where id in ('$P_LAST', '$P_IDEM', '$P_COUP');
SQL
}
trap cleanup EXIT

"${PSQL[@]}" <<SQL >/dev/null
do \$\$ begin
  if exists (select 1 from auth.users where email not like '%@zz-test.invalid') then
    raise exception 'Há usuários reais neste banco: isto não é um ambiente isolado.';
  end if;
end \$\$;
insert into public.products (id, slug, name, color, price, promo_price, stock, status) values
  ('$P_LAST', 'zz-conc-last', 'Última Unidade', null, 100, null, 1, 'ativo'),
  ('$P_IDEM', 'zz-conc-idem', 'Idempotência', null, 50, null, 100, 'ativo'),
  ('$P_COUP', 'zz-conc-coup', 'Cupom Limitado', null, 50, null, 100, 'ativo');
insert into public.coupons (code, discount_type, discount_value, min_order, max_uses, used_count, is_active)
values ('ZZCONC1', 'percent', 10, 0, 1, 0, true);
SQL

buy() { # arquivo de saída, telefone, produto, cupom, chave
  local coupon="null" key="null"
  [ -n "${4:-}" ] && coupon="'$4'"
  [ -n "${5:-}" ] && key="'$5'"
  "${PSQL[@]}" > "$1" 2>&1 <<SQL || true
select set_config('request.jwt.claims', '{"role":"anon"}', false);
set role anon;
select pg_sleep(1);
select public.create_order(
  '{"name":"Cliente Concorrente","email":"conc@zz-test.invalid","phone":"$2"}'::jsonb,
  '{"cep":"35790-000","street":"Rua das Flores","number":"120","district":"Centro","city":"Curvelo","state":"MG"}'::jsonb,
  '[{"product_id":"$3","size":"Único","color":"Único","quantity":1}]'::jsonb,
  'cash', 'today', false, null, null, $coupon, $key);
SQL
}

echo "== 1. Última unidade (2 clientes) =="
buy "$OUT/l1" 38999100001 "$P_LAST" & buy "$OUT/l2" 38999100002 "$P_LAST" & wait
check "1a exatamente 1 pedido criado" \
  "(select count(*) from public.order_items where product_id = '$P_LAST') = 1"
check "1b estoque final 0 (nunca negativo)" \
  "(select stock from public.products where id = '$P_LAST') = 0"
if [ "$(grep -l 'Estoque insuficiente para Última Unidade' "$OUT/l1" "$OUT/l2" | wc -l)" -eq 1 ]; then
  echo "PASS  1c o perdedor recebeu 'Estoque insuficiente'"; else echo "FAIL  1c mensagem do perdedor"; FAIL=1; fi

echo "== 2. Mesma chave de idempotência (5 envios) =="
for i in 1 2 3 4 5; do buy "$OUT/k$i" 38999100010 "$P_IDEM" "" "$KEY" & done; wait
check "2a exatamente 1 pedido para a chave" \
  "(select count(*) from public.order_items where product_id = '$P_IDEM') = 1"
check "2b estoque baixou uma vez (100 -> 99)" \
  "(select stock from public.products where id = '$P_IDEM') = 99"
codes="$(grep -ho '"claim_code": *"[A-Z0-9-]*"' "$OUT"/k? | sort -u | wc -l)"
answers="$(grep -l '"claim_code"' "$OUT"/k? | wc -l)"
if [ "$codes" -eq 1 ] && [ "$answers" -eq 5 ]; then
  echo "PASS  2c as 5 respostas trazem o mesmo código"; else echo "FAIL  2c códigos distintos=$codes respostas=$answers"; FAIL=1; fi

echo "== 3. Cupom com limite 1 (4 compradores) =="
for i in 1 2 3 4; do buy "$OUT/c$i" "3899910002$i" "$P_COUP" ZZCONC1 & done; wait
check "3a used_count = 1" "(select used_count from public.coupons where code = 'ZZCONC1') = 1"
check "3b exatamente 1 pedido com o cupom" \
  "(select count(*) from public.orders where coupon_code = 'ZZCONC1') = 1"
check "3c estoque só do pedido aceito (100 -> 99)" \
  "(select stock from public.products where id = '$P_COUP') = 99"
if [ "$(grep -l 'Este cupom atingiu o limite de usos.' "$OUT"/c? | wc -l)" -eq 3 ]; then
  echo "PASS  3d os 3 demais receberam 'limite de usos'"; else echo "FAIL  3d mensagens dos recusados"; FAIL=1; fi

rm -rf "$OUT"
if [ "$FAIL" -ne 0 ]; then echo "Concorrência: FALHOU"; exit 1; fi
echo "Concorrência: todos os cenários passaram"
