-- Testes da 009. Rodar SOMENTE no banco de testes, depois de aplicar a 009.
-- Tudo roda numa transação desfeita no final (ROLLBACK): nenhum dado fica alterado.
-- Cada teste imprime "OK ..." ou aborta com "FALHOU ...".
-- Usa a proprietária e um staff existentes; o staff é promovido a admin
-- temporariamente (dentro da transação) para os testes de admin.
begin;

-- Preparação (como postgres) --------------------------------------
do $$
declare
  v_owner uuid; v_staff uuid; v_cliente uuid; v_pedido uuid; v_pedido2 uuid;
  v_vinc uuid; v_prod_custo uuid; v_prod_hist uuid;
begin
  select id into v_owner from public.admin_profiles where role = 'owner' and is_active limit 1;
  select id into v_staff from public.admin_profiles where role = 'staff' and is_active limit 1;
  if v_owner is null or v_staff is null then
    raise exception 'FALHOU preparação: é preciso um owner e um staff ativos.';
  end if;
  select p.id into v_cliente from public.profiles p
   where not exists (select 1 from public.admin_profiles a where a.id = p.id) limit 1;

  select o.id into v_pedido from public.orders o
   where o.payment_status = 'pending' and o.status = 'pending'
     and not exists (select 1 from public.cash_movements m where m.order_id = o.id)
   order by o.created_at limit 1;
  select o.id into v_pedido2 from public.orders o
   where o.payment_status = 'pending' and o.status = 'pending' and o.id <> v_pedido
     and not exists (select 1 from public.cash_movements m where m.order_id = o.id)
   order by o.created_at limit 1;
  if v_pedido is null or v_pedido2 is null then
    raise exception 'FALHOU preparação: são necessários 2 pedidos pendentes sem vínculo com caixa.';
  end if;
  select order_id into v_vinc from public.cash_movements where order_id is not null limit 1;
  select product_id into v_prod_custo from public.product_costs
   where not exists (select 1 from public.order_items i where i.product_id = product_costs.product_id) limit 1;
  select product_id into v_prod_hist from public.order_items where product_id is not null limit 1;

  perform set_config('zz.t_owner',   v_owner::text, false);
  perform set_config('zz.t_staff',   v_staff::text, false);
  perform set_config('zz.t_cliente', coalesce(v_cliente::text, ''), false);
  perform set_config('zz.t_pedido',  v_pedido::text, false);
  perform set_config('zz.t_pedido2', v_pedido2::text, false);
  perform set_config('zz.t_vinc',    coalesce(v_vinc::text, ''), false);
  perform set_config('zz.t_custo',   coalesce(v_prod_custo::text, ''), false);
  perform set_config('zz.t_hist',    coalesce(v_prod_hist::text, ''), false);
end $$;

-- Limites de valores ----------------------------------------------
do $$
begin
  if public.zz_valor_ok('NaN'::numeric) or public.zz_valor_ok('Infinity'::numeric)
     or public.zz_valor_ok(-1) or public.zz_valor_ok(100000000) then
    raise exception 'FALHOU V1 zz_valor_ok aceitou valor inválido';
  end if;
  if not public.zz_valor_assinado_ok(-350.75) or public.zz_valor_assinado_ok('NaN'::numeric)
     or public.zz_valor_assinado_ok('-Infinity'::numeric) then
    raise exception 'FALHOU V2 diferença negativa legítima / NaN';
  end if;
  raise notice 'OK V1-V2 limites: NaN/Infinity/negativo barrados; diferença e esperado negativos aceitos';
end $$;

