-- =============================================================================
-- Zig Zag Baby - Recuperação emergencial do checkout (migração 002)
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
--
-- Use SOMENTE se a nova create_order estiver recusando pedidos legítimos e não
-- houver tempo para corrigir. Em vez de reverter tudo, troca apenas a
-- create_order pela versão original do backup e MANTÉM as correções críticas:
--   * funcionários não alteram cargo, status ou e-mail; último proprietário
--     protegido;
--   * nenhuma inserção/alteração direta em orders/order_items pelo site;
--   * busca de pedidos por e-mail continua desligada;
--   * cupons fechados (se a 003 estiver aplicada).
-- Perde temporariamente: limite por telefone, idempotência, validação de
-- variação/cor, código de vinculação e origin = 'site' nos novos pedidos.
--
-- Pré-requisito: o frontend precisa estar na versão ANTERIOR (a versão nova
-- envia p_idempotency_key, que a create_order original não aceita).
-- Ordem: reverter frontend -> ESTE ARQUIVO.
-- Saída da emergência: 002_rollback.sql e depois reaplicar 002 (corrigida).
-- =============================================================================

begin;

lock table zz_backup.migration_runs in exclusive mode;

do $$
declare
  v_run bigint := zz_backup.open_run('002');
  o record;
  r record;
begin
  if v_run is null then
    raise exception 'A migração 002 não está aplicada.';
  end if;
  if (select emergency_checkout_at from zz_backup.migration_runs where id = v_run) is not null then
    raise exception 'A recuperação emergencial já foi aplicada nesta execução.';
  end if;
  if not exists (select 1 from zz_backup.objects b
                 where b.run_id = v_run and b.kind = 'function' and b.object_name like 'public.create_order(%') then
    raise exception 'Backup da create_order original não encontrado. Use o 002_rollback.sql.';
  end if;

  for r in select p.oid::regprocedure as sig from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname = 'create_order'
  loop
    execute format('drop function %s', r.sig);
  end loop;

  for o in select b.* from zz_backup.objects b
           where b.run_id = v_run and b.kind = 'function' and b.object_name like 'public.create_order(%'
           order by b.id
  loop
    execute o.ddl;
    perform zz_backup.restore_function_acl(o.object_name, o.owner_name, o.acl);
  end loop;

  update zz_backup.migration_runs set emergency_checkout_at = now() where id = v_run;
end $$;

commit;
