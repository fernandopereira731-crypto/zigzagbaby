-- =============================================================================
-- Zig Zag Baby - 003 Fecha o acesso direto à tabela coupons
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
--
-- Pré-requisitos: 002 aplicada E frontend novo publicado (o checkout novo
-- valida cupons só pela RPC validate_coupon; o antigo lia a tabela).
-- Reversão: 003_rollback.sql (sempre ANTES de reverter o frontend).
--
-- Efeito:
--   * remove TODAS as políticas de public.coupons (inclusive FOR ALL), com
--     backup de cada uma;
--   * cria políticas apenas para administradores ativos (painel de cupons);
--   * visitantes e clientes não listam, inserem, editam nem excluem cupons;
--   * a validação individual pelo checkout continua via validate_coupon
--     (SECURITY DEFINER, um código por vez).
-- Não altera nenhum cupom nem used_count. Transação única.
-- =============================================================================

begin;

lock table zz_backup.migration_runs in exclusive mode;

do $$
begin
  if zz_backup.open_run('002') is null then
    raise exception 'A migração 002 precisa estar aplicada antes da 003.';
  end if;
  if zz_backup.open_run('002') is not null
     and (select emergency_checkout_at from zz_backup.migration_runs where id = zz_backup.open_run('002')) is not null then
    raise exception 'A 002 está em recuperação emergencial (checkout antigo). Não aplique a 003 neste estado.';
  end if;
  if zz_backup.open_run('003') is not null then
    raise exception 'A migração 003 já está aplicada (zz_backup.migration_runs). Para reaplicar, execute antes o 003_rollback.sql.';
  end if;
  if not (select c.relrowsecurity from pg_class c where c.oid = 'public.coupons'::regclass) then
    raise exception 'RLS desativada em public.coupons. Revise antes de aplicar.';
  end if;
  if to_regprocedure('public.validate_coupon(text, numeric)') is null
     or not has_function_privilege('anon', 'public.validate_coupon(text, numeric)', 'execute')
     or not has_function_privilege('authenticated', 'public.validate_coupon(text, numeric)', 'execute') then
    raise exception 'public.validate_coupon(text, numeric) ausente ou sem permissão para anon/authenticated.';
  end if;
end $$;

insert into zz_backup.migration_runs (migration) values ('003');

select zz_backup.capture_policies(zz_backup.open_run('003'), 'public', 'coupons');
select zz_backup.drop_policies('public', 'coupons');

create policy zz_coupons_admin_select on public.coupons
  for select to authenticated using (public.is_admin());
create policy zz_coupons_admin_insert on public.coupons
  for insert to authenticated with check (public.is_admin());
create policy zz_coupons_admin_update on public.coupons
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy zz_coupons_admin_delete on public.coupons
  for delete to authenticated using (public.is_admin());

select zz_backup.record_created(zz_backup.open_run('003'), format('public.coupons.%s', p),
  format('drop policy if exists %I on public.coupons', p))
  from (values
    ('zz_coupons_admin_select', 1),
    ('zz_coupons_admin_insert', 2),
    ('zz_coupons_admin_update', 3),
    ('zz_coupons_admin_delete', 4)
  ) v(p, n) order by n;

commit;
