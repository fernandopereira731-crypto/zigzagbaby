# Segurança - estado atual, testes, implantação e reversão

Nada aqui foi executado em produção. Cada etapa em produção depende de autorização expressa.

> **Os testes práticos pelo navegador ainda NÃO foram realizados**, nem na loja nem no painel. Até agora só houve testes de banco em ambiente isolado com dados fictícios (004, 005, 006 e o ciclo completo), leitura de código e checagem de tipos (TypeScript).

## Arquivos

| Arquivo | Função |
|---|---|
| `002_security_hardening.sql` | Funcionários, pedidos, checkout, pedido manual, idempotência, vínculo de pedidos, travas do caixa |
| `003_close_public_coupon_read.sql` | Fecha o acesso direto à tabela `coupons` |
| `003_rollback.sql` | Reverte a 003 |
| `002_rollback.sql` | Reverte a 002 (recusa rodar com a 003 aplicada) |
| `002_emergency_checkout.sql` | Último recurso, **não é procedimento normal de recuperação** (ver seção própria) |
| `004_security_tests.sql` | 130 testes de segurança transacionais (terminam com ROLLBACK) |
| `005_concurrency_tests.sh` | 31 verificações de concorrência em 8 cenários, com sessões independentes |
| `006_financial_tests.sql` | 38 testes financeiros transacionais (terminam com ROLLBACK) |
| `run_isolated_tests.sh` | Ciclo completo: reset, 002, 004, 003, 004, 005, 006, rollback, comparação do estado original e reaplicação |

## Resultado da última rodada (banco isolado, dados fictícios)

- **004:** 130 testes, todos aprovados.
- **005:** 8 cenários, 31 verificações, todas aprovadas.
- **006:** 38 de 38 aprovados.
- **Ciclo completo:** aprovado, inclusive rollback, conferência do estado original e reaplicação.

### O que cada arquivo cobre

- **004 (segurança):** permissões, funcionários e último proprietário, escrita direta em pedidos, preços, Pix, embalagem, frete, cupons, variações e cores, estoque, idempotência sequencial, vínculo por código, limite de tentativas, limite por telefone e cupons fechados pela 003.
- **005 (concorrência), 8 cenários:**
  1. última unidade de um produto disputada;
  2. última unidade de uma variação disputada;
  3. pedido do site e pedido manual do painel disputando o mesmo estoque;
  4. item repetido em várias linhas do mesmo pedido;
  5. prevenção de estoque negativo;
  6. mesma chave de idempotência em paralelo;
  7. cupom com limite usado em paralelo;
  8. admin editando o produto enquanto acontecem vendas (o estoque vendido não é restaurado).
- **006 (financeiro):** pedido manual, preço negociado, abertura, movimentações e fechamento do caixa, pagamentos, relatórios e o que um cliente comum consegue fazer nessas áreas.

O ROLLBACK do 004 e do 006 desfaz linhas e esquemas, mas **não desfaz o avanço de sequências** (`order_number_seq`, ids). O 005 grava de verdade no banco isolado e apaga as próprias fixtures no final. Nenhum teste chama serviços externos.

## Correções realizadas

**Banco (002 e 003):**
- `create_order` recalcula no servidor preços, promoções, cupons e frete. Aceita a chamada antiga, então o site atual continua vendendo.
- Idempotência por chave, inclusive com envios simultâneos.
- Validação de variação e cor pertencentes ao produto.
- Limite de 3 pedidos pendentes por telefone por hora e limite de tentativas.
- `origin = 'site'` obrigatório nos pedidos da loja.
- Código de vinculação para pedidos sem cadastro (guardado em `zz_private`). A busca insegura por e-mail (`get_orders_by_email`) foi desligada.
- Bloqueio de escrita direta em pedidos pela chave pública.
- Proteção de funcionários e do último proprietário.
- `admin_create_order`: bloqueia as linhas em ordem fixa (produtos, depois variações) e soma itens repetidos antes de baixar o estoque. Recusa desconto, frete e preço negativos.
- Caixa: movimentações e fechamentos não podem ser alterados nem apagados, e caixa fechado não pode ser reaberto, mesmo com a chave de serviço.
- 003: a tabela `coupons` deixa de ser lida diretamente. Os cupons são validados só no servidor.

