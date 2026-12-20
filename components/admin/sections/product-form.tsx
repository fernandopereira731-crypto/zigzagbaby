'use client'

import { useEffect, useMemo, useState } from 'react'
import { ArrowLeft, Check, ImageIcon, Loader2, AlertCircle } from 'lucide-react'
import { brands, allSizes, type ProductStatus } from '../admin-data'
import {
  Panel,
  Field,
  TextInput,
  MoneyInput,
  Select,
  PrimaryButton,
  GhostButton,
} from '../ui'
import { PhotoUploader, type UploadedPhoto } from './photo-uploader'
import {
  createProduct,
  updateProduct,
  getProduct,
  listCategories,
  effectiveSalePrice,
  computeMargin,
  type AdminCategory,
  type ProductFormValues,
  type StockBaseline,
} from '../products-service'
import { formatBRL } from '@/lib/format'

const emptyValues: ProductFormValues = {
  name: '',
  categoryId: '',
  brand: '',
  description: '',
  color: '',
  sizes: [],
  sizeStock: {},
  price: 0,
  promoPrice: null,
  costPrice: 0,
  stock: 0,
  lowStockThreshold: 5,
  status: 'ativo',
  sku: '',
  barcode: '',
  weightKg: null,
  dimensions: '',
}

function toNumber(value: string): number {
  if (!value) return 0
  // Aceita formato brasileiro: "1.234,56" (ponto=milhar, vírgula=decimal)
  let s = value.trim().replace(/[^\d.,-]/g, '')
  if (s.includes('.') && s.includes(',')) {
    s = s.replace(/\./g, '').replace(',', '.')
  } else if (s.includes(',')) {
    s = s.replace(',', '.')
  }
  const n = Number(s)
  return Number.isFinite(n) ? n : 0
}