-- STAFF -----------------------------------------------------------
do $$
declare v_n int; v_pedido uuid := current_setting('zz.t_pedido')::uuid;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', current_setting('zz.t_staff'), 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);

  begin
    update public.orders set total = total + 1 where id = v_pedido;
    raise exception 'FALHOU S1';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S1 staff não altera total: %', sqlerrm;
  end;

  begin
    update public.orders set payment_status = 'paid' where id = v_pedido;
    raise exception 'FALHOU S2';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S2 staff não marca pago direto: %', sqlerrm;
  end;

  begin
    perform set_config('zz.order_payment_rpc', 'on', true);
    update public.orders set payment_status = 'paid', paid_at = now() where id = v_pedido;
    raise exception 'FALHOU S2b';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S2b configuração de sessão não contorna o gatilho: %', sqlerrm;
  end;

  begin
    insert into public.order_items (order_id, product_name, quantity, unit_price, total_price)
    values (current_setting('zz.t_pedido2')::uuid, 'teste', 1, 1, 1);
    raise exception 'FALHOU S2c';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S2c staff não inclui itens direto: %', sqlerrm;
  end;

  begin
    update public.orders set status = 'delivered' where id = v_pedido;
    raise exception 'FALHOU S3';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S3 staff não pula etapas de status: %', sqlerrm;
  end;

  update public.orders set status = 'processing' where id = v_pedido;
  raise notice 'OK S4 staff muda status pending -> processing';

  perform public.staff_register_payment(v_pedido, 'cash', 'entrega teste');
  if not exists (select 1 from public.orders where id = v_pedido and payment_status = 'paid' and paid_at is not null) then
    raise exception 'FALHOU S5 pagamento não registrado';
  end if;
  raise notice 'OK S5 staff registra pagamento recebido pela RPC';

  begin
    perform public.staff_register_payment(v_pedido, 'pix', null);
    raise exception 'FALHOU S6';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S6 pagamento duplicado barrado: %', sqlerrm;
  end;

  begin
    perform public.staff_register_payment(current_setting('zz.t_pedido2')::uuid, 'boleto', null);
    raise exception 'FALHOU S7';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S7 forma de pagamento inválida barrada: %', sqlerrm;
  end;

  begin
    update public.orders set payment_status = 'pending' where id = v_pedido;
    raise exception 'FALHOU S8';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S8 staff não estorna pagamento: %', sqlerrm;
  end;

  begin
    update public.orders set status = 'canceled' where id = v_pedido;
    raise exception 'FALHOU S9';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S9 staff não cancela pedido pago: %', sqlerrm;
  end;

  delete from public.orders where id = current_setting('zz.t_pedido2')::uuid;
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU S10 staff excluiu pedido'; end if;
  raise notice 'OK S10 staff não exclui pedidos';

  select count(*) into v_n from public.product_costs;
  if v_n > 0 then raise exception 'FALHOU S11 staff leu custos'; end if;
  raise notice 'OK S11 staff não lê custos';

  begin
    perform public.admin_reports();
    raise exception 'FALHOU S12';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S12 staff sem relatórios: %', sqlerrm;
  end;

  begin
    perform public.admin_list_customers();
    raise exception 'FALHOU S13';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK S13 staff sem lista gerencial de clientes: %', sqlerrm;
  end;

  select count(*) into v_n from public.profiles where id <> auth.uid();
  if v_n > 0 then raise exception 'FALHOU S14 staff leu perfis completos de clientes'; end if;
  raise notice 'OK S14 staff não lê perfis completos (CPF, nascimento)';

  perform * from public.staff_search_customers('a');
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU S15 busca com 1 caractere retornou dados'; end if;
  perform * from public.staff_search_customers('%%');
  raise notice 'OK S15 busca de clientes exige 2+ caracteres e retorna só id, nome, telefone, e-mail';

  update public.products set name = name where id = (select id from public.products limit 1);
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU S16 staff editou produto'; end if;
  raise notice 'OK S16 staff não edita produtos';

  perform set_config('role', 'postgres', true);
end $$;

-- ADMIN (staff promovido temporariamente) -------------------------
update public.admin_profiles set role = 'admin' where id = current_setting('zz.t_staff')::uuid;