**Aplicação (branch `v0/security-hardening`):**
- Checkout e conta da cliente usando as novas funções, com formulário de vínculo por código.
- Painel: ao editar um produto, o estoque só é gravado se o admin mudou o número **e** se o valor no banco ainda for o que estava na tela. Caso contrário, aparece o aviso: "O estoque deste produto mudou enquanto você editava (provavelmente houve uma venda). Nada foi alterado no estoque...".
- Checkout em manutenção: mostra o botão do WhatsApp e desativa o botão de finalizar.

## Regras comerciais aprovadas

- O preço é o mesmo no catálogo, no carrinho e no checkout. Promoções e cupons são preservados.
- **Não há desconto exclusivo no Pix.** O pedido cobra `promo_price`/`price`. `pix_price` aparece no catálogo, mas não muda o valor cobrado.
- Taxa Pix, taxa de embrulho e taxa de entrega agendada ficam fixas em 0 (o painel não tem configuração para elas).
- O pedido manual do painel aceita preço negociado, desde que não seja negativo.
- Durante a manutenção do checkout, a compra é feita pelo WhatsApp.
- O Mercado Pago continua **desativado**.
- **Não** haverá expiração automática de 30 minutos para pedidos com pagamento na entrega.

## Controle de aplicação

`zz_backup.migration_runs` registra cada aplicação. Um índice único impede duas aplicações abertas da mesma migração, mesmo se forem disparadas ao mesmo tempo. Os scripts recusam:
- aplicar a 002 ou a 003 de novo;
- aplicar a 003 sem a 002, ou com a 002 em modo emergencial;
- reverter a 002 com a 003 aplicada.

`zz_backup.objects` guarda a DDL, o dono e a ACL (com `WITH GRANT OPTION`) de cada função alterada, todas as políticas das tabelas alteradas (inclusive `FOR ALL`) e o comando que desfaz cada objeto criado. O backup continua guardado depois do rollback, até você confirmar a recuperação manualmente (o comando comentado fica no final do `002_rollback.sql`).

Ao entrar em produção, a 002 aborta se `is_admin()` não verificar `is_active`, se `orders.origin` não aceitar `'site'` ou se a RLS estiver desligada.

## Testes em ambiente isolado (gratuito, sem tocar a produção)

1. Instale o Docker Desktop e o Supabase CLI. Na pasta do projeto, rode `supabase init` e `supabase start`. O banco local fica em `postgresql://postgres:postgres@127.0.0.1:54322/postgres`.
2. Carregue no banco local **apenas a estrutura** da produção, sem dados: `supabase db dump --schema-only -f /tmp/schema.sql` (leitura de estrutura, exige a senha do banco e sua autorização) e depois `psql "$ZZ_TEST_DB_URL" -f /tmp/schema.sql`.
3. Rode `ZZ_TEST_DB_URL=postgresql://postgres:postgres@127.0.0.1:54322/postgres bash scripts/security/run_isolated_tests.sh`.

Proteções: os scripts só aceitam `127.0.0.1` ou `localhost`, exigem `zz.isolated_test=yes` e param se o banco tiver usuários ou pedidos reais.

## Teste da Preview da Vercel com um Supabase isolado

O banco local (`supabase start`) não é acessível pela Vercel. Para testar a Preview sem tocar a produção:

