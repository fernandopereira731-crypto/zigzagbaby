-- =============================================================================
-- Zig Zag Baby - Reversão da migração 002
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
--
-- Ordem oficial da reversão (a mesma do LEIA-ME.md):
--   1) 003_rollback.sql (se a 003 estiver aplicada) - este script recusa rodar
--      com a 003 aplicada;
--   2) reverter o frontend para a implantação anterior na Vercel;
--   3) ESTE ARQUIVO.
-- Cada passo mantém o checkout funcionando: o frontend antigo funciona com a
-- 002 aplicada (a create_order nova aceita a chamada antiga). Não é necessário
-- modo de manutenção nessa ordem.
--
-- O que faz:
--   * remove somente os objetos que a 002 criou (registrados em
--     zz_backup.objects, tipo 'created');
--   * recria as funções e políticas originais a partir do backup, com o mesmo
--     dono e a mesma ACL (inclusive WITH GRANT OPTION);
--   * marca a aplicação como revertida em zz_backup.migration_runs.
--
-- O que NÃO faz (de propósito):
--   * não apaga nem altera pedidos, itens, vínculos de clientes, estoque,
--     cupons usados, caixa ou registros financeiros;
--   * não apaga zz_private (segredo dos códigos, chaves de idempotência e
--     tentativas): ao reaplicar a 002, os códigos já entregues continuam
--     válidos;
--   * não apaga o backup: ele fica até a confirmação manual da recuperação
--     (passo opcional ao final), permitindo reaplicar a 002 depois.
-- Tudo roda numa única transação.
-- =============================================================================

begin;

lock table zz_backup.migration_runs in exclusive mode;

do $$
declare
  v_run bigint := zz_backup.open_run('002');
  o record;
begin
  if v_run is null then
    raise exception 'A migração 002 não está aplicada (nenhuma execução aberta em zz_backup.migration_runs).';
  end if;
  if zz_backup.open_run('003') is not null then
    raise exception 'A migração 003 está aplicada. Execute antes o 003_rollback.sql.';
  end if;

  -- 1. Desfaz o que a 002 criou, na ordem inversa. Funções que já existiam
  --    antes (mesma assinatura no backup) não são removidas: são restauradas.
  for o in select b.* from zz_backup.objects b
           where b.run_id = v_run and b.kind = 'created'
           order by b.id desc
  loop
    if exists (select 1 from zz_backup.objects f
               where f.run_id = v_run and f.kind = 'function' and f.object_name = o.object_name) then
      continue;
    end if;
    execute o.ddl;
  end loop;

  -- 2. Funções originais: definição, dono e ACL.
  for o in select b.* from zz_backup.objects b
           where b.run_id = v_run and b.kind = 'function'
           order by b.id
  loop
    execute o.ddl;
    perform zz_backup.restore_function_acl(o.object_name, o.owner_name, o.acl);
  end loop;

  -- 3. Políticas originais de admin_profiles, orders e order_items.
  for o in select b.* from zz_backup.objects b
           where b.run_id = v_run and b.kind = 'policy'
           order by b.id
  loop
    execute o.ddl;
  end loop;

  update zz_backup.migration_runs set rolled_back_at = now() where id = v_run;
end $$;

-- 4. Chave de manutenção criada pelo 002.
drop trigger if exists zz_guard_checkout_switch on public.store_settings;
drop function if exists zz_private.guard_checkout_switch();
drop function if exists public.set_checkout_enabled(boolean);
alter table public.store_settings drop column if exists checkout_enabled;

commit;

-- -----------------------------------------------------------------------------
-- Conferência (somente leitura) - executar após o commit:
-- -----------------------------------------------------------------------------
-- select id, migration, applied_at, rolled_back_at from zz_backup.migration_runs order by id;
-- select tablename, policyname, cmd from pg_policies
--  where schemaname = 'public' and tablename in ('admin_profiles', 'orders', 'order_items') order by 1, 2;
-- select p.oid::regprocedure, pg_get_userbyid(p.proowner), p.proacl from pg_proc p
--  join pg_namespace n on n.oid = p.pronamespace
--  where n.nspname = 'public' and p.proname in ('create_order', 'get_orders_by_email', 'increment_coupon_usage');

-- -----------------------------------------------------------------------------
-- Somente depois de confirmar que a loja voltou a funcionar normalmente:
-- marca a recuperação como confirmada. O backup continua guardado (é pequeno);
-- a remoção abaixo é opcional e NÃO é necessária para reaplicar a 002.
-- -----------------------------------------------------------------------------
-- update zz_backup.migration_runs set recovery_confirmed_at = now()
--  where migration = '002' and rolled_back_at is not null and recovery_confirmed_at is null;
--
-- delete from zz_backup.objects o using zz_backup.migration_runs r
--  where o.run_id = r.id and r.recovery_confirmed_at is not null;
