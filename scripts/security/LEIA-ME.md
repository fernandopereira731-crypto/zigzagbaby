# Segurança - procedimento de backup, implantação, testes e recuperação

Nada aqui foi executado em produção. Cada etapa em produção depende de autorização expressa.

## Arquivos

| Arquivo | Função |
|---|---|
| `002_security_hardening.sql` | Funcionários, pedidos, checkout, idempotência, vínculo de pedidos |
| `003_close_public_coupon_read.sql` | Fecha o acesso direto à tabela `coupons` |
| `003_rollback.sql` | Reverte a 003 |
| `002_rollback.sql` | Reverte a 002 (recusa rodar com a 003 aplicada) |
| `002_emergency_checkout.sql` | Volta só a `create_order` original e mantém as outras correções |
| `004_security_tests.sql` | Testes transacionais (terminam com ROLLBACK) |
| `005_concurrency_tests.sh` | Testes em sessões paralelas independentes |
| `run_isolated_tests.sh` | Ciclo completo: aplicar, testar, reverter, comparar, reaplicar e emergência |

## Controle de aplicação

`zz_backup.migration_runs` registra cada aplicação. Um índice único impede duas aplicações abertas da mesma migração, inclusive se forem disparadas ao mesmo tempo. Os scripts recusam:
- aplicar a 002 ou a 003 de novo;
- aplicar a 003 sem a 002, ou com a 002 em modo emergencial;
- reverter a 002 com a 003 aplicada.

`zz_backup.objects` guarda a DDL, o dono e a ACL (com `WITH GRANT OPTION`) de cada função alterada, todas as políticas das tabelas alteradas (inclusive `FOR ALL`) e o comando que desfaz cada objeto criado. O backup continua guardado depois do rollback, até você confirmar a recuperação manualmente (o comando comentado fica no final do `002_rollback.sql`).

## Testes em ambiente isolado (gratuito, sem tocar a produção)

1. Instale o Docker Desktop e o Supabase CLI. Na pasta do projeto, rode `supabase init` e `supabase start`. O banco local fica em `postgresql://postgres:postgres@127.0.0.1:54322/postgres`.
2. Carregue no banco local **apenas a estrutura** da produção, sem nenhum dado. Para isso, rode `supabase db dump --schema-only -f /tmp/schema.sql`, uma leitura de estrutura feita com a senha do banco, que precisa da sua autorização. Depois aplique o arquivo com `psql "$ZZ_TEST_DB_URL" -f /tmp/schema.sql`.
3. Rode `ZZ_TEST_DB_URL=postgresql://postgres:postgres@127.0.0.1:54322/postgres bash scripts/security/run_isolated_tests.sh`.

Proteções: os scripts só aceitam `127.0.0.1` ou `localhost`, exigem `zz.isolated_test=yes` e param se o banco tiver usuários ou pedidos reais.

Onde cada teste roda:
- **Numa única transação (`004`):** permissões, funcionários, acesso direto a pedidos, preços, Pix, embalagem, frete, cupons, variações, estoque, idempotência sequencial, vínculo, limite de tentativas, limite por telefone e cupons da 003.
- **Em sessões separadas (`005`):** última unidade disputada, mesma chave de idempotência em paralelo e cupom com limite usado em paralelo.
- **No ciclo (`run_isolated_tests.sh`):** aplicação, bloqueio de reaplicação, reversão com comparação do estado original, reaplicação e emergência.

O ROLLBACK do `004` desfaz linhas e esquemas, mas **não desfaz o avanço de sequências** (`order_number_seq`, ids). O `005` grava de verdade no banco isolado e apaga as próprias fixtures no final. Nenhum teste chama serviços externos.

## Implantação (cada passo depende de autorização)

1. **Backup:** use o backup do painel do Supabase (Database > Backups) e/ou `supabase db dump` (estrutura e dados) guardado fora do servidor.
2. Ciclo completo aprovado no ambiente isolado.
3. `002_security_hardening.sql`. O site atual continua vendendo, porque a nova `create_order` aceita a chamada antiga.
4. Publicar o frontend desta branch.
5. Testar uma compra real de pouco valor sem cupom, uma com cupom e uma sem cadastro com vínculo.
6. `003_close_public_coupon_read.sql`.

## Reversão (sempre nesta ordem)

1. `003_rollback.sql`, se a 003 estiver aplicada.
2. Reverter o frontend para a implantação anterior (Instant Rollback da Vercel).
3. `002_rollback.sql`.

Nessa ordem não é preciso modo de manutenção, porque cada passo mantém o checkout funcionando. Se o frontend for revertido **antes** do `003_rollback`, o checkout antigo deixa de validar cupons (os pedidos sem cupom continuam funcionando). Nesse caso, rode o `003_rollback.sql` imediatamente.

A reversão não apaga nem altera pedidos, itens, vínculos de clientes, estoque, cupons usados, caixa ou registros financeiros. O schema `zz_private` é mantido, então, ao reaplicar a 002, os códigos de vinculação já entregues continuam válidos. Depois da reversão, o frontend antigo volta a usar `get_orders_by_email` (busca por e-mail, insegura). O ideal é reaplicar a 002 assim que possível.

## Recuperação emergencial

Use quando a nova `create_order` estiver recusando pedidos legítimos. A ordem é: `003_rollback.sql` (se aplicada), depois reverter o frontend, depois `002_emergency_checkout.sql`. Volta apenas a `create_order` original.

Continuam valendo:
- a proteção de funcionários e do último proprietário;
- o bloqueio de escrita direta em pedidos;
- a busca por e-mail desligada.

Ficam suspensos temporariamente:
- o limite por telefone;
- a idempotência;
- a validação de variação e cor;
- o código de vinculação;
- `origin = 'site'`.

Para sair da emergência: `002_rollback.sql`, depois a 002 corrigida.

## Pedidos antigos feitos sem cadastro

Esses pedidos não têm código de vinculação, e a busca por e-mail continua desligada. O procedimento seguro é este: a cliente fala com a loja pelo WhatsApp e o proprietário confere nome, telefone e itens do pedido. Depois, o proprietário associa o pedido no SQL Editor com `update public.orders set profile_id = '<id da conta>' where order_number = '<número>' and profile_id is null;`.

## Limitações conhecidas

- O limite de 3 pedidos pendentes por telefone por hora é uma proteção parcial: quem usa vários telefones consegue contorná-lo.
- O firewall da Vercel não protege chamadas feitas diretamente ao Supabase com a chave pública. A proteção real fica no banco.
- `pix_price` aparece no catálogo, mas o pedido cobra `promo_price`/`price` e não aplica desconto Pix (é o comportamento atual). A taxa Pix, a de embrulho e a de entrega agendada ficam fixas em 0 dentro da `create_order`, porque o painel não tem configuração para elas.
- Ao entrar em produção, a 002 aborta se `is_admin()` não verificar `is_active`, se `orders.origin` não aceitar `'site'` ou se a RLS estiver desligada.
- `admin_create_order` não foi alterada. A ordem de bloqueio de linhas dela não foi auditada.

## Pendências futuras (fora deste escopo)

- Devolução de estoque em cancelamentos, com proteção contra duplicidade
- Separação das permissões do caixa e do proprietário
- Notificações sonoras, Realtime e Web Push
- CAPTCHA e proteção adicional contra pedidos falsos
- Migração da criação de pedidos para uma rota protegida do servidor
- Reserva temporária de estoque para futuros pagamentos online

A expiração automática de 30 minutos para pedidos com pagamento na entrega **não** será implementada. O Mercado Pago continua desativado.