1. Crie um **segundo projeto gratuito** no Supabase (teste). O plano gratuito permite 2 projetos ativos.
2. Carregue nele só a estrutura da produção (passo 2 acima) e dados fictícios. Depois aplique a 002 (e, mais tarde, a 003).
3. Em Authentication > URL Configuration do projeto de teste, adicione o domínio da Preview (`https://*-zig-zag-baby.vercel.app/**`) nas URLs de redirecionamento.
4. Na Vercel (Settings > Environment Variables), crie variáveis **apenas para o ambiente Preview e só para a branch `v0/security-hardening`**, com os valores do projeto de teste: `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_ANON_KEY`, `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_SERVICE_ROLE_KEY`, `SUPABASE_SECRET_KEY`, `SUPABASE_JWT_SECRET`, `NEXT_PUBLIC_DEV_SUPABASE_REDIRECT_URL` e as `POSTGRES_*`. Variáveis por branch prevalecem sobre as gerais da Preview.
   - Atenção: a integração Supabase da Vercel pode sincronizar as variáveis da produção em todos os ambientes. Confira que **nenhuma** variável da Preview dessa branch aponta para a produção.
   - Deixe `MERCADO_PAGO_ACCESS_TOKEN` e `NEXT_PUBLIC_MERCADO_PAGO_PUBLIC_KEY` vazias ou com credenciais de teste nessa Preview.
5. Faça um novo deploy da Preview (as variáveis só valem em deploys novos) e mantenha a Deployment Protection ligada.
6. Antes de qualquer teste, confirme no navegador (DevTools > Network) que as chamadas vão para `https://<ref-do-projeto-de-teste>.supabase.co` e não para o ref da produção.
7. Teste com dados fictícios: pedido sem cupom, com cupom, sem cadastro com vínculo por código, edição de estoque no painel, caixa (abrir, lançar, fechar), pedido manual e o aviso de manutenção com WhatsApp.

## Backup antes da produção (plano gratuito)

O plano gratuito não oferece backup para baixar, então o backup precisa ser feito por você, numa pasta criptografada.

```
supabase db dump --db-url $env:DB_URL -f roles.sql --role-only
supabase db dump --db-url $env:DB_URL -f schema.sql
supabase db dump --db-url $env:DB_URL -f data.sql --use-copy --data-only
pg_dump $env:DB_URL -Fc --no-owner -f completo.dump
```

O que cada comando inclui:
- `data.sql` (`--data-only`) inclui os **registros** de `auth` (usuários, identidades) e de `storage` (informações dos arquivos), além de `public`. Algumas tabelas internas do Supabase ficam de fora, o que é esperado.
- `schema.sql` **não inclui** a estrutura dos schemas gerenciados `auth` e `storage`. Gatilhos, funções ou políticas que vocês criaram neles (por exemplo, gatilho em `auth.users` que cria o perfil, ou políticas dos buckets em `storage.objects`) **não** ficam nesse arquivo. Para guardá-los, rode também:
  `supabase db dump --db-url $env:DB_URL -f auth_storage_schema.sql --schema auth,storage`
  Esse arquivo serve de registro. Na restauração, aplique dele só o que foi criado por vocês, porque o novo projeto já tem esses schemas.
- `completo.dump` (`pg_dump` sem `--schema`) inclui todos os schemas, inclusive `auth` e `storage`, com estrutura e registros. É a segunda cópia de segurança. Restaurá-lo inteiro num projeto Supabase gera conflitos nos schemas gerenciados, por isso use `pg_restore --schema=...` ou consulte o arquivo quando precisar.
- Para confirmar que `auth` e `storage` estão no backup: `Select-String -Path data.sql -Pattern 'COPY "auth"."users"','COPY "storage"."objects"'`.
- **Não ficam no backup:** os arquivos do Storage (baixe com `rclone` pelas chaves S3 do projeto e apague as chaves depois), as configurações de Authentication (provedores, URLs, modelos de e-mail), Edge Functions e segredos.

Valide a recuperação restaurando num projeto separado e comparando contagens (incluindo `auth.users` e `storage.objects`), políticas, funções, gatilhos e permissões. Depois apague esse projeto, porque ele contém dados pessoais reais (LGPD).