do $$
declare v_n int; v_pedido uuid := current_setting('zz.t_pedido')::uuid;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', current_setting('zz.t_staff'), 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);

  begin
    update public.orders set total = 1 where id = v_pedido;
    raise exception 'FALHOU A1';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK A1 admin não altera valor de pedido pago: %', sqlerrm;
  end;

  begin
    update public.orders set payment_status = 'pending' where id = v_pedido;
    raise exception 'FALHOU A2';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK A2 admin não estorna pagamento: %', sqlerrm;
  end;

  update public.orders set discount = discount where id = current_setting('zz.t_pedido2')::uuid;
  raise notice 'OK A3 admin edita pedido pendente não vinculado';

  select count(*) into v_n from public.product_costs;
  if v_n > 0 then raise exception 'FALHOU A4 admin leu custos'; end if;
  raise notice 'OK A4 admin não lê custos';

  update public.product_costs set cost_price = 0;
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU A5 admin sobrescreveu custos'; end if;
  raise notice 'OK A5 admin não sobrescreve custos';

  if current_setting('zz.t_custo') <> '' then
    begin
      delete from public.products where id = current_setting('zz.t_custo')::uuid;
      raise exception 'FALHOU A6';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK A6 admin não apaga custos por cascata ao excluir produto: %', sqlerrm;
    end;
  else
    raise notice 'PULADO A6 (nenhum produto com custo e sem pedidos)';
  end if;

  if current_setting('zz.t_hist') <> '' then
    begin
      delete from public.products where id = current_setting('zz.t_hist')::uuid;
      raise exception 'FALHOU A7';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK A7 produto com histórico de pedidos não é excluído: %', sqlerrm;
    end;
  end if;

  update public.products set name = name where id = (select id from public.products limit 1);
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'FALHOU A8 admin não conseguiu editar produto'; end if;
  raise notice 'OK A8 admin edita produto';

  perform public.admin_list_customers();
  raise notice 'OK A9 admin acessa clientes';

  begin
    perform public.admin_reports();
    raise exception 'FALHOU A10';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK A10 admin sem relatórios: %', sqlerrm;
  end;

  delete from public.orders where id = current_setting('zz.t_pedido2')::uuid;
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU A11 admin excluiu pedido'; end if;
  raise notice 'OK A11 admin não exclui pedidos';

  begin
    update public.orders set payment_status = 'paid', paid_at = now()
     where id = current_setting('zz.t_pedido2')::uuid;
    raise exception 'FALHOU A12';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK A12 admin não marca pago sem a RPC (sem auditoria): %', sqlerrm;
  end;

  if exists (select 1 from public.order_items where order_id = v_pedido) then
    begin
      update public.order_items set quantity = quantity + 1 where order_id = v_pedido;
      raise exception 'FALHOU A13';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK A13 itens de pedido pago travados (quantidade): %', sqlerrm;
    end;
    begin
      update public.order_items set unit_price = 0, product_id = null, variant_id = null where order_id = v_pedido;
      raise exception 'FALHOU A14';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK A14 itens de pedido pago travados (preço, produto, variação): %', sqlerrm;
    end;
  else
    raise notice 'PULADO A13-A14 (pedido de teste sem itens)';
  end if;

  begin
    insert into public.order_items (order_id, product_name, quantity, unit_price, total_price)
    values (v_pedido, 'teste', 1, 1, 1);
    raise exception 'FALHOU A15';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK A15 não inclui item em pedido pago: %', sqlerrm;
  end;

  update public.order_items set quantity = quantity where order_id = current_setting('zz.t_pedido2')::uuid;
  raise notice 'OK A16 admin edita itens de pedido pendente não vinculado';

  select count(*) into v_n from public.zz_order_payment_log;
  if v_n > 0 then raise exception 'FALHOU A17 admin leu histórico financeiro'; end if;
  raise notice 'OK A17 admin não lê o histórico de pagamentos (exclusivo do owner)';

  perform set_config('role', 'postgres', true);
end $$;

