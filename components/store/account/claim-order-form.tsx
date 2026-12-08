'use client'

import { useState, type FormEvent } from 'react'
import { claimGuestOrder } from './account-orders-service'

export function ClaimOrderForm({ onClaimed }: { onClaimed?: () => void }) {
  const [orderNumber, setOrderNumber] = useState('')
  const [claimCode, setClaimCode] = useState('')
  const [pending, setPending] = useState(false)
  const [feedback, setFeedback] = useState<{ ok: boolean; message: string } | null>(null)

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (pending || !orderNumber.trim() || !claimCode.trim()) return
    setPending(true)
    setFeedback(null)
    const result = await claimGuestOrder(orderNumber, claimCode)
    setFeedback(result)
    setPending(false)
    if (result.ok) {
      setOrderNumber('')
      setClaimCode('')
      onClaimed?.()
    }
  }

  const inputClass =
    'h-11 w-full rounded-xl border border-input bg-background px-3 text-sm text-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring'

  return (
    <form
      onSubmit={handleSubmit}
      className="mt-6 flex flex-col gap-3 rounded-3xl border border-border bg-card p-5"
    >
      <div>
        <h3 className="text-sm font-bold text-foreground">
          Fez um pedido sem estar logada?
        </h3>
        <p className="mt-1 text-sm leading-relaxed text-muted-foreground">
          Informe o número e o código do pedido que apareceram na confirmação
          da compra para trazê-lo para a sua conta.
        </p>
      </div>
      <div className="flex flex-col gap-3 sm:flex-row">
        <label className="flex flex-1 flex-col gap-1">
          <span className="text-xs font-semibold text-muted-foreground">
            Número do pedido
          </span>
          <input
            value={orderNumber}
            onChange={(e) => setOrderNumber(e.target.value)}
            placeholder="ZZ-000123"
            autoComplete="off"
            maxLength={40}
            className={inputClass}
          />
        </label>
        <label className="flex flex-1 flex-col gap-1">
          <span className="text-xs font-semibold text-muted-foreground">
            Código do pedido
          </span>
          <input
            value={claimCode}
            onChange={(e) => setClaimCode(e.target.value.toUpperCase())}
            autoComplete="off"
            maxLength={40}
            className={`${inputClass} font-mono tracking-widest`}
          />
        </label>
      </div>
      <button
        type="submit"
        disabled={pending || !orderNumber.trim() || !claimCode.trim()}
        className="inline-flex h-11 items-center justify-center rounded-full bg-primary px-6 text-sm font-bold text-primary-foreground transition-opacity disabled:opacity-50"
      >
        {pending ? 'Vinculando...' : 'Vincular pedido'}
      </button>
      {feedback && (
        <p
          role="status"
          className={
            feedback.ok ? 'text-sm text-primary' : 'text-sm text-destructive'
          }
        >
          {feedback.message}
        </p>
      )}
    </form>
  )
}
