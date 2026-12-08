-- =====================================================================
-- dados_teste.sql  --  Bebe Zig Zag (dados 100% FICTICIOS)
-- Destino: projeto Supabase de TESTES (teste-bebe-zigzag), via SQL Editor.
-- Executar DEPOIS de estrutura_original.sql. NAO execute em producao.
-- Nenhum nome, telefone, e-mail, CNPJ ou valor aqui pertence a clientes reais.
-- Pode ser executado mais de uma vez (on conflict).
-- =====================================================================

-- Loja (configuracao unica)
insert into public.store_settings (id, store_name, cnpj, address, city, state, zip_code, phone, whatsapp, instagram)
values (true, 'Zig Zag Baby (TESTE)', '00.000.000/0001-00', 'Rua Ficticia, 100', 'Cidade Teste', 'SP',
        '00000-000', '(11) 0000-0000', '5511900000000', '@zigzag_teste')
on conflict (id) do update set store_name = excluded.store_name;

-- Categorias
insert into public.categories (id, slug, name, description, sort_order) values
  ('11111111-0000-4000-8000-000000000001', 'bodies',    'Bodies',    'Categoria de teste', 1),
  ('11111111-0000-4000-8000-000000000002', 'conjuntos', 'Conjuntos', 'Categoria de teste', 2),
  ('11111111-0000-4000-8000-000000000003', 'acessorios','Acessorios','Categoria de teste', 3)
on conflict (id) do nothing;

-- Produtos (inclui casos de estoque baixo, esgotado, promocao, Pix e inativo)
insert into public.products (id, category_id, slug, name, description, price, compare_at_price, pix_price, promo_price,
                             sku, stock, is_featured, is_active, status, brand, color, weight_kg, low_stock_threshold) values
  ('22222222-0000-4000-8000-000000000001','11111111-0000-4000-8000-000000000001','body-teste-algodao','Body Teste Algodao',
   'Produto ficticio para testes.', 59.90, 79.90, 54.90, null, 'TST-001', 20, true,  true, 'ativo',   'Marca Teste','Branco',0.150,5),
  ('22222222-0000-4000-8000-000000000002','11111111-0000-4000-8000-000000000001','body-teste-listrado','Body Teste Listrado',
   'Produto ficticio com variacoes.',      49.90, null,  null, 44.90, 'TST-002',  0, false, true, 'ativo',   'Marca Teste','Azul',  0.150,5),
  ('22222222-0000-4000-8000-000000000003','11111111-0000-4000-8000-000000000002','conjunto-teste-inverno','Conjunto Teste Inverno',
   'Produto ficticio com estoque baixo.', 129.90, 149.90,119.90, null, 'TST-003',  3, true,  true, 'ativo',   'Marca Teste','Cinza', 0.400,5),
  ('22222222-0000-4000-8000-000000000004','11111111-0000-4000-8000-000000000003','touca-teste','Touca Teste',
   'Produto ficticio esgotado.',           24.90, null,  null, null, 'TST-004',  0, false, true, 'esgotado','Marca Teste','Rosa',  0.050,5),
  ('22222222-0000-4000-8000-000000000005','11111111-0000-4000-8000-000000000003','manta-teste-inativa','Manta Teste Inativa',
   'Produto ficticio inativo (nao deve aparecer na loja).', 89.90, null, null, null, 'TST-005', 10, false, false, 'inativo','Marca Teste','Bege', 0.300,5)
on conflict (id) do nothing;

-- Variacoes do produto 2 (estoque fica nas variacoes)
insert into public.product_variants (id, product_id, color, size, sku, stock, price_override) values
  ('33333333-0000-4000-8000-000000000001','22222222-0000-4000-8000-000000000002','Azul','RN','TST-002-RN', 5, null),
  ('33333333-0000-4000-8000-000000000002','22222222-0000-4000-8000-000000000002','Azul','P', 'TST-002-P',  1, null),
  ('33333333-0000-4000-8000-000000000003','22222222-0000-4000-8000-000000000002','Azul','M', 'TST-002-M',  0, 52.90)
on conflict (id) do nothing;

-- Custos (para relatorios de margem)
insert into public.product_costs (product_id, cost_price, mp_fee, shipping_cost, packaging_cost, tax_cost) values
  ('22222222-0000-4000-8000-000000000001', 25.00, 2.50, 0, 1.00, 3.00),
  ('22222222-0000-4000-8000-000000000002', 20.00, 2.00, 0, 1.00, 2.50),
  ('22222222-0000-4000-8000-000000000003', 60.00, 5.00, 0, 2.00, 6.00)
on conflict (product_id) do nothing;

-- Cupons (ativo percentual, ativo fixo com minimo, expirado, esgotado)
insert into public.coupons (id, code, description, discount_type, discount_value, min_order, is_active, expires_at, max_uses, used_count) values
  ('44444444-0000-4000-8000-000000000001','TESTE10',  'Cupom ficticio 10%',        'percent', 10.00,   0, true,  null,                     null, 0),
  ('44444444-0000-4000-8000-000000000002','TESTE20RS','Cupom ficticio R$ 20',      'fixed',   20.00, 100, true,  null,                     null, 0),
  ('44444444-0000-4000-8000-000000000003','EXPIRADO', 'Cupom ficticio expirado',   'percent', 15.00,   0, true,  now() - interval '1 day', null, 0),
  ('44444444-0000-4000-8000-000000000004','ESGOTADO', 'Cupom ficticio sem usos',   'percent',  5.00,   0, true,  null,                     1,    1)
on conflict (id) do nothing;

-- =====================================================================
-- Usuario administrador de TESTE
-- 1) No painel do projeto de testes: Authentication > Users > Add user,
--    e-mail ficticio (ex.: admin.teste@example.com) e senha forte, marcando
--    "Auto Confirm User".
-- 2) Depois rode o bloco abaixo, trocando o e-mail se usou outro.
--    O gatilho on_auth_user_created ja cria a linha em public.profiles.
-- =====================================================================
insert into public.admin_profiles (id, full_name, email, role, is_active)
select u.id, 'Admin Teste', u.email, 'owner', true
from auth.users u
where u.email = 'admin.teste@example.com'
on conflict (id) do update set role = 'owner', is_active = true;

-- Conferencia rapida
select (select count(*) from public.products)         as produtos,
       (select count(*) from public.product_variants) as variacoes,
       (select count(*) from public.coupons)          as cupons,
       (select count(*) from public.admin_profiles)   as admins;