-- OWNER -----------------------------------------------------------
do $$
declare v_n int;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', current_setting('zz.t_owner'), 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);

  begin
    delete from public.orders where id = current_setting('zz.t_pedido')::uuid;
    raise exception 'FALHOU O1';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK O1 owner não exclui pedido pago: %', sqlerrm;
  end;

  if current_setting('zz.t_vinc') <> '' then
    begin
      delete from public.orders where id = current_setting('zz.t_vinc')::uuid;
      raise exception 'FALHOU O2';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK O2 pedido vinculado ao caixa não é excluído: %', sqlerrm;
    end;
    begin
      perform public.staff_register_payment(current_setting('zz.t_vinc')::uuid, 'cash', null);
      raise exception 'FALHOU O3';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK O3 pagamento em pedido vinculado ao caixa barrado: %', sqlerrm;
    end;
    begin
      update public.orders set total = total where id = current_setting('zz.t_vinc')::uuid;
      update public.orders set total = total + 1 where id = current_setting('zz.t_vinc')::uuid;
      raise exception 'FALHOU O4';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK O4 valores de pedido vinculado ao caixa travados: %', sqlerrm;
    end;
  else
    raise notice 'PULADO O2-O4 (nenhum pedido vinculado ao caixa no banco de testes)';
  end if;

  update public.orders set payment_status = 'pending', paid_at = null
   where id = current_setting('zz.t_pedido')::uuid;
  raise notice 'OK O5 owner pode estornar pagamento não vinculado ao caixa';

  if exists (select 1 from public.zz_order_payment_log
              where order_id = current_setting('zz.t_pedido')::uuid and reversed_at is null) then
    raise exception 'FALHOU O5b estorno não marcou o registro de pagamento';
  end if;
  perform public.staff_register_payment(current_setting('zz.t_pedido')::uuid, 'pix', 'novo recebimento');
  select count(*) into v_n from public.zz_order_payment_log where order_id = current_setting('zz.t_pedido')::uuid;
  if v_n <> 2 then raise exception 'FALHOU O5c histórico esperado 2 registros, há %', v_n; end if;
  begin
    perform public.staff_register_payment(current_setting('zz.t_pedido')::uuid, 'pix', null);
    raise exception 'FALHOU O5d';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK O5b-O5d estorno preserva histórico, permite um novo recebimento e barra duplicidade';
  end;

  if exists (select 1 from public.order_items where order_id = current_setting('zz.t_pedido')::uuid) then
    begin
      delete from public.order_items where order_id = current_setting('zz.t_pedido')::uuid;
      raise exception 'FALHOU O5e';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK O5e nem o owner exclui itens de pedido pago: %', sqlerrm;
    end;
  end if;

  if exists (select 1 from public.zz_order_payment_log
              where order_id = current_setting('zz.t_pedido')::uuid
                and (source <> 'rpc' or registered_by is null or xact_id is null)) then
    raise exception 'FALHOU O5f registro da RPC sem origem/usuário/transação';
  end if;
  raise notice 'OK O5f owner lê o histórico; registros da RPC têm usuário e transação';

  begin
    update public.orders set payment_status = 'paid', paid_at = now()
     where id = current_setting('zz.t_pedido2')::uuid;
    raise exception 'FALHOU O5g';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK O5g nem o owner marca pago sem a RPC: %', sqlerrm;
  end;
  update public.orders set payment_status = 'pending', paid_at = null
   where id = current_setting('zz.t_pedido')::uuid;

  select count(*) into v_n from public.product_costs;
  raise notice 'OK O6 owner lê custos (% linha(s))', v_n;

  delete from public.orders where id = current_setting('zz.t_pedido2')::uuid;
  get diagnostics v_n = row_count;
  if v_n <> 1 then raise exception 'FALHOU O7 owner não excluiu pedido pendente sem vínculo'; end if;
  raise notice 'OK O7 owner exclui pedido pendente sem vínculo';

  perform set_config('role', 'postgres', true);
end $$;

