-- =============================================================================
-- Zig Zag Baby - 004 Testes de segurança (rodar APÓS 002, em homologação
-- ou numa branch do Supabase). Tudo roda dentro de uma transação e termina
-- com ROLLBACK: nenhum dado fica gravado.
-- Substitua os marcadores <...> por valores reais antes de rodar.
-- Cada bloco imprime "OK:" ou lança "FALHOU:".
-- =============================================================================

begin;

-- ---------- Visitante (anon) ----------
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);

do $$ begin
  begin
    insert into public.orders (order_number, status, total) values ('HACK-1', 'paid', 0);
    raise exception 'FALHOU: anon inseriu pedido direto';
  exception when insufficient_privilege or check_violation or others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK: insert direto em orders bloqueado (%)', sqlerrm;
  end;
end $$;

do $$ begin
  if exists (select 1 from public.orders) then
    raise exception 'FALHOU: anon consegue ler pedidos';
  end if;
  raise notice 'OK: anon não lê pedidos';
end $$;

do $$ begin
  begin
    perform public.get_orders_by_email('<email-de-um-cliente>');
    raise exception 'FALHOU: get_orders_by_email ainda executável';
  exception when insufficient_privilege then
    raise notice 'OK: busca de pedidos por e-mail desativada';
  end;
end $$;

do $$ begin
  begin
    perform public.increment_coupon_usage('<CUPOM>');
    raise exception 'FALHOU: increment_coupon_usage executável';
  exception when insufficient_privilege then
    raise notice 'OK: uso de cupom não pode ser incrementado de fora';
  end;
end $$;

-- Validação de cupom digitado continua funcionando (resposta sem listar cupons)
select public.validate_coupon('<CUPOM-VALIDO>', 200)   as cupom_valido,
       public.validate_coupon('CUPOM-INEXISTENTE', 200) as cupom_invalido;

-- Pedido sem cadastro com preço adulterado: o servidor ignora o preço enviado
select public.create_order(
  '{"name":"Teste","email":"teste@exemplo.com","phone":"(11) 90000-0001"}'::jsonb,
  '{"cep":"01001000","street":"Rua Teste","number":"1","district":"Centro","city":"São Paulo","state":"SP"}'::jsonb,
  '[{"product_id":"<product_id>","variant_id":"<variant_id>","quantity":1,"price":0.01,"unit_price":0.01}]'::jsonb,
  'pix', 'entrega', true, null, '00000000-0000-0000-0000-000000000000'::uuid,
  null, '11111111-1111-1111-1111-111111111111'::uuid
) as pedido_1;
-- Conferir: total = preço real (com desconto Pix + embalagem), payment_status 'pending',
-- profile_id NULL (o p_profile_id falso foi ignorado), claim_code presente.

-- Mesma chave de idempotência: devolve o MESMO pedido, sem nova baixa de estoque
select public.create_order(
  '{"name":"Teste","email":"teste@exemplo.com","phone":"(11) 90000-0001"}'::jsonb,
  '{"cep":"01001000","street":"Rua Teste","number":"1","district":"Centro","city":"São Paulo","state":"SP"}'::jsonb,
  '[{"product_id":"<product_id>","variant_id":"<variant_id>","quantity":1}]'::jsonb,
  'pix', 'entrega', true, null, null, null,
  '11111111-1111-1111-1111-111111111111'::uuid
) as pedido_repetido;
-- Conferir: mesmo order_number de pedido_1.

-- Variação inexistente / de outro produto: deve falhar
do $$ begin
  begin
    perform public.create_order(
      '{"name":"T","email":"t@e.com","phone":"11900000002"}'::jsonb,
      '{"cep":"01001000","street":"R","number":"1","district":"C","city":"SP","state":"SP"}'::jsonb,
      '[{"product_id":"<product_id>","variant_id":"00000000-0000-0000-0000-000000000099","quantity":1}]'::jsonb,
      'dinheiro', 'entrega');
    raise exception 'FALHOU: aceitou variação inexistente';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK: variação inexistente recusada (%)', sqlerrm;
  end;
end $$;

-- Forma de pagamento fora da lista: deve falhar
do $$ begin
  begin
    perform public.create_order(
      '{"name":"T","email":"t@e.com","phone":"11900000003"}'::jsonb,
      '{"cep":"01001000","street":"R","number":"1","district":"C","city":"SP","state":"SP"}'::jsonb,
      '[{"product_id":"<product_id>","variant_id":"<variant_id>","quantity":1}]'::jsonb,
      'mercado_pago', 'entrega');
    raise exception 'FALHOU: aceitou mercado_pago';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK: pagamento online recusado (%)', sqlerrm;
  end;
end $$;

-- Limite de 3 pendentes por telefone/hora: 4o pedido deve falhar
do $$
declare i int;
begin
  for i in 1..3 loop
    perform public.create_order(
      '{"name":"T","email":"t@e.com","phone":"+55 (11) 9 1234-5678"}'::jsonb,
      '{"cep":"01001000","street":"R","number":"1","district":"C","city":"SP","state":"SP"}'::jsonb,
      '[{"product_id":"<product_id>","variant_id":"<variant_id>","quantity":1}]'::jsonb,
      'dinheiro', 'entrega');
  end loop;
  begin
    perform public.create_order(
      '{"name":"T","email":"t@e.com","phone":"11912345678"}'::jsonb,
      '{"cep":"01001000","street":"R","number":"1","district":"C","city":"SP","state":"SP"}'::jsonb,
      '[{"product_id":"<product_id>","variant_id":"<variant_id>","quantity":1}]'::jsonb,
      'dinheiro', 'entrega');
    raise exception 'FALHOU: 4o pedido pendente aceito';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK: limite por telefone aplicado (%)', sqlerrm;
  end;
end $$;

reset role;

-- ---------- Funcionário (não proprietário) ----------
set local role authenticated;
select set_config('request.jwt.claims',
  '{"role":"authenticated","sub":"<uuid-de-um-funcionario>"}', true);

do $$ begin
  begin
    update public.admin_profiles set role = 'owner' where id = '<uuid-de-um-funcionario>';
    raise exception 'FALHOU: funcionário mudou o próprio cargo';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK: troca de cargo bloqueada (%)', sqlerrm;
  end;
end $$;

do $$ begin
  begin
    update public.admin_profiles set is_active = true where id = '<uuid-de-um-funcionario>';
    raise exception 'FALHOU: funcionário alterou is_active';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK: alteração de ativação bloqueada (%)', sqlerrm;
  end;
end $$;

-- Nome continua editável (deve funcionar):
update public.admin_profiles set full_name = full_name where id = '<uuid-de-um-funcionario>';

-- ---------- Cliente logado ----------
select set_config('request.jwt.claims',
  '{"role":"authenticated","sub":"<uuid-de-um-cliente>"}', true);

-- Só enxerga os próprios pedidos
select count(*) as pedidos_de_terceiros
  from public.orders where profile_id is distinct from '<uuid-de-um-cliente>'::uuid;
-- Esperado: 0

-- Vinculação com código errado: recusada (e contabilizada)
select public.claim_guest_order('<ZZ-numero>', 'CODIGO-ERRADO') as vinculo_errado;
-- Vinculação com código certo (claim_code retornado em pedido_1): aceita
-- select public.claim_guest_order('<ZZ-numero>', '<claim_code>');

reset role;
rollback;