## Implantação (cada passo depende de autorização)

1. Backup acima, com a recuperação validada.
2. Ciclo completo aprovado no ambiente isolado e Preview testada com o Supabase isolado.
3. `002_security_hardening.sql` em horário de pouco movimento. O site atual continua vendendo.
4. Teste no site atual um pedido sem cupom.
5. Publique o frontend desta branch como Preview, depois promova para produção e repita um pedido rápido.
6. `003_close_public_coupon_read.sql` e teste de novo um pedido com cupom.
7. Acompanhe pedidos e logs nas primeiras horas.

## Reversão (procedimento normal, sempre nesta ordem)

1. `003_rollback.sql`, se a 003 estiver aplicada.
2. Instant Rollback do frontend na Vercel.
3. `002_rollback.sql`.

Nessa ordem não é preciso modo de manutenção, porque cada passo mantém o checkout funcionando. Se o frontend for revertido **antes** do `003_rollback`, o checkout antigo deixa de validar cupons (pedidos sem cupom continuam funcionando). Nesse caso, rode o `003_rollback.sql` imediatamente.

### Pedidos criados depois das migrações

Os rollbacks só mexem em funções, políticas, gatilhos e permissões. Eles não apagam nem alteram pedidos, itens, vínculos de clientes, estoque, cupons usados, caixa ou registros financeiros. O estoque já baixado continua baixado e o schema `zz_private` é mantido, então os códigos de vinculação entregues voltam a valer se a 002 for reaplicada.

Limites desta garantia:
- O ciclo testou o rollback sem pedidos persistentes criados depois da migração (o 005 apaga as próprias fixtures). Pedidos reais criados entre a aplicação e o rollback **não foram testados**.
- Depois do rollback, o frontend antigo não usa os códigos de vinculação e volta a usar `get_orders_by_email` (busca por e-mail, insegura). Reaplique a 002 assim que possível.
- As travas do caixa saem com o rollback. Movimentações e fechamentos voltam a poder ser alterados pelo painel antigo.

Antes e depois do rollback, registre e compare:
```
select count(*), max(created_at) from public.orders;
select count(*) from public.order_items;
select sum(stock) from public.products;
```
Os números devem ser iguais antes e depois de cada passo da reversão.

## `002_emergency_checkout.sql` (último recurso, não é recuperação normal)

**Não use como procedimento normal de recuperação.** O caminho normal é a reversão acima. Este arquivo só existe para o caso extremo em que a nova `create_order` recusa pedidos legítimos e a reversão completa não é possível. Ele volta apenas a `create_order` original e reabre:
- pedidos falsos em massa (o limite por telefone cai);
- pedidos duplicados por reenvio (a idempotência cai);
- pedidos com variação ou cor inexistente ou de outro produto;
- pedidos sem código de vinculação;
- pedidos sem `origin = 'site'`.

Continuam valendo a proteção de funcionários e do último proprietário, o bloqueio de escrita direta em pedidos, a busca por e-mail desligada e os cupons fechados (se a 003 estiver aplicada). Para sair da emergência: `002_rollback.sql`, depois a 002 corrigida. O uso dele depende de autorização específica.

## Pedidos antigos feitos sem cadastro

Esses pedidos não têm código de vinculação, e a busca por e-mail continua desligada. A cliente fala com a loja pelo WhatsApp, o proprietário confere nome, telefone e itens e associa o pedido no SQL Editor com `update public.orders set profile_id = '<id da conta>' where order_number = '<número>' and profile_id is null;`.

## Riscos restantes

