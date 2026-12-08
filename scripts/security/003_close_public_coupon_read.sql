-- =============================================================================
-- Zig Zag Baby - 003 Fecha a leitura pública da tabela coupons (FASE B)
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
-- Rodar SOMENTE depois de 002 aplicada E do novo frontend publicado
-- (o frontend antigo lê a tabela coupons direto; o novo usa validate_coupon).
-- Reversão: 002_rollback.sql (desfaz 003 e 002 juntas).
-- =============================================================================

begin;

do $$
begin
  if not exists (select 1 from zz_backup.security_hardening) then
    raise exception 'Aplique a 002 antes da 003.';
  end if;
  if exists (select 1 from zz_backup.security_hardening where kind = 'policy' and name like 'public.coupons.%') then
    raise exception 'Migração 003 já aplicada.';
  end if;
end $$;

insert into zz_backup.security_hardening (kind, name, ddl)
select 'policy', format('%I.%I.%I', schemaname, tablename, policyname),
       format('create policy %I on %I.%I as %s for %s to %s%s%s;',
              policyname, schemaname, tablename, permissive, cmd,
              array_to_string(roles, ', '),
              case when qual is not null then ' using (' || qual || ')' else '' end,
              case when with_check is not null then ' with check (' || with_check || ')' else '' end)
from pg_policies
where schemaname = 'public' and tablename = 'coupons' and cmd = 'SELECT';

do $$
declare r record;
begin
  for r in select policyname from pg_policies
           where schemaname = 'public' and tablename = 'coupons' and cmd = 'SELECT'
  loop
    execute format('drop policy %I on public.coupons', r.policyname);
  end loop;
end $$;

-- Painel continua listando e editando cupons.
create policy coupons_select_admin on public.coupons
  for select to authenticated using (public.is_admin());

commit;
