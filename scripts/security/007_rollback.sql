-- =============================================================================
-- Zig Zag Baby - Reversão da migração 007
-- -----------------------------------------------------------------------------
-- NÃO EXECUTAR EM PRODUÇÃO SEM AUTORIZAÇÃO EXPRESSA.
--
-- Restaura public.claim_guest_order exatamente como definida na 002.
-- Nomes já copiados para profiles.full_name são mantidos (dado do cliente).
-- Não toca no segredo de vinculação nem em pedidos.
-- =============================================================================

begin;

create or replace function public.claim_guest_order(p_order_number text, p_claim_code text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_ref text := left(regexp_replace(upper(btrim(coalesce(p_order_number, ''))), '^#', ''), 40);
  v_code text := zz_private.normalize_claim_code(p_claim_code);
  v_fails int;
  v_order record;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'message', 'Entre na sua conta para vincular o pedido.');
  end if;

  -- Limpeza: tentativas com mais de 7 dias não servem para nenhum limite.
  delete from zz_private.order_claim_attempts a where a.created_at < now() - interval '7 days';

  -- Ordem fixa (usuário, depois pedido): sem ciclo de espera.
  perform pg_advisory_xact_lock(hashtextextended('zz_claim_user:' || v_uid::text, 0));
  perform pg_advisory_xact_lock(hashtextextended('zz_claim_order:' || v_ref, 0));

  select count(*) into v_fails from zz_private.order_claim_attempts a
   where a.user_id = v_uid and a.created_at > now() - interval '1 hour';
  if v_fails >= 10 then
    return jsonb_build_object('ok', false, 'message', 'Muitas tentativas. Tente novamente em 1 hora.');
  end if;
  select count(*) into v_fails from zz_private.order_claim_attempts a
   where a.order_ref = v_ref and a.created_at > now() - interval '24 hours';
  if v_fails >= 20 then
    return jsonb_build_object('ok', false, 'message', 'Este pedido recebeu muitas tentativas. Fale conosco pelo WhatsApp.');
  end if;

  select o.id, o.order_number into v_order
    from public.orders o
    join zz_private.order_requests q on q.order_id = o.id
   where upper(o.order_number) = v_ref
     and o.profile_id is null
     and q.claimable
     and length(v_code) = 16
     and v_code = zz_private.normalize_claim_code(zz_private.claim_code_for(o.id))
   for update of o, q;

  if not found then
    -- Retorna (não lança) para que a tentativa falha fique registrada.
    insert into zz_private.order_claim_attempts (user_id, order_ref) values (v_uid, v_ref);
    return jsonb_build_object('ok', false, 'message', 'Número do pedido ou código de vinculação incorreto.');
  end if;

  update public.orders set profile_id = v_uid where id = v_order.id;
  update zz_private.order_requests set claimable = false, claimed_at = now() where order_id = v_order.id;
  return jsonb_build_object('ok', true, 'order_number', v_order.order_number,
                            'message', 'Pedido vinculado à sua conta.');
end;
$$;
revoke all on function public.claim_guest_order(text, text) from public, anon;
grant execute on function public.claim_guest_order(text, text) to authenticated;

commit;
