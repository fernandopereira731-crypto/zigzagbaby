'use client'

import { getSupabaseBrowserClient } from './auth/supabase-client'
import type { ProductStatus } from './admin-data'
import type { UploadedPhoto } from './sections/photo-uploader'

/**
 * Camada de acesso a dados do painel administrativo.
 *
 * Todas as operações usam o cliente Supabase do navegador (mesma sessão do
 * admin autenticado). As políticas RLS garantem que apenas administradores
 * possam escrever no catálogo e no bucket de imagens.
 */

export type AdminProductRow = {
  id: string
  name: string
  image: string
  category: string
  brand: string
  price: number
  /** Preço de venda efetivo (promo/pix quando houver, senão price). */
  effectivePrice: number
  /** Preço de custo (dado sensível, somente admin). */
  cost: number
  /** Margem em reais = effectivePrice - cost. */
  margin: number
  /** Margem percentual sobre o preço de venda (0 quando não há preço). */
  marginPercent: number
  stock: number
  lowStockThreshold: number
  /** true quando 0 < stock <= lowStockThreshold. */
  lowStock: boolean
  /** true quando está entre os mais vendidos dos últimos 30 dias. */
  bestSeller: boolean
  sizes: string[]
  status: ProductStatus
}

export type AdminCategory = { id: string; name: string; slug: string }

export type ProductFormValues = {
  name: string
  categoryId: string
  brand: string
  description: string
  color: string
  sizes: string[]
  /** Estoque de cada tamanho. Com tamanhos, só ele conta; sem tamanhos vale `stock`. */
  sizeStock: Record<string, number>
  price: number
  promoPrice: number | null
  /** Preço de custo (armazenado na tabela admin-only product_costs). */
  costPrice: number
  stock: number
  /** Limite para o alerta de estoque baixo. */
  lowStockThreshold: number
  status: ProductStatus
  sku: string
  barcode: string
  weightKg: number | null
  dimensions: string
}

/** Estoque lido ao abrir o produto; usado para não sobrescrever vendas feitas durante a edição. */
export type StockBaseline = {
  stock: number
  sizeStock: Record<string, number>
}

export type ProductDetail = ProductFormValues & {
  id: string
  photos: UploadedPhoto[]
  stockBaseline: StockBaseline
}

const STOCK_CONFLICT_MESSAGE =
  'O estoque deste produto mudou enquanto você editava (provavelmente houve uma venda). Nada foi alterado no estoque. Volte, abra o produto de novo e confira os números antes de salvar.'

const BUCKET = 'product-images'

function client() {
  const supabase = getSupabaseBrowserClient()
  if (!supabase) {
    throw new Error('Supabase não está conectado.')
  }
  return supabase
}

function slugify(name: string): string {
  const base = name
    .toLowerCase()
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/(^-|-$)/g, '')
  const suffix = Math.random().toString(36).slice(2, 7)
  return `${base || 'produto'}-${suffix}`
}

/** Converte um data URL (WebP) em Blob para upload. */
function dataUrlToBlob(dataUrl: string): Blob {
  const [meta, base64] = dataUrl.split(',')
  const mime = /:(.*?);/.exec(meta)?.[1] ?? 'image/webp'
  const binary = atob(base64)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
  return new Blob([bytes], { type: mime })
}

/** Faz upload das fotos (data URLs) e retorna as URLs públicas, em ordem. */
async function uploadPhotos(
  productId: string,
  photos: UploadedPhoto[],
): Promise<string[]> {
  const supabase = client()
  const urls: string[] = []
  for (let i = 0; i < photos.length; i++) {
    const photo = photos[i]
    // Fotos já existentes (http) são mantidas como estão.
    if (/^https?:\/\//.test(photo.url)) {
      urls.push(photo.url)
      continue
    }
    const blob = dataUrlToBlob(photo.url)
    const path = `products/${productId}/${Date.now()}-${i}.webp`
    const { error } = await supabase.storage
      .from(BUCKET)
      .upload(path, blob, { contentType: 'image/webp', upsert: true })
    if (error) throw new Error(`Falha ao enviar imagem: ${error.message}`)
    const { data } = supabase.storage.from(BUCKET).getPublicUrl(path)
    urls.push(data.publicUrl)
  }
  return urls
}

/**
 * Preço de venda efetivo, idêntico ao cobrado no checkout do site:
 * coalesce(promo_price, price). Igual para Pix, dinheiro e cartão.
 */