export function ProductForm({
  onBack,
  editingId,
}: {
  onBack: (saved?: boolean) => void
  editingId?: string | null
}) {
  const isEditing = Boolean(editingId)
  const [values, setValues] = useState<ProductFormValues>(emptyValues)
  const [photos, setPhotos] = useState<UploadedPhoto[]>([])
  const [initialPhotos, setInitialPhotos] = useState<UploadedPhoto[]>([])
  const [stockBaseline, setStockBaseline] = useState<StockBaseline | null>(null)
  const [categories, setCategories] = useState<AdminCategory[]>([])
  const [loading, setLoading] = useState(true)
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let active = true
    async function load() {
      setLoading(true)
      setError(null)
      try {
        const cats = await listCategories()
        if (!active) return
        setCategories(cats)
        if (editingId) {
          const detail = await getProduct(editingId)
          if (!active) return
          const {
            id: _id,
            photos: loadedPhotos,
            stockBaseline: loadedBaseline,
            ...formValues
          } = detail
          setValues(formValues)
          setStockBaseline(loadedBaseline)
          setInitialPhotos(loadedPhotos)
          setPhotos(loadedPhotos)
        }
      } catch (err) {
        if (active) {
          setError(
            err instanceof Error ? err.message : 'Erro ao carregar dados.',
          )
        }
      } finally {
        if (active) setLoading(false)
      }
    }
    load()
    return () => {
      active = false
    }
  }, [editingId])

  const set = <K extends keyof ProductFormValues>(
    key: K,
    value: ProductFormValues[K],
  ) => setValues((prev) => ({ ...prev, [key]: value }))

  const sizeOptions = useMemo(
    () => [...allSizes, ...values.sizes.filter((s) => !allSizes.includes(s))],
    [values.sizes],
  )

  function toggleSize(size: string) {
    const removing = values.sizes.includes(size)
    const stockLeft = values.sizeStock[size] || 0
    if (
      removing &&
      stockLeft > 0 &&
      !window.confirm(
        `O tamanho ${size} ainda tem ${stockLeft} unidade(s) em estoque. Ao salvar, essa variação será removida. Deseja continuar?`,
      )
    ) {
      return
    }
    setValues((prev) => ({
      ...prev,
      sizes: prev.sizes.includes(size)
        ? prev.sizes.filter((s) => s !== size)
        : [...prev.sizes, size],
    }))
  }

  const canSave = useMemo(
    () => values.name.trim().length > 0 && values.price > 0 && !saving,
    [values.name, values.price, saving],
  )

  // Margem calculada a partir do preço efetivo (promocional ou cheio) e do custo.
  const marginInfo = useMemo(() => {
    const salePrice = effectiveSalePrice(values.price, values.promoPrice)
    const { margin, marginPercent } = computeMargin(
      salePrice,
      values.costPrice || 0,
    )
    return { salePrice, margin, marginPercent }
  }, [values.price, values.promoPrice, values.costPrice])

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault()
    if (!canSave) {
      setError('Informe ao menos o nome e um preço válido.')
      return
    }
    setSaving(true)
    setError(null)
    try {
      if (isEditing && editingId) {
        await updateProduct(editingId, values, photos, stockBaseline ?? undefined)
      } else {
        await createProduct(values, photos)
      }
      onBack(true)
    } catch (err) {
      setError(
        err instanceof Error
          ? err.message
          : 'Não foi possível salvar o produto.',
      )
      setSaving(false)
    }
  }

  if (loading) {
    return (
      <div className="flex flex-col items-center justify-center gap-3 py-24 text-muted-foreground">
        <Loader2 className="h-8 w-8 animate-spin text-primary" />
        <p className="text-sm font-medium">Carregando...</p>
      </div>
    )
  }

  return (
    <form onSubmit={handleSubmit} className="space-y-6">
      <div className="flex items-center gap-3">
        <button
          type="button"
          onClick={() => onBack()}
          aria-label="Voltar"
          className="flex h-10 w-10 items-center justify-center rounded-full border border-border text-foreground hover:bg-muted"
        >
          <ArrowLeft className="h-5 w-5" />
        </button>
        <div>
          <h2 className="font-serif text-xl font-semibold text-foreground">
            {isEditing ? 'Editar produto' : 'Novo produto'}
          </h2>
          <p className="text-sm text-muted-foreground">
            Preencha as informações e adicione as fotos.
          </p>
        </div>
      </div>

      {error && (
        <div className="flex items-start gap-2 rounded-xl border border-secondary bg-secondary/40 px-4 py-3 text-sm text-secondary-foreground">
          <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" />
          <span>{error}</span>
        </div>
      )}

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-3">
        <div className="space-y-6 lg:col-span-2">
          {/* Photos - priority */}
          <Panel className="p-5">
            <div className="mb-4 flex items-center gap-2">
              <ImageIcon className="h-5 w-5 text-primary" />
              <h3 className="font-serif text-lg font-semibold text-foreground">
                Fotos do produto
              </h3>
            </div>
            <PhotoUploader initial={initialPhotos} onChange={setPhotos} />
          </Panel>

          {/* Basic info */}
          <Panel className="space-y-4 p-5">
            <h3 className="font-serif text-lg font-semibold text-foreground">
              Informações básicas
            </h3>
            <Field label="Nome do produto">
              <TextInput
                placeholder="Ex.: Vestido Floral Primavera"
                value={values.name}
                onChange={(e) => set('name', e.target.value)}
              />
            </Field>
            <div className="grid gap-4 sm:grid-cols-2">
              <Field label="Categoria">
                <Select
                  value={values.categoryId}
                  onChange={(e) => set('categoryId', e.target.value)}
                  className="w-full"
                >
                  <option value="" disabled>
                    Selecione
                  </option>
                  {categories.map((c) => (
                    <option key={c.id} value={c.id}>
                      {c.name}
                    </option>
                  ))}
                </Select>
              </Field>
              <Field label="Marca">
                <Select
                  value={values.brand}
                  onChange={(e) => set('brand', e.target.value)}
                  className="w-full"
                >
                  <option value="" disabled>
                    Selecione
                  </option>
                  {brands.map((b) => (
                    <option key={b} value={b}>
                      {b}
                    </option>
                  ))}
                </Select>
              </Field>
            </div>
            <Field label="Descrição">
              <textarea
                rows={4}
                placeholder="Descreva o material, o caimento e os detalhes especiais da peça."
                value={values.description}
                onChange={(e) => set('description', e.target.value)}
                className="w-full rounded-xl border border-input bg-background px-3 py-2.5 text-sm text-foreground outline-none transition-colors placeholder:text-muted-foreground focus:border-primary focus:ring-2 focus:ring-primary/20"
              />
            </Field>
          </Panel>

          {/* Variations */}
          <Panel className="space-y-4 p-5">
            <h3 className="font-serif text-lg font-semibold text-foreground">
              Cor e tamanhos
            </h3>
            <Field label="Cor">
              <TextInput
                placeholder="Ex.: Rosa, Azul, Bege"
                value={values.color}
                onChange={(e) => set('color', e.target.value)}
              />
            </Field>
            <Field
              label="Tamanhos disponíveis"
              hint="Com tamanhos marcados, o estoque é informado por tamanho."
            >
              <div className="flex flex-wrap gap-2">
                {sizeOptions.map((size) => (
                  <label
                    key={size}
                    className="flex cursor-pointer items-center gap-2 rounded-full border border-input px-3 py-1.5 text-sm font-medium text-foreground transition-colors has-[:checked]:border-primary has-[:checked]:bg-primary/10 has-[:checked]:text-primary"
                  >
                    <input
                      type="checkbox"
                      className="h-4 w-4 accent-primary"
                      checked={values.sizes.includes(size)}
                      onChange={() => toggleSize(size)}
                    />
                    {size}
                  </label>
                ))}
              </div>
            </Field>
          </Panel>
        </div>

        {/* Sidebar */}
        <div className="space-y-6">
          <Panel className="space-y-4 p-5">
            <h3 className="font-serif text-lg font-semibold text-foreground">
              Preços
            </h3>
            <Field label="Preço (R$)">
              <MoneyInput
                placeholder="129,90"
                value={values.price}
                onValueChange={(n) => set('price', n ?? 0)}
              />
            </Field>
            <Field label="Preço promocional (R$)">
              <MoneyInput
                allowNull
                placeholder="Opcional"
                value={values.promoPrice}
                onValueChange={(n) => set('promoPrice', n)}
              />
            </Field>
            <Field
              label="Preço de custo (R$)"
              hint="Valor pago pela peça. Uso interno — nunca aparece na loja."
            >
              <MoneyInput
                placeholder="0,00"
                value={values.costPrice}
                onValueChange={(n) => set('costPrice', n ?? 0)}
              />
            </Field>

            {/* Resumo de margem calculado em tempo real */}
            <div className="rounded-xl border border-input bg-muted/40 p-3">
              <div className="flex items-center justify-between text-sm">
                <span className="text-muted-foreground">Margem de lucro</span>
                <span
                  className={`font-bold ${
                    marginInfo.margin >= 0 ? 'text-emerald-600' : 'text-destructive'
                  }`}
                >
                  {formatBRL(marginInfo.margin)}
                </span>
              </div>
              <div className="mt-1 flex items-center justify-between text-xs">
                <span className="text-muted-foreground">
                  Sobre {formatBRL(marginInfo.salePrice)}
                </span>
                <span
                  className={`font-semibold ${
                    marginInfo.margin >= 0 ? 'text-emerald-600' : 'text-destructive'
                  }`}
                >
                  {marginInfo.marginPercent.toFixed(1)}%
                </span>
              </div>
            </div>
          </Panel>

          <Panel className="space-y-4 p-5">
            <h3 className="font-serif text-lg font-semibold text-foreground">
              Estoque e status
            </h3>
            {values.sizes.length > 0 ? (
              <fieldset className="flex flex-col gap-2">
                <legend className="mb-1 text-sm font-medium text-foreground">
                  Estoque por tamanho
                </legend>
                {sizeOptions
                  .filter((size) => values.sizes.includes(size))
                  .map((size) => (
                    <label key={size} className="flex items-center justify-between gap-3 text-sm">
                      <span className="font-medium text-foreground">{size}</span>
                      <TextInput
                        type="number"
                        min={0}
                        placeholder="0"
                        className="w-24"
                        aria-label={`Estoque do tamanho ${size}`}
                        value={values.sizeStock[size] || ''}
                        onChange={(e) =>
                          setValues((prev) => ({
                            ...prev,
                            sizeStock: {
                              ...prev.sizeStock,
                              [size]: Math.max(0, Math.round(toNumber(e.target.value))),
                            },
                          }))
                        }
                      />
                    </label>
                  ))}
                <p className="text-xs text-muted-foreground">
                  Total:{' '}
                  {values.sizes.reduce((s, size) => s + (values.sizeStock[size] || 0), 0)} unidades
                </p>
              </fieldset>
            ) : (
              <Field label="Estoque">
                <TextInput
                  type="number"
                  placeholder="0"
                  value={values.stock || ''}
                  onChange={(e) => set('stock', Math.max(0, Math.round(toNumber(e.target.value))))}
                />
              </Field>
            )}
            <Field
              label="Alerta de estoque baixo"
              hint="Avisa quando o estoque ficar igual ou abaixo deste número."
            >
              <TextInput
                type="number"
                min={0}
                placeholder="5"
                value={values.lowStockThreshold || ''}
                onChange={(e) =>
                  set(
                    'lowStockThreshold',
                    Math.max(0, Math.round(toNumber(e.target.value))),
                  )
                }
              />
            </Field>
            <Field label="Status">
              <Select
                value={values.status}
                onChange={(e) => set('status', e.target.value as ProductStatus)}
                className="w-full"
              >
                <option value="ativo">Ativo</option>
                <option value="inativo">Inativo</option>
                <option value="esgotado">Esgotado</option>
              </Select>
            </Field>
          </Panel>

          <Panel className="space-y-4 p-5">
            <h3 className="font-serif text-lg font-semibold text-foreground">
              Identificação e envio
            </h3>
            <div className="grid gap-4 sm:grid-cols-2">
              <Field label="SKU">
                <TextInput
                  placeholder="ZZB-0001"
                  value={values.sku}
                  onChange={(e) => set('sku', e.target.value)}
                />
              </Field>
              <Field label="Cód. de barras">
                <TextInput
                  placeholder="789..."
                  value={values.barcode}
                  onChange={(e) => set('barcode', e.target.value)}
                />
              </Field>
            </div>
            <Field label="Peso (kg)">
              <MoneyInput
                allowNull
                currency={false}
                placeholder="0,30"
                value={values.weightKg}
                onValueChange={(n) => set('weightKg', n)}
              />
            </Field>
            <Field label="Dimensões (cm)" hint="Largura x Altura x Comprimento">
              <TextInput
                placeholder="20 x 5 x 25"
                value={values.dimensions}
                onChange={(e) => set('dimensions', e.target.value)}
              />
            </Field>
          </Panel>
        </div>
      </div>

      {/* Actions */}
      <div className="sticky bottom-20 z-10 flex flex-col gap-3 rounded-2xl border border-border bg-background/95 p-4 shadow-lg backdrop-blur sm:flex-row sm:justify-end lg:bottom-4">
        <GhostButton type="button" onClick={() => onBack()} disabled={saving}>
          Cancelar
        </GhostButton>
        <PrimaryButton type="submit" disabled={!canSave}>
          {saving ? (
            <>
              <Loader2 className="h-4 w-4 animate-spin" />
              Salvando...
            </>
          ) : (
            <>
              <Check className="h-4 w-4" />
              Salvar produto
            </>
          )}
        </PrimaryButton>
      </div>
    </form>
  )
}
