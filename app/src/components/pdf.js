// Gera um PDF (tamanho carta) de um elemento da tela — funciona no celular,
// onde o "Imprimir" do app instalado não abre. As páginas quebram entre blocos
// (seções, cláusulas, linhas) para não cortar texto no meio.
const PAGE_W = 612, PAGE_H = 792, MARGIN = 30 // pontos (1/72 pol)
const WIDTH = 816 // largura da folha em px de tela (8.5 pol)

export async function elementToPdf(el, { breakSelector = 'section, li, p, h1, h3, header, .ct-sched > div, .ct-row, .ct-line' } = {}) {
  const [{ default: html2canvas }, { jsPDF }] = await Promise.all([import('html2canvas-pro'), import('jspdf')])
  if (document.fonts?.ready) await document.fonts.ready
  let breaks = []
  const canvas = await html2canvas(el, {
    scale: 2, backgroundColor: '#ffffff', windowWidth: 1100, useCORS: true, logging: false,
    onclone: (_doc, clone) => {
      Object.assign(clone.style, { width: `${WIDTH}px`, maxWidth: `${WIDTH}px`, border: '0', borderRadius: '0', padding: '36px 40px', margin: '0' })
      const top = clone.getBoundingClientRect().top
      breaks = [...clone.querySelectorAll(breakSelector)].map((n) => Math.round(n.getBoundingClientRect().bottom - top) + 2)
    },
  })
  const k = canvas.width / WIDTH // px do canvas por px de tela
  const ptPerPx = (PAGE_W - MARGIN * 2) / WIDTH
  const pageH = Math.floor((PAGE_H - MARGIN * 2) / ptPerPx) // altura útil em px de tela
  const total = canvas.height / k
  breaks = [...new Set(breaks)].sort((a, b) => a - b)

  const pdf = new jsPDF({ unit: 'pt', format: 'letter' })
  let start = 0, first = true
  while (start < total - 1) {
    let end = Math.min(total, start + pageH)
    if (end < total) {
      const fit = breaks.filter((b) => b > start + pageH * 0.5 && b <= end)
      if (fit.length) end = fit[fit.length - 1]
    }
    const h = Math.round((end - start) * k)
    const part = document.createElement('canvas')
    part.width = canvas.width; part.height = h
    const ctx = part.getContext('2d')
    ctx.fillStyle = '#fff'; ctx.fillRect(0, 0, part.width, h)
    ctx.drawImage(canvas, 0, Math.round(start * k), canvas.width, h, 0, 0, canvas.width, h)
    if (!first) pdf.addPage()
    pdf.addImage(part.toDataURL('image/jpeg', 0.92), 'JPEG', MARGIN, MARGIN, PAGE_W - MARGIN * 2, (end - start) * ptPerPx)
    first = false
    start = end
  }
  return pdf.output('blob')
}

// Abre o "Compartilhar" do celular (WhatsApp, e-mail, Arquivos, Imprimir...);
// no computador, baixa o arquivo.
export async function shareOrDownload(blob, fileName) {
  const file = new File([blob], fileName, { type: 'application/pdf' })
  if (navigator.canShare?.({ files: [file] })) {
    try { await navigator.share({ files: [file], title: fileName }); return 'shared' } catch (e) { if (e?.name === 'AbortError') return 'cancelled' }
  }
  downloadBlob(blob, fileName)
  return 'downloaded'
}

export function downloadBlob(blob, fileName) {
  const url = URL.createObjectURL(blob)
  const a = document.createElement('a')
  a.href = url; a.download = fileName
  document.body.appendChild(a); a.click(); a.remove()
  setTimeout(() => URL.revokeObjectURL(url), 60000)
}