export function effectiveSalePrice(
  price: number,
  promoPrice: number | null,
): number {
  return promoPrice != null ? promoPrice : price || 0
}

/** Margem em reais e percentual a partir do preço efetivo e do custo. */
export function computeMargin(salePrice: number, cost: number) {
  const margin = salePrice - cost
  const marginPercent = salePrice > 0 ? (margin / salePrice) * 100 : 0
  return { margin, marginPercent }
}

/**
 * Retorna o conjunto de product_ids mais vendidos nos últimos 30 dias
 * (pedidos pagos/enviados/entregues), limitado ao top N por quantidade.
 */
async function getBestSellerIds(limit = 5): Promise<Set<string>> {
  const supabase = client()
  const since = new Date()
  since.setDate(since.getDate() - 30)

  // Busca os pedidos válidos da janela e seus itens (com product_id).
  const { data, error } = await supabase
    .from('order_items')
    .select('product_id, quantity, orders!inner ( created_at, status )')
    .gte('orders.created_at', since.toISOString())
    .not('product_id', 'is', null)
  if (error || !data) return new Set<string>()

  const validStatuses = new Set(['paid', 'processing', 'shipped', 'delivered'])
  const soldMap = new Map<string, number>()
  for (const it of data as any[]) {
    const status = it.orders?.status
    if (status && !validStatuses.has(status)) continue
    const id = it.product_id as string
    soldMap.set(id, (soldMap.get(id) ?? 0) + (it.quantity ?? 0))
  }
  return new Set(
    Array.from(soldMap.entries())
      .sort((a, b) => b[1] - a[1])
      .slice(0, limit)
      .map(([id]) => id),
  )
}

/** Lista todas as categorias ativas. */
export async function listCategories(): Promise<AdminCategory[]> {
  const supabase = client()
  const { data, error } = await supabase
    .from('categories')
    .select('id, name, slug')
    .eq('is_active', true)
    .order('sort_order', { ascending: true })
  if (error) throw new Error(error.message)
  return data ?? []
}

/** Lista os produtos com imagem principal, tamanhos, custo, margem e indicadores. */
export async function listProducts(): Promise<AdminProductRow[]> {
  const supabase = client()
  const [{ data, error }, bestSellers] = await Promise.all([
    supabase
      .from('products')
      .select(
        `id, name, brand, price, promo_price, stock, status,
         low_stock_threshold,
         categories ( name ),
         product_images ( image_path, sort_order ),
         product_variants ( size, stock ),
         product_costs ( cost_price )`,
      )
      .order('created_at', { ascending: false }),
    getBestSellerIds(5),
  ])
  if (error) throw new Error(error.message)

  return (data ?? []).map((p: any) => {
    const images = (p.product_images ?? [])
      .slice()
      .sort((a: any, b: any) => (a.sort_order ?? 0) - (b.sort_order ?? 0))
    const variants = p.product_variants ?? []
    const sizes = Array.from(
      new Set(
        variants
          .map((v: any) => v.size)
          .filter((s: string | null): s is string => Boolean(s)),
      ),
    ) as string[]
    const variantStock = variants.reduce(
      (sum: number, v: any) => sum + (v.stock ?? 0),
      0,
    )
    const stock = variants.length > 0 ? variantStock : p.stock ?? 0
    const threshold = Number(p.low_stock_threshold) || 0

    const price = Number(p.price) || 0
    const promoPrice = p.promo_price != null ? Number(p.promo_price) : null
    // product_costs é 1:1 (pode vir como objeto ou array dependendo do join).
    const rawCost = Array.isArray(p.product_costs)
      ? p.product_costs[0]?.cost_price
      : p.product_costs?.cost_price
    const cost = rawCost != null ? Number(rawCost) : 0
    const effectivePrice = effectiveSalePrice(price, promoPrice)
    const { margin, marginPercent } = computeMargin(effectivePrice, cost)

    return {
      id: p.id,
      name: p.name,
      image: images[0]?.image_path ?? '/placeholder.svg',
      category: p.categories?.name ?? '—',
      brand: p.brand ?? '—',
      price,
      effectivePrice,
      cost,
      margin,
      marginPercent,
      stock,
      lowStockThreshold: threshold,
      lowStock: stock > 0 && stock <= threshold,
      bestSeller: bestSellers.has(p.id),
      sizes,
      status: (p.status as ProductStatus) ?? 'ativo',
    }
  })
}

