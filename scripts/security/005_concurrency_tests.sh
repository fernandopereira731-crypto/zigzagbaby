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
#   4. Última unidade de uma variação (2 clientes) -> 1 pedido, variação 0,
#      estoque geral do produto intacto (só a variação conta).
#   5. Última unidade disputada entre o site e o painel (pedido manual).
#   6. Itens repetidos no mesmo pedido (painel e site) disputando o estoque.
#   7. Rajada de 6 compradores para 3 unidades -> 3 pedidos, estoque 0.
#   8. Edição de produto no painel ao mesmo tempo que uma venda: a gravação
#      condicional do painel nunca devolve a unidade vendida.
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
P_VAR=00000000-0000-4000-b000-0000000000c4
V_VAR=00000000-0000-4000-b000-0000000000d4
P_MIX=00000000-0000-4000-b000-0000000000c5
P_REP=00000000-0000-4000-b000-0000000000c6
P_BURST=00000000-0000-4000-b000-0000000000c7
P_EDIT=00000000-0000-4000-b000-0000000000c8
V_EDIT=00000000-0000-4000-b000-0000000000d8
P_RACE=00000000-0000-4000-b000-0000000000c9
V_RACE=00000000-0000-4000-b000-0000000000d9
ADMIN=00000000-0000-4000-a000-0000000000f1
ALL_P="'$P_LAST','$P_IDEM','$P_COUP','$P_VAR','$P_MIX','$P_REP','$P_BURST','$P_EDIT','$P_RACE'"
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
delete from public.products where id in ($ALL_P);
-- O admin fictício pode ser o único dono no banco de teste; a trava de
-- "último proprietário" é desligada só nesta sessão para removê-lo.
set session_replication_role = replica;
delete from public.admin_profiles where id = '$ADMIN';
delete from public.profiles where id = '$ADMIN';
delete from auth.users where id = '$ADMIN';
set session_replication_role = origin;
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
  ('$P_COUP', 'zz-conc-coup', 'Cupom Limitado', null, 50, null, 100, 'ativo'),
  ('$P_VAR', 'zz-conc-var', 'Variação Única', null, 80, null, 500, 'ativo'),
  ('$P_MIX', 'zz-conc-mix', 'Site x Painel', null, 60, null, 1, 'ativo'),
  ('$P_REP', 'zz-conc-rep', 'Itens Repetidos', null, 40, null, 3, 'ativo'),
  ('$P_BURST', 'zz-conc-burst', 'Rajada', null, 30, null, 3, 'ativo'),
  ('$P_EDIT', 'zz-conc-edit', 'Edição x Venda', null, 70, null, 500, 'ativo'),
  ('$P_RACE', 'zz-conc-race', 'Edição x Venda (corrida)', null, 70, null, 500, 'ativo');
insert into public.product_variants (id, product_id, color, size, stock) values
  ('$V_VAR', '$P_VAR', null, 'M', 1),
  ('$V_EDIT', '$P_EDIT', null, 'G', 5),
  ('$V_RACE', '$P_RACE', null, 'G', 5);
insert into public.coupons (code, discount_type, discount_value, min_order, max_uses, used_count, is_active)
values ('ZZCONC1', 'percent', 10, 0, 1, 0, true);
insert into auth.users (id, instance_id, aud, role, email, encrypted_password,
                        email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values ('$ADMIN', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
        'conc-admin@zz-test.invalid', '', now(), '{}'::jsonb, '{"full_name":"Admin Concorrência"}'::jsonb, now(), now());
insert into public.admin_profiles (id, email, full_name, role, is_active)
values ('$ADMIN', 'conc-admin@zz-test.invalid', 'Admin Concorrência', 'owner', true)
on conflict (id) do update set role = 'owner', is_active = true;
SQL

# Sessão do painel: usuário autenticado com papel de admin, sujeito à RLS.
as_admin() { # arquivo de saída, segundos de espera, SQL
  "${PSQL[@]}" > "$1" 2>&1 <<SQL || true
select set_config('request.jwt.claims', '{"sub":"$ADMIN","role":"authenticated"}', false);
select set_config('request.jwt.claim.sub', '$ADMIN', false);
set role authenticated;
select pg_sleep($2);
$3
SQL
}

# Pedido manual do painel (preço negociado vem do painel). $3 = itens JSON.
admin_order() { # arquivo de saída, segundos de espera, itens
  as_admin "$1" "$2" "select public.admin_create_order(null, 'Cliente Balcão', '38999100099',
    'conc@zz-test.invalid', '$3'::jsonb, 0, 0, 'cash', null, 'whatsapp', null);"
}

