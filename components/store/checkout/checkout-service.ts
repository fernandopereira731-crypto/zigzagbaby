'use client'

import { createClient } from '@/lib/supabase/client'

/** Chave de manutenção do checkout. Na dúvida (erro, sem coluna), ligado. */
export async function fetchCheckoutEnabled(): Promise<boolean> {
  const supabase = createClient()
  const { data, error } = await supabase
    .from('store_settings')
    .select('checkout_enabled')
    .eq('id', true)
    .maybeSingle()
  if (error || !data) return true
  return data.checkout_enabled !== false
}

export const CHECKOUT_MAINTENANCE_MESSAGE = 'manutenção'

export type CheckoutCustomer = {
  name: string
  email: string
  phone: string
  cpf?: string
}

export type CheckoutAddress = {
  cep: string
  street: string
  number: string
  complement?: string
  district: string
  city: string
  state: string
} | null

export type CheckoutItemInput = {
  product_id: string
  variant_id?: string | null
  size: string
  color: string
  quantity: number
}

export type CreateOrderInput = {
  customer: CheckoutCustomer
  address: CheckoutAddress
  items: CheckoutItemInput[]
  paymentMethod: string
  deliveryMethod: string
  giftWrap: boolean
  notes?: string
  couponCode?: string
  idempotencyKey: string
}

export type CreateOrderResult = {
  id: string
  order_number: string
  subtotal: number
  discount: number
  shipping: number
  gift_fee: number
  total: number
  items_count: number
  /** Só para pedidos sem login: código para vincular o pedido a uma conta depois. */
  claim_code: string | null
  replayed?: boolean
}

/**
 * Cria o pedido no Supabase via RPC `create_order`.
 *
 * Toda a lógica sensível (validação de estoque, recálculo de preços com os
 * valores do banco, baixa de estoque atômica e cálculo de descontos) roda no
 * servidor dentro da função SECURITY DEFINER. O cliente apenas envia o que o
 * usuário escolheu — nunca preços. O dono do pedido vem da sessão (auth.uid())
 * no servidor, e a chave de idempotência evita pedido duplicado em retentativas.
 */
export async function createOrder(
  input: CreateOrderInput,
): Promise<CreateOrderResult> {
  const supabase = createClient()

  const { data, error } = await supabase.rpc('create_order', {
    p_customer: input.customer,
    p_address: input.address,
    p_items: input.items,
    p_payment_method: input.paymentMethod,
    p_delivery_method: input.deliveryMethod,
    p_gift_wrap: input.giftWrap,
    p_notes: input.notes ?? null,
    p_coupon_code: input.couponCode ?? null,
    p_idempotency_key: input.idempotencyKey,
  })

  if (error) {
    throw new Error(error.message || 'Não foi possível concluir o pedido.')
  }

  return data as CreateOrderResult
}