/** Busca um produto completo para edição. */
export async function getProduct(id: string): Promise<ProductDetail> {
  const supabase = client()
  const { data, error } = await supabase
    .from('products')
    .select(
      `id, name, description, brand, color, price, promo_price,
       stock, low_stock_threshold, status, sku, barcode, weight_kg, dimensions,
       category_id,
       product_images ( image_path, sort_order ),
       product_variants ( size, stock ),
       product_costs ( cost_price )`,
    )
    .eq('id', id)
    .single()
  if (error) throw new Error(error.message)

  const p: any = data
  const images = (p.product_images ?? [])
    .slice()
    .sort((a: any, b: any) => (a.sort_order ?? 0) - (b.sort_order ?? 0))
  const sizes = Array.from(
    new Set(
      (p.product_variants ?? [])
        .map((v: any) => v.size)
        .filter((s: string | null): s is string => Boolean(s)),
    ),
  ) as string[]
  const sizeStock: Record<string, number> = {}
  for (const v of p.product_variants ?? []) {
    if (!v.size) continue
    sizeStock[v.size] = (sizeStock[v.size] ?? 0) + (Number(v.stock) || 0)
  }

  return {
    id: p.id,
    name: p.name ?? '',
    categoryId: p.category_id ?? '',
    brand: p.brand ?? '',
    description: p.description ?? '',
    color: p.color ?? '',
    sizes,
    sizeStock,
    price: Number(p.price) || 0,
    promoPrice: p.promo_price != null ? Number(p.promo_price) : null,
    costPrice: (() => {
      const raw = Array.isArray(p.product_costs)
        ? p.product_costs[0]?.cost_price
        : p.product_costs?.cost_price
      return raw != null ? Number(raw) : 0
    })(),
    stock: p.stock ?? 0,
    stockBaseline: { stock: p.stock ?? 0, sizeStock: { ...sizeStock } },
    lowStockThreshold: Number(p.low_stock_threshold) || 5,
    status: (p.status as ProductStatus) ?? 'ativo',
    sku: p.sku ?? '',
    barcode: p.barcode ?? '',
    weightKg: p.weight_kg != null ? Number(p.weight_kg) : null,
    dimensions: p.dimensions ?? '',
    photos: images.map((img: any, i: number) => ({
      id: `existing-${i}`,
      url: img.image_path,
      name: `imagem-${i + 1}`,
      originalKb: 0,
      webpKb: 0,
    })),
  }
}

function buildProductRow(values: ProductFormValues) {
  return {
    name: values.name,
    description: values.description || null,
    brand: values.brand || null,
    color: values.color || null,
    category_id: values.categoryId || null,
    price: values.price,
    promo_price: values.promoPrice,
    // Com tamanhos, o estoque geral é só um espelho da soma (nunca é baixado).
    stock:
      values.sizes.length > 0
        ? values.sizes.reduce((s, size) => s + sizeStockOf(values, size), 0)
        : values.stock,
    low_stock_threshold:
      Number.isFinite(values.lowStockThreshold) && values.lowStockThreshold >= 0
        ? Math.round(values.lowStockThreshold)
        : 5,
    status: values.status,
    is_active: values.status !== 'inativo',
    sku: values.sku || null,
    barcode: values.barcode || null,
    weight_kg: values.weightKg,
    dimensions: values.dimensions || null,
  }
}

function sizeStockOf(values: ProductFormValues, size: string): number {
  const n = Number(values.sizeStock?.[size])
  return Number.isFinite(n) && n > 0 ? Math.round(n) : 0
}

/**
 * Sincroniza as variações (uma por tamanho) sem apagar as existentes:
 * atualiza o estoque dos tamanhos mantidos, cria os novos e remove só os
 * tamanhos desmarcados. Assim o vínculo dos pedidos com a variação é mantido.
 *
 * Com `baseline` (edição), o estoque de um tamanho só é gravado se o admin
 * mudou o número, e só se o banco ainda tiver o valor lido ao abrir o produto.
 * Se uma venda baixou o estoque nesse meio-tempo, nada é sobrescrito.
 */
