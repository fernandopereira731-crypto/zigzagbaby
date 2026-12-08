# Correções de segurança — Zig Zag Baby

Status: **preparado, NÃO aplicado**. Nada foi executado no banco de produção e o site não foi publicado.

## Arquivos

| Arquivo | Função |
| --- | --- |
| `002_security_hardening.sql` | Migração principal (funcionários, pedidos, cupons, variações, idempotência, limite por telefone, vinculação de pedidos). Guarda as definições antigas em `zz_backup.security_hardening` antes de alterar. |
| `003_close_public_coupon_read.sql` | Fecha a listagem pública de cupons. Só depois do novo frontend no ar. |
| `002_rollback.sql` | Reverte 003 e 002 usando o backup gravado pela própria 002. Não apaga pedidos. |
| `004_security_tests.sql` | Testes; terminam em `ROLLBACK`, não gravam nada. |

Frontend alterado: `checkout-client.tsx`, `checkout-service.ts` (envia `variant_id` e chave de idempotência, mostra o código do pedido), `account-sync.ts`, `store-context.tsx`, `catalog-types.ts`, `catalog-data.ts`, `product-info.tsx`, `mobile-buy-bar.tsx`, `product-card.tsx` (levam o `variantId`), `coupons-service.ts` (usa `validate_coupon`), `account-orders-service.ts`, `account-panels.tsx`, `account-client.tsx`, `claim-order-form.tsx` (novo: vincular pedido feito sem cadastro).

## Ordem de aplicação

1. **Backup** (veja abaixo) e anotar a hora.
2. Aplicar `002_security_hardening.sql`. A `create_order` nova aceita as chamadas do frontend antigo (sem `variant_id` cai no casamento por tamanho; sem chave de idempotência funciona como antes), então a loja atual continua vendendo.
3. Rodar `004_security_tests.sql` com valores reais.
4. Publicar o frontend desta branch.
5. Testar uma compra real (Pix, dinheiro, cartão; com e sem cupom; com embalagem).
6. Aplicar `003_close_public_coupon_read.sql`.

Se publicar o frontend antes da 002, o checkout chamaria `validate_coupon`/`claim_guest_order`, que ainda não existem — por isso a ordem acima.

## Reversão

- Frontend: republicar o deployment anterior no Vercel (Deployments → deployment anterior → Promote).
- Banco: rodar `002_rollback.sql`. Ele restaura funções, políticas e permissões salvas. As colunas novas (`idempotency_key`, `claim_code_hash`, `pix_discount_rate`, `gift_wrap_fee`, …) ficam no lugar, sem efeito, para não perder dados.
- Reverter o banco **depois** de voltar o frontend.

## Backup no Supabase

Dashboard → Project Settings → **Database → Backups** (ou Database → Backups no menu). No plano Free não há backup diário automático acessível; no Pro há backups diários e PITR opcional. Se não houver backup recente disponível, exporte antes: Database → Backups → "Download", ou `pg_dump` pela connection string.

## Configuração manual de autenticação

Nada obrigatório. O histórico usa o ID do usuário logado, não o e-mail. Recomendado: Authentication → Providers → Email → manter **Confirm email** ligado. Pedidos feitos sem cadastro só entram na conta com número + código do pedido (máx. 10 tentativas erradas por hora por conta).

## Proteção adicional contra pedidos falsos (proposta, não implementada)

Limite por IP no Vercel (Firewall → Rate limiting, regra para a rota/RPC de pedido, ex. 10/min por IP) — gratuito no plano atual, não bloqueia clientes legítimos e não pode ser usado por terceiros para travar a loja, ao contrário de um bloqueio global.

## Pendências para a próxima etapa

- Devolução automática de estoque em cancelamentos.
- Reestruturação das permissões operacionais do caixa.
- Notificações sonoras e Supabase Realtime.
- Notificações Web Push.
- CAPTCHA.
- Expiração automática de pedidos pendentes.