# Compra no site com itens arbitrários. $3 = itens JSON.
buy_items() { # arquivo de saída, telefone, itens
  "${PSQL[@]}" > "$1" 2>&1 <<SQL || true
select set_config('request.jwt.claims', '{"role":"anon"}', false);
set role anon;
select pg_sleep(1);
select public.create_order(
  '{"name":"Cliente Concorrente","email":"conc@zz-test.invalid","phone":"$2"}'::jsonb,
  '{"cep":"35790-000","street":"Rua das Flores","number":"120","district":"Centro","city":"Curvelo","state":"MG"}'::jsonb,
  '$3'::jsonb, 'cash', 'today', false, null, null, null, null);
SQL
}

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

echo "== 4. Última unidade de uma variação (2 clientes) =="
VITEM="[{\"product_id\":\"$P_VAR\",\"variant_id\":\"$V_VAR\",\"size\":\"M\",\"color\":\"Único\",\"quantity\":1}]"
buy_items "$OUT/v1" 38999100031 "$VITEM" & buy_items "$OUT/v2" 38999100032 "$VITEM" & wait
check "4a exatamente 1 pedido da variação" \
  "(select count(*) from public.order_items where variant_id = '$V_VAR') = 1"
check "4b estoque da variação 0 (nunca negativo)" \
  "(select stock from public.product_variants where id = '$V_VAR') = 0"
check "4c estoque geral do produto intacto (só a variação conta)" \
  "(select stock from public.products where id = '$P_VAR') = 500"
if [ "$(grep -l 'Estoque insuficiente' "$OUT/v1" "$OUT/v2" | wc -l)" -eq 1 ]; then
  echo "PASS  4d o perdedor recebeu 'Estoque insuficiente'"; else echo "FAIL  4d mensagem do perdedor"; FAIL=1; fi

echo "== 5. Última unidade: site x painel =="
MITEM_SITE="[{\"product_id\":\"$P_MIX\",\"size\":\"Único\",\"color\":\"Único\",\"quantity\":1}]"
MITEM_ADM="[{\"product_id\":\"$P_MIX\",\"product_name\":\"Site x Painel\",\"quantity\":1,\"unit_price\":55}]"
buy_items "$OUT/m1" 38999100041 "$MITEM_SITE" & admin_order "$OUT/m2" 1 "$MITEM_ADM" & wait
check "5a exatamente 1 pedido (site ou painel)" \
  "(select count(*) from public.order_items where product_id = '$P_MIX') = 1"
check "5b estoque final 0 (nunca negativo)" \
  "(select stock from public.products where id = '$P_MIX') = 0"
if [ "$(grep -l 'Estoque insuficiente' "$OUT/m1" "$OUT/m2" | wc -l)" -eq 1 ]; then
  echo "PASS  5c o lado perdedor recebeu 'Estoque insuficiente'"; else echo "FAIL  5c mensagem do perdedor"; cat "$OUT/m1" "$OUT/m2"; FAIL=1; fi
if grep -q 'deadlock' "$OUT/m1" "$OUT/m2"; then echo "FAIL  5d deadlock entre site e painel"; FAIL=1; else echo "PASS  5d sem deadlock"; fi

echo "== 6. Itens repetidos no mesmo pedido (estoque 3) =="
RITEM_ADM="[{\"product_id\":\"$P_REP\",\"product_name\":\"Itens Repetidos\",\"quantity\":1,\"unit_price\":40},{\"product_id\":\"$P_REP\",\"product_name\":\"Itens Repetidos\",\"quantity\":1,\"unit_price\":40}]"
RITEM_SITE="[{\"product_id\":\"$P_REP\",\"size\":\"Único\",\"color\":\"Único\",\"quantity\":1},{\"product_id\":\"$P_REP\",\"size\":\"Único\",\"color\":\"Único\",\"quantity\":1}]"
admin_order "$OUT/r1" 1 "$RITEM_ADM" & buy_items "$OUT/r2" 38999100051 "$RITEM_SITE" & wait
check "6a só um dos pedidos de 2+2 unidades passou" \
  "(select coalesce(sum(quantity), 0) from public.order_items where product_id = '$P_REP') = 2"
