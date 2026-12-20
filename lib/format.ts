export function formatBRL(value: number) {
  return value.toLocaleString('pt-BR', {
    style: 'currency',
    currency: 'BRL',
  })
}

export const STORE_TIME_ZONE = 'America/Sao_Paulo'
// Brasília não tem horário de verão desde 2019; o deslocamento é fixo.
const STORE_UTC_OFFSET = '-03:00'

const dayKeyFormatter = new Intl.DateTimeFormat('en-CA', {
  timeZone: STORE_TIME_ZONE,
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
})

/** Dia civil (YYYY-MM-DD) de um instante no fuso da loja. */
export function storeDayKey(value: string | Date = new Date()): string {
  return dayKeyFormatter.format(typeof value === 'string' ? new Date(value) : value)
}

/** Formata uma data sem horário (YYYY-MM-DD) como DD/MM/AAAA, sem conversão de fuso. */
export function formatDateOnly(day: string | null | undefined): string {
  if (!day) return ''
  const [y, m, d] = day.slice(0, 10).split('-')
  if (!y || !m || !d) return ''
  return `${d}/${m}/${y}`
}

/** Formata um instante (timestamp) como data no fuso da loja. */
export function formatStoreDate(value: string | Date): string {
  return new Date(value).toLocaleDateString('pt-BR', { timeZone: STORE_TIME_ZONE })
}

/** Formata um instante (timestamp) como data e hora no fuso da loja. */
export function formatStoreDateTime(
  value: string | Date,
  options: Intl.DateTimeFormatOptions = {},
): string {
  return new Date(value).toLocaleString('pt-BR', { timeZone: STORE_TIME_ZONE, ...options })
}

/** Início do dia (00:00:00) no fuso da loja, em ISO UTC. */
export function storeDayStartIso(day: string): string {
  return new Date(`${day}T00:00:00.000${STORE_UTC_OFFSET}`).toISOString()
}

/** Fim do dia (23:59:59.999) no fuso da loja, em ISO UTC. */
export function storeDayEndIso(day: string): string {
  return new Date(`${day}T23:59:59.999${STORE_UTC_OFFSET}`).toISOString()
}
