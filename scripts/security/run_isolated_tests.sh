#!/usr/bin/env bash
# =============================================================================
# Zig Zag Baby - Ciclo completo de testes em banco ISOLADO
# -----------------------------------------------------------------------------
# NUNCA EXECUTAR EM PRODUÇÃO. Só aceita 127.0.0.1/localhost.
# Pré-requisito: banco local do Supabase CLI (Docker, gratuito) com o schema
# de produção carregado SEM dados (ver LEIA-ME.md).
#
# Ciclo:
#   1. foto do estado original (funções, donos, ACLs, políticas)
#   2. aplica 002 -> segunda aplicação precisa ser recusada
#   3. 004 (seção 003 = SKIP) -> aplica 003 -> 004 completo -> 005 concorrência
#   4. 003_rollback -> 002_rollback -> foto igual à original
#   5. reaplica 002 e 003 -> 004 -> 005
#   6. emergência: 003_rollback -> 002_emergency -> create_order original
#      -> 002_rollback -> foto igual à original
# Para no primeiro erro.
# =============================================================================
set -euo pipefail

: "${ZZ_TEST_DB_URL:?Defina ZZ_TEST_DB_URL, ex.: postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
case "$ZZ_TEST_DB_URL" in
  *@127.0.0.1:*|*@localhost:*) ;;
  *) echo "Recusado: ZZ_TEST_DB_URL precisa apontar para 127.0.0.1/localhost." >&2; exit 2 ;;
esac
export PGOPTIONS="-c zz.isolated_test=yes"
export ZZ_TEST_DB_URL
DIR="$(cd "$(dirname "$0")" && pwd)"
PSQL=(psql "$ZZ_TEST_DB_URL" -v ON_ERROR_STOP=1 -X -q)
TMP="$(mktemp -d)"

step() { echo; echo "=== $* ==="; }
run() { "${PSQL[@]}" -f "$DIR/$1"; }

snapshot() {
  "${PSQL[@]}" -t -A > "$1" <<'SQL'
select 'fn|' || p.oid::regprocedure || '|' || pg_get_userbyid(p.proowner) || '|' || md5(pg_get_functiondef(p.oid)) || '|' ||
       coalesce((select string_agg(zz_r || ':' || a.privilege_type || ':' || a.is_grantable, ',' order by zz_r, a.privilege_type)
                   from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a,
                        lateral (select case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end as zz_r) r), '')
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public' and p.prokind = 'f' and p.proname not like 'zz\_%'
union all
select 'pol|' || tablename || '|' || policyname || '|' || permissive || '|' || cmd || '|' || array_to_string(roles, ',') || '|' ||
       coalesce(qual, '') || '|' || coalesce(with_check, '')
from pg_policies where schemaname = 'public'
union all
select 'trg|' || tgrelid::regclass || '|' || tgname from pg_trigger where not tgisinternal
order by 1;
SQL
}

must_fail() { # arquivo, trecho da mensagem
  if "${PSQL[@]}" -f "$DIR/$1" > "$TMP/out" 2>&1; then
    echo "FALHA: $1 deveria ter sido recusado"; exit 1
  fi
  grep -q "$2" "$TMP/out" || { echo "FALHA: mensagem inesperada:"; cat "$TMP/out"; exit 1; }
  echo "OK: $1 recusado ($2)"
}

step "1. Foto do estado original"
snapshot "$TMP/original"

step "2. Aplica 002 e confirma bloqueio de reaplicação"
run 002_security_hardening.sql
must_fail 002_security_hardening.sql "já está aplicada"

step "3. Testes"
run 004_security_tests.sql
run 003_close_public_coupon_read.sql
must_fail 003_close_public_coupon_read.sql "já está aplicada"
must_fail 002_rollback.sql "Execute antes o 003_rollback.sql"
run 004_security_tests.sql
bash "$DIR/005_concurrency_tests.sh"
run 006_financial_tests.sql

step "4. Reversão completa"
run 003_rollback.sql
run 002_rollback.sql
snapshot "$TMP/after_rollback"
diff -u "$TMP/original" "$TMP/after_rollback" && echo "OK: estado original restaurado (funções, donos, ACLs, políticas)"

step "5. Reaplicação"
run 002_security_hardening.sql
run 003_close_public_coupon_read.sql
run 004_security_tests.sql
bash "$DIR/005_concurrency_tests.sh"
run 006_financial_tests.sql

step "6. Recuperação emergencial e saída dela"
run 003_rollback.sql
run 002_emergency_checkout.sql
"${PSQL[@]}" -t -A -c "select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname = 'create_order' and pg_get_function_identity_arguments(p.oid) like '%p_idempotency_key%'" \
  | grep -qx 0 && echo "OK: create_order original em uso"
"${PSQL[@]}" -t -A -c "select count(*) from pg_trigger where tgname = 'zz_guard_admin_profiles'" | grep -qx 1 \
  && echo "OK: proteção de funcionários mantida na emergência"
run 002_rollback.sql
snapshot "$TMP/after_emergency"
diff -u "$TMP/original" "$TMP/after_emergency" && echo "OK: estado original restaurado após a emergência"

rm -rf "$TMP"
echo
echo "Ciclo completo concluído sem falhas."