async function replaceVariants(
  productId: string,
  values: ProductFormValues,
  baseline?: StockBaseline,
) {
  const supabase = client()
  const { data: existing, error: readError } = await supabase
    .from('product_variants')
    .select('id, size')
    .eq('product_id', productId)
  if (readError) throw new Error(readError.message)

  const wanted = new Set(values.sizes)
  const bySize = new Map<string, string>()
  const toDelete: string[] = []
  for (const v of (existing ?? []) as { id: string; size: string | null }[]) {
    if (v.size && wanted.has(v.size) && !bySize.has(v.size)) bySize.set(v.size, v.id)
    else toDelete.push(v.id)
  }

  for (const size of values.sizes) {
    const id = bySize.get(size)
    const stock = sizeStockOf(values, size)
    if (!id) {
      const { error } = await supabase
        .from('product_variants')
        .insert({ color: values.color || null, size, stock, product_id: productId })
      if (error) throw new Error(error.message)
      continue
    }

    const before = baseline?.sizeStock[size]
    const stockChanged = before === undefined || before !== stock
    const row: Record<string, unknown> = { color: values.color || null, size }
    if (stockChanged) row.stock = stock

    let query = supabase.from('product_variants').update(row).eq('id', id)
    if (stockChanged && before !== undefined) query = query.eq('stock', before)
    const { data, error } = await query.select('id')
    if (error) throw new Error(error.message)
    if (!data || data.length === 0) throw new Error(STOCK_CONFLICT_MESSAGE)
  }

  if (toDelete.length > 0) {
    const { error } = await supabase.from('product_variants').delete().in('id', toDelete)
    if (error) throw new Error(error.message)
  }
}

/** Grava as imagens do produto (substitui as anteriores). */
async function replaceImages(productId: string, urls: string[]) {
  const supabase = client()
  await supabase.from('product_images').delete().eq('product_id', productId)
  if (urls.length === 0) return
  const rows = urls.map((url, i) => ({
    product_id: productId,
    image_path: url,
    sort_order: i,
  }))
  const { error } = await supabase.from('product_images').insert(rows)
  if (error) throw new Error(error.message)
}

/**
 * Grava o preço de custo do produto na tabela admin-only product_costs.
 * O upsert garante 1 linha por produto; a leitura é bloqueada para não-admins
 * pela RLS, então o custo nunca é exposto na loja pública.
 */
async function saveCost(productId: string, costPrice: number) {
  const supabase = client()
  const value =
    Number.isFinite(costPrice) && costPrice > 0 ? Number(costPrice) : 0
  const { error } = await supabase
    .from('product_costs')
    .upsert(
      { product_id: productId, cost_price: value, updated_at: new Date().toISOString() },
      { onConflict: 'product_id' },
    )
  if (error) throw new Error(`Falha ao salvar o custo: ${error.message}`)
}

/** Cria um novo produto com imagens e variações. */
export async function createProduct(
  values: ProductFormValues,
  photos: UploadedPhoto[],
): Promise<string> {
  const supabase = client()
  const { data, error } = await supabase
    .from('products')
    .insert({ ...buildProductRow(values), slug: slugify(values.name) })
    .select('id')
    .single()
  if (error) throw new Error(error.message)
  const id = data.id as string

  const urls = await uploadPhotos(id, photos)
  await replaceImages(id, urls)
  await replaceVariants(id, values)
  await saveCost(id, values.costPrice)
  return id
}

/** Atualiza um produto existente. */
export async function updateProduct(
  id: string,
  values: ProductFormValues,
  photos: UploadedPhoto[],
  baseline?: StockBaseline,
): Promise<void> {
  const supabase = client()

  // Variações primeiro: um conflito de estoque interrompe antes de mexer no resto.
  await replaceVariants(id, values, baseline)

  const row: Record<string, unknown> = buildProductRow(values)
  const hasSizes = values.sizes.length > 0
  const stockChanged = !baseline || baseline.stock !== row.stock
  if (!hasSizes && !stockChanged) delete row.stock

  let query = supabase.from('products').update(row).eq('id', id)
  if (!hasSizes && stockChanged && baseline) query = query.eq('stock', baseline.stock)
  const { data, error } = await query.select('id')
  if (error) throw new Error(error.message)
  if (!data || data.length === 0) throw new Error(STOCK_CONFLICT_MESSAGE)

  const urls = await uploadPhotos(id, photos)
  await replaceImages(id, urls)
  await saveCost(id, values.costPrice)
}

/** Remove um produto (imagens e variações são removidas em cascata). */
export async function deleteProduct(id: string): Promise<void> {
  const supabase = client()
  const { error } = await supabase.from('products').delete().eq('id', id)
  if (error) throw new Error(error.message)
}

/** Duplica um produto existente (sem reaproveitar SKU). */
export async function duplicateProduct(id: string): Promise<void> {
  const detail = await getProduct(id)
  await createProduct(
    {
      ...detail,
      name: `${detail.name} (cópia)`,
      sku: '',
      barcode: '',
    },
    detail.photos,
  )
}