- **Testes pelo navegador ainda não realizados** (loja e painel). A mensagem de estoque desatualizado e o aviso de manutenção com WhatsApp só foram conferidos por leitura de código.
- Aplicar a 002 e a 003 em produção fora da ordem do runner não foi testado.
- Rollback com pedidos reais criados depois das migrações não foi testado (ver seção acima).
- O caixa barra alterações sem mostrar erro. Hoje nenhuma tela edita lançamentos, mas uma tela futura poderia parecer salvar sem ter salvado.
- A proteção contra salvar estoque desatualizado no painel só vale depois que esta versão for publicada.
- O limite de 3 pedidos pendentes por telefone por hora é parcial: quem usa vários telefones consegue contorná-lo.
- O firewall da Vercel não protege chamadas diretas ao Supabase com a chave pública. A proteção real fica no banco.
- As sequências avançam durante os testes transacionais (só afeta o banco isolado).
- O plano gratuito não tem backup baixável. Sem o backup manual validado, não há como voltar os dados.

## Etapa 1 - migração 009 (permissões por papel e limites de valores)

Status: em andamento, pausada (ver "Ponto de parada da 009" abaixo). Aplicada só no banco de testes `pzasadzmutvzclwfugvd`, com os 101 testes aprovados. Não aplicada em produção. Branch `v0/security-hardening`. A 010 (caixa) e as correções de tela NÃO fazem parte desta etapa.

Auditoria (já concluída, não repetir):
- `is_admin()` = qualquer perfil ativo, sem olhar o papel. Papéis existentes hoje: só `owner` e `staff`.
- Políticas com `is_admin()`: products, product_variants, product_images, categories (ALL); product_costs (CRUD); coupons (CRUD); orders e order_items (CRUD); store_settings (ALL); admin_profiles (SELECT); profiles, addresses, children_profiles, product_reviews (leitura do painel).
- RPCs com `is_admin()`: admin_create_order, admin_delete_order, admin_get_customer_detail, admin_list_customers, admin_marketing_segments, admin_reports. `set_checkout_enabled` já é só owner.
- Caixa usa `is_cash_operator()` (owner, admin, manager, gerente, caixa). Fica para a 010.
- Colunas numéricas cobertas: products (price, compare_at_price, pix_price, promo_price numeric(10,2); weight_kg numeric(10,3); stock, low_stock_threshold, review_count int; rating numeric(2,1)), product_variants (price_override, stock), product_costs (cost_price, mp_fee, shipping_cost, packaging_cost, tax_cost numeric(10,2)), coupons (discount_value, min_order numeric(10,2); max_uses, used_count int), cash_registers.opening_amount, cash_movements.amount, expenses.amount, cash_closings (opening_amount, total_*, expected_cash, counted_cash, difference) numeric(12,2).
- Vínculo pedido-caixa: `cash_movements.order_id` (índice único `uq_movement_order`).
- Postgres trata `NaN` como maior que qualquer número: `x >= 0` aceita `NaN`. Nenhum dado atual tem `NaN`.

Decisões aprovadas:
- Owner: tudo (custos, margens, relatórios, configurações, usuários).
- Admin: produtos, variações, imagens, categorias e cupons. Sem custos, margens nem relatórios gerenciais.
- Staff: consulta produtos e estoque, registra pedidos e atualiza status autorizados.
- Exclusão de pedido: só owner, e nunca de pedido pago ou vinculado ao caixa.
- Limites: sem NaN/Infinity, 0 a 99.999.999,99; cupom percentual até 100%; diferença do fechamento de caixa pode ser negativa.

Revisão dos arquivos (aplicada só no banco de testes; testes executados e aprovados, ver "Ponto de parada da 009"):
- `009_role_permissions.sql`, `009_rollback.sql`, `009_role_tests.sql` (transação com ROLLBACK no final).
- Pedidos: políticas de INSERT/SELECT/UPDATE da 002 mantidas. Gatilho `zz_guard_order_update`:
  - para todos os perfis logados: pedido vinculado ao caixa não muda valores nem pagamento; pedido pago não muda valores nem forma de pagamento; só a owner estorna pagamento;
  - staff: só muda `status`, nas transições permitidas; não cancela pedido pago ou vinculado ao caixa;
  - cliente: continua sem política de UPDATE/DELETE; checkout e vínculo (SECURITY DEFINER) não mudam valores e seguem funcionando.
