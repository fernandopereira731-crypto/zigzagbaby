// Guarda apenas o CÓDIGO do cupom entre carrinho e checkout (aba atual).
// O desconto nunca é transportado: o checkout revalida o código e o servidor
// recalcula tudo em create_order.
const KEY = 'zz-pending-coupon'
const CODE_RE = /^[A-Z0-9_-]{1,40}$/

export function savePendingCoupon(code: string) {
  try {
    const normalized = code.trim().toUpperCase()
    if (CODE_RE.test(normalized)) sessionStorage.setItem(KEY, normalized)
  } catch {
    // Armazenamento indisponível: o cliente pode digitar o cupom novamente.
  }
}

export function readPendingCoupon(): string | null {
  try {
    const value = sessionStorage.getItem(KEY)
    return value && CODE_RE.test(value) ? value : null
  } catch {
    return null
  }
}

export function clearPendingCoupon() {
  try {
    sessionStorage.removeItem(KEY)
  } catch {
    // ignora
  }
}