export type DashboardData = {
  ordersToday: number
  salesToday: number
  monthRevenue: number
  averageTicket: number
  totalProducts: number
  activeProducts: number
  lowStock: number
  customers: number
  pendingOrders: number
  shippedOrders: number
  canceledOrders: number
  recentOrders: {
    id: string
    customer: string
    city: string
    total: number
    status: string
  }[]
  topProducts: { name: string; sold: number }[]
}

/** Reúne todas as métricas reais do painel. */
export async function getDashboardData(): Promise<DashboardData> {
  const supabase = client()
  const startOfToday = new Date()
  startOfToday.setHours(0, 0, 0, 0)
  const startOfMonth = new Date()
  startOfMonth.setDate(1)
  startOfMonth.setHours(0, 0, 0, 0)

  const [
    productsCountRes,
    activeCountRes,
    customersCountRes,
    pendingRes,
    shippedRes,
    canceledRes,
    todayOrdersRes,
    monthOrdersRes,
    recentOrdersRes,
    variantsRes,
    orderItemsRes,
  ] = await Promise.all([
    supabase.from('products').select('*', { count: 'exact', head: true }),
    supabase
      .from('products')
      .select('*', { count: 'exact', head: true })
      .eq('status', 'ativo'),
    supabase.from('profiles').select('*', { count: 'exact', head: true }),
    supabase
      .from('orders')
      .select('*', { count: 'exact', head: true })
      .eq('status', 'pending'),
    supabase
      .from('orders')
      .select('*', { count: 'exact', head: true })
      .eq('status', 'shipped'),
    supabase
      .from('orders')
      .select('*', { count: 'exact', head: true })
      .eq('status', 'canceled'),
    supabase
      .from('orders')
      .select('total')
      .gte('created_at', startOfToday.toISOString()),
    supabase
      .from('orders')
      .select('total')
      .gte('created_at', startOfMonth.toISOString()),
    supabase
      .from('orders')
      .select('order_number, customer_name, shipping_address, total, status')
      .order('created_at', { ascending: false })
      .limit(5),
    supabase
      .from('products')
      .select('stock, low_stock_threshold, product_variants ( stock )'),
    supabase.from('order_items').select('product_name, quantity'),
  ])

  const sum = (rows: { total: number | null }[] | null) =>
    (rows ?? []).reduce((acc, r) => acc + (Number(r.total) || 0), 0)

  const salesToday = sum(todayOrdersRes.data as any)
  const monthRows = (monthOrdersRes.data ?? []) as any[]
  const monthRevenue = sum(monthRows)
  const averageTicket = monthRows.length ? monthRevenue / monthRows.length : 0

  // Estoque baixo calculado pelas variações (ou estoque do produto sem variação).
  let lowStock = 0
  for (const p of (variantsRes.data ?? []) as any[]) {
    const variants = p.product_variants ?? []
    const total =
      variants.length > 0
        ? variants.reduce((s: number, v: any) => s + (v.stock ?? 0), 0)
        : p.stock ?? 0
    const threshold = Number(p.low_stock_threshold) || 5
    if (total > 0 && total <= threshold) lowStock++
  }

  // Mais vendidos a partir dos itens de pedidos reais.
  const soldMap = new Map<string, number>()
  for (const it of (orderItemsRes.data ?? []) as any[]) {
    soldMap.set(
      it.product_name,
      (soldMap.get(it.product_name) ?? 0) + (it.quantity ?? 0),
    )
  }
  const topProducts = Array.from(soldMap.entries())
    .map(([name, sold]) => ({ name, sold }))
    .sort((a, b) => b.sold - a.sold)
    .slice(0, 5)

  const recentOrders = ((recentOrdersRes.data ?? []) as any[]).map((o) => ({
    id: o.order_number,
    customer: o.customer_name ?? 'Cliente',
    city: o.shipping_address?.city ?? '—',
    total: Number(o.total) || 0,
    status: o.status,
  }))

  return {
    ordersToday: (todayOrdersRes.data ?? []).length,
    salesToday,
    monthRevenue,
    averageTicket,
    totalProducts: productsCountRes.count ?? 0,
    activeProducts: activeCountRes.count ?? 0,
    lowStock,
    customers: customersCountRes.count ?? 0,
    pendingOrders: pendingRes.count ?? 0,
    shippedOrders: shippedRes.count ?? 0,
    canceledOrders: canceledRes.count ?? 0,
    recentOrders,
    topProducts,
  }
}