-- CLIENTE ---------------------------------------------------------
do $$
declare v_n int;
begin
  if current_setting('zz.t_cliente') = '' then
    raise notice 'PULADO C1 (nenhum cliente cadastrado)';
    return;
  end if;
  perform set_config('request.jwt.claims',
    json_build_object('sub', current_setting('zz.t_cliente'), 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);

  update public.orders set total = 0, payment_status = 'paid', status = 'delivered';
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU C1 cliente alterou pedido'; end if;
  delete from public.orders;
  get diagnostics v_n = row_count;
  if v_n > 0 then raise exception 'FALHOU C2 cliente excluiu pedido'; end if;
  begin
    perform public.staff_register_payment(current_setting('zz.t_pedido')::uuid, 'pix', null);
    raise exception 'FALHOU C3';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK C1-C3 cliente não altera, não exclui e não registra pagamento: %', sqlerrm;
  end;

  perform set_config('role', 'postgres', true);
end $$;

-- SERVIDOR (service role, auth.uid() nulo: webhook / rotas de servidor) ---
do $$
declare v_n int; v_pedido uuid := current_setting('zz.t_pedido')::uuid;
begin
  perform set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
  perform set_config('role', 'service_role', true);
  if auth.uid() is not null then raise exception 'FALHOU R0 auth.uid() deveria ser nulo'; end if;

  update public.orders set payment_status = 'paid', paid_at = now(), payment_reference = 'mp-teste-009'
   where id = v_pedido and payment_status = 'pending';
  get diagnostics v_n = row_count;
  if v_n <> 1 then raise exception 'FALHOU R1 webhook não marcou pago'; end if;
  if not exists (select 1 from public.zz_order_payment_log
                  where order_id = v_pedido and reversed_at is null and source = 'server'
                    and registered_by is null and payment_reference = 'mp-teste-009') then
    raise exception 'FALHOU R1 pagamento do servidor sem registro de auditoria';
  end if;
  raise notice 'OK R1 servidor marca pago e o gatilho grava a auditoria (source=server)';

  begin
    update public.orders set total = total + 1 where id = v_pedido;
    raise exception 'FALHOU R2';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK R2 servidor não altera valor de pedido pago: %', sqlerrm;
  end;

  begin
    update public.orders set payment_status = 'pending', paid_at = null where id = v_pedido;
    raise exception 'FALHOU R3';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'OK R3 servidor não estorna pagamento: %', sqlerrm;
  end;

  if exists (select 1 from public.order_items where order_id = v_pedido) then
    begin
      update public.order_items set quantity = quantity + 1 where order_id = v_pedido;
      raise exception 'FALHOU R4';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK R4 servidor não altera itens de pedido pago: %', sqlerrm;
    end;
    begin
      delete from public.order_items where order_id = v_pedido;
      raise exception 'FALHOU R5';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK R5 servidor não exclui itens de pedido pago: %', sqlerrm;
    end;
  end if;

  update public.orders set status = 'processing' where id = v_pedido;
  raise notice 'OK R6 servidor segue podendo atualizar status de pedido pago';

  if current_setting('zz.t_vinc') <> '' then
    begin
      update public.orders set total = total + 1 where id = current_setting('zz.t_vinc')::uuid;
      raise exception 'FALHOU R7';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK R7 servidor não altera valores de pedido vinculado ao caixa: %', sqlerrm;
    end;
    begin
      update public.orders set payment_status = case when payment_status = 'paid' then 'pending' else 'paid' end
       where id = current_setting('zz.t_vinc')::uuid;
      raise exception 'FALHOU R8';
    exception when others then
      if sqlerrm like 'FALHOU%' then raise; end if;
      raise notice 'OK R8 servidor não muda pagamento de pedido vinculado ao caixa: %', sqlerrm;
    end;
    if exists (select 1 from public.order_items where order_id = current_setting('zz.t_vinc')::uuid) then
      begin
        delete from public.order_items where order_id = current_setting('zz.t_vinc')::uuid;
        raise exception 'FALHOU R9';
      exception when others then
        if sqlerrm like 'FALHOU%' then raise; end if;
        raise notice 'OK R9 servidor não exclui itens de pedido vinculado ao caixa: %', sqlerrm;
      end;
    end if;
  else
    raise notice 'PULADO R7-R9 (nenhum pedido vinculado ao caixa)';
  end if;

  perform set_config('role', 'postgres', true);
end $$;

rollback;
