-- =============================================================================
-- Zig Zag Baby - Reversão da migração 003 (cupons)
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
--
-- Primeiro passo de qualquer reversão (antes de reverter o frontend): devolve
-- as políticas originais de public.coupons, para que o checkout antigo volte a
-- validar cupons caso o frontend seja revertido em seguida.
-- Não altera nenhum cupom nem used_count. O backup é mantido.
-- =============================================================================

begin;

lock table zz_backup.migration_runs in exclusive mode;

do $$
declare
  v_run bigint := zz_backup.open_run('003');
  o record;
begin
  if v_run is null then
    raise exception 'A migração 003 não está aplicada.';
  end if;

  for o in select b.* from zz_backup.objects b
           where b.run_id = v_run and b.kind = 'created' order by b.id desc
  loop
    execute o.ddl;
  end loop;

  for o in select b.* from zz_backup.objects b
           where b.run_id = v_run and b.kind = 'policy' order by b.id
  loop
    execute o.ddl;
  end loop;

  update zz_backup.migration_runs set rolled_back_at = now() where id = v_run;
end $$;

commit;

-- Conferência (somente leitura):
-- select policyname, cmd, roles, qual from pg_policies
--  where schemaname = 'public' and tablename = 'coupons' order by 1;