- Pagamento na entrega: RPC `staff_register_payment(pedido, forma, referência)` para staff e gestão. Trava a linha, aceita só `cash`/`pix`/`card`, recusa pedido já pago, cancelado ou vinculado ao caixa, não altera valores e grava quem registrou em `zz_order_payment_log` (um registro por pedido). Não cria movimentação de caixa.
- Clientes: leitura direta de `profiles` só pela gestão. Staff usa `staff_search_customers(texto)` (mínimo 2 caracteres, até 20 resultados, só id, nome, telefone e e-mail). `admin_list_customers` e `admin_get_customer_detail` ficam para owner/admin; relatórios e marketing só owner.
- Exclusão: pedido vinculado ao caixa é bloqueado para qualquer chamador e qualquer status, com mensagem clara. Pedido pago ou em andamento continua bloqueado. Só a owner exclui.
- Produtos e custos: `product_costs` é apagado em cascata ao excluir produto (FK `on delete cascade`). O gatilho `zz_guard_cost_delete` impede que admin/staff apaguem custos, inclusive por cascata. Produto ou variação que aparece em pedidos não pode ser excluído (desativar). Admin edita produto sem ler nem gravar custos (RLS só owner).
- Rollback: restaura as 5 RPCs pela definição salva (mantém permissões), volta todas as políticas para `is_admin()`, remove gatilhos, RPCs novas, restrições e funções. Remove `zz_security_fn_backup` só se não houver registros de outras migrações; `zz_order_payment_log` só se vazia (com registros, fica sem acesso pelo app). Nenhum dado de negócio é alterado.

Obrigatório antes da aprovação final de segurança (fora da 009):
- `app/api/admin/create-customer`: exigir sessão de painel ativa (staff, admin ou owner), validar campos no servidor e só então usar a chave de serviço.
- `app/api/admin/delete-customer`: exigir owner ativo antes de usar a chave de serviço.
- Formulário de produtos: não enviar nem exibir custo para quem não é owner (hoje grava em `product_costs`, o que passará a falhar para admin).
- Tela de pedido manual: trocar a busca de clientes do staff para `staff_search_customers`, e o botão de pagamento para `staff_register_payment`.
- Revisar leitura de `addresses` e `children_profiles` pelo staff.

### Ponto de parada da 009 (25/12/2026)

Nada foi aplicado em produção. Nada foi publicado, não houve merge e não há PR aberto. A 010 não foi iniciada.

**Estado da migração:**
- `009_role_permissions.sql` está aplicada **apenas** no banco de testes `pzasadzmutvzclwfugvd`. O script de testes só roda se as funções da 009 (`staff_register_payment`, `is_manager`) existirem, e ele rodou.
- `009_rollback.sql` está escrito, mas **não foi executado** em nenhum banco.
- Ainda não foi confirmado que a versão aplicada no banco de testes é idêntica ao arquivo atual do branch (ver próximos passos).

**Resultado dos testes (`009_role_tests.sql`, banco de testes):**
- **APROVADO: 101 de 101 testes OK, 0 falhas, 0 testes pulados.**
- Grupos: valores (V1–V3), visitante não logado (X1–X10), funcionário inativo (I1–I9), cliente (C1–C9), staff (S0–S23), admin (A1–A19), owner (O1–O15) e servidor/chave de serviço (R0–R11).
- Só registros fictícios criados pelo próprio script: owner, admin, staff ativo, staff inativo e cliente, além de produtos, custos, pedidos, itens, caixa e movimentação. Ids `00000000-0009-…`, e-mails `t009-…@zz-test.invalid`, códigos `T009-…` e `t009-…`. Nenhum funcionário existente teve o papel alterado. O script para antes de começar se já existir algum desses ids ou o schema `zz_t009`.
- Todo UPDATE e DELETE filtra pelos ids ou códigos fictícios. Depois das tentativas bloqueadas, o script confere se os registros fictícios continuam intactos.
- Cada erro esperado é conferido pelo SQLSTATE **e** pela mensagem (por exemplo `42501` com a mensagem do gatilho certo, `23505` no pagamento duplicado, `22023` na forma de pagamento inválida, `23514` na constraint de valores, `P0001` nas RPCs gerenciais). Comando aceito, outro código ou outra causa contam como falha. Bloqueios por RLS exigem 0 linhas afetadas ou visíveis.
- O resultado só sai APROVADO se exatamente 101 testes forem registrados. Tudo roda numa única transação, e o relatório final é emitido como erro, o que desfaz a transação inteira em qualquer resultado.