check "6b estoque 3 -> 1 (somou as linhas repetidas)" \
  "(select stock from public.products where id = '$P_REP') = 1"
if [ "$(grep -l 'Estoque insuficiente' "$OUT/r1" "$OUT/r2" | wc -l)" -eq 1 ]; then
  echo "PASS  6c o outro pedido foi recusado"; else echo "FAIL  6c recusa do segundo pedido"; cat "$OUT/r1" "$OUT/r2"; FAIL=1; fi
admin_order "$OUT/r3" 0 "$RITEM_ADM"
check "6d painel recusa 1+1 quando só resta 1" \
  "(select stock from public.products where id = '$P_REP') = 1"

echo "== 7. Rajada: 6 compradores para 3 unidades =="
BITEM="[{\"product_id\":\"$P_BURST\",\"size\":\"Único\",\"color\":\"Único\",\"quantity\":1}]"
for i in 1 2 3 4 5 6; do buy_items "$OUT/b$i" "3899910006$i" "$BITEM" & done; wait
check "7a exatamente 3 pedidos" \
  "(select count(*) from public.order_items where product_id = '$P_BURST') = 3"
check "7b estoque final 0" "(select stock from public.products where id = '$P_BURST') = 0"
check "7c nenhum estoque negativo nas fixtures" \
  "not exists (select 1 from public.products where id in ($ALL_P) and stock < 0)
   and not exists (select 1 from public.product_variants where product_id in ($ALL_P) and stock < 0)"

# Gravação do painel (products-service.replaceVariants): só grava o estoque se
# o banco ainda tiver o valor lido ao abrir o produto (aqui, 5).
CAS="with u as (update public.product_variants set stock = 9, updated_at = now()
               where id = '%s' and stock = 5 returning 1) select 'rows=' || count(*) from u;"

echo "== 8. Edição no painel x venda =="
EITEM="[{\"product_id\":\"$P_EDIT\",\"variant_id\":\"$V_EDIT\",\"size\":\"G\",\"color\":\"Único\",\"quantity\":1}]"
buy_items "$OUT/e1" 38999100071 "$EITEM" & as_admin "$OUT/e2" 2 "$(printf "$CAS" "$V_EDIT")" & wait
check "8a venda concluída antes do salvamento (5 -> 4)" \
  "(select count(*) from public.order_items where variant_id = '$V_EDIT') = 1"
if grep -q 'rows=0' "$OUT/e2"; then echo "PASS  8b painel recusou gravar sobre valor desatualizado"; else echo "FAIL  8b painel gravou sobre a venda"; cat "$OUT/e2"; FAIL=1; fi
check "8c a unidade vendida não voltou ao estoque (fica 4)" \
  "(select stock from public.product_variants where id = '$V_EDIT') = 4"
as_admin "$OUT/e3" 0 "with u as (update public.product_variants set stock = 9 where id = '$V_EDIT' and stock = 4 returning 1) select 'rows=' || count(*) from u;"
if grep -q 'rows=1' "$OUT/e3"; then echo "PASS  8d com o valor atual, o painel grava normalmente (4 -> 9)"; else echo "FAIL  8d"; cat "$OUT/e3"; FAIL=1; fi

RITEM="[{\"product_id\":\"$P_RACE\",\"variant_id\":\"$V_RACE\",\"size\":\"G\",\"color\":\"Único\",\"quantity\":1}]"
buy_items "$OUT/x1" 38999100072 "$RITEM" & as_admin "$OUT/x2" 1 "$(printf "$CAS" "$V_RACE")" & wait
check "8e corrida real: estoque é 4 (venda antes) ou 8 (edição antes), nunca 5 ou 9" \
  "(select stock from public.product_variants where id = '$V_RACE') in (4, 8)"
check "8f a venda da corrida foi registrada" \
  "(select count(*) from public.order_items where variant_id = '$V_RACE') = 1"

rm -rf "$OUT"
if [ "$FAIL" -ne 0 ]; then echo "Concorrência: FALHOU"; exit 1; fi
echo "Concorrência: todos os cenários passaram"