**Confirmação de limpeza (consulta somente leitura, logo depois da execução):** 0 registros fictícios em `auth.users`, `admin_profiles`, `profiles`, `orders`, `products`, `cash_registers` e `zz_order_payment_log`, e o schema `zz_t009` não existe. Como em todo teste transacional, as sequências podem ter avançado.

**Commits da 009 no branch `v0/security-hardening`:**

| Commit | Descrição |
|---|---|
| `16942b6` | Cria a 009: permissões por papel e limites de valores, com rollback |
| `da421bc` | Revisão: RPC de pagamento do staff, busca de clientes, travas de exclusão e de custos, primeiros testes |
| `bb7aa1b` | Novo recebimento após estorno, com histórico; reaproveita o log de pagamentos preservado na reaplicação |
| `68780f8` | Reforço das travas de pedidos e pagamentos |
| `693c7a8` | Testes: remove a coluna inexistente `order_items.total_price` |
| `7cd16e1` | Testes reescritos: só registros fictícios, inativo e visitante, SQLSTATE e mensagem, nenhum teste pulado |

**Próximos passos (cada um depende de autorização):**
1. **Comparação dos hashes:** conferir que o `009_role_permissions.sql` aplicado no banco de testes é o mesmo do branch (hash do arquivo e das definições das funções, políticas e gatilhos no banco).
2. **Rollback e reaplicação:** rodar `009_rollback.sql` no banco de testes, comparar com o estado anterior à 009, reaplicar a 009 e rodar de novo os 101 testes. Inclui conferir a preservação de `zz_order_payment_log` com registros.
3. **Concorrência (ainda não testada):** pagamentos simultâneos no mesmo pedido pela `staff_register_payment`, estorno e novo recebimento ao mesmo tempo, mudança de status concorrente e exclusão disputando com pagamento. Os testes atuais são todos sequenciais numa única sessão.
4. **Permissões na interface:** formulário de produtos sem custo para quem não é owner, pedido manual usando `staff_search_customers` e `staff_register_payment`, e mensagens claras quando o banco recusar uma ação. Sem isso, admin e staff vão ver erros ao usar telas que hoje gravam direto.
5. **APIs de clientes:** corrigir `app/api/admin/create-customer` (sessão de painel ativa e validação no servidor antes da chave de serviço) e `app/api/admin/delete-customer` (owner ativo antes da chave de serviço).

**Pendências que continuam valendo:** testes pelo navegador (loja e painel) não realizados; revisão de `addresses` e `children_profiles` pelo staff; a 009 não deve ir para produção antes dos passos 1 a 5, do backup validado e de autorização expressa.

## Pendências futuras (fora deste escopo)

- Devolução de estoque em cancelamentos, com proteção contra duplicidade (idempotente, uma única devolução por pedido). Hoje o cancelamento não devolve estoque, então não há risco de devolução duplicada, mas o estoque fica baixado até ajuste manual.
- Separação das permissões do caixa e do proprietário
- Notificações sonoras, Realtime e Web Push
- CAPTCHA e proteção adicional contra pedidos falsos
- Migração da criação de pedidos para uma rota protegida do servidor
- Reserva temporária de estoque para futuros pagamentos online
