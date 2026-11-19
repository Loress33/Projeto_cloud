#!/usr/bin/env python3
"""Gera o PDF de um documento Markdown de docs/ (ex.: o relatório final).

Requisitos: pip install markdown weasyprint (o WeasyPrint usa as bibliotecas
Pango do sistema). Os diagramas são SVGs em docs/img, gerados com Graphviz:
    dot -Tsvg docs/img/arquitetura.dot -o docs/img/arquitetura.svg

Marcações aceitas no Markdown (invisíveis no GitHub):
    <!-- nova-pagina -->        quebra de página antes do que vem a seguir
    <div class="capa">          primeira página
    <div class="destaque">      quadro em destaque

uso: python docs/gerar_pdf.py docs/Relatorio_Final.md   -> docs/Relatorio_Final.pdf
"""

import sys
from pathlib import Path

import markdown
from weasyprint import HTML

AZUL = "#17325c"
AZUL_MEDIO = "#2f5d9b"
CINZA_LINHA = "#d5dce8"

CSS = f"""
@page {{
  size: A4; margin: 20mm 17mm 18mm 17mm;
  @top-left {{ content: "Pokémart TCG · Relatório final"; font-family: "DejaVu Sans", sans-serif; font-size: 7.5pt; color: #8a94a6; }}
  @top-right {{ content: "Computação em Nuvem"; font-family: "DejaVu Sans", sans-serif; font-size: 7.5pt; color: #8a94a6; }}
  @bottom-right {{ content: counter(page) " / " counter(pages); font-family: "DejaVu Sans", sans-serif; font-size: 7.5pt; color: #8a94a6; }}
}}
@page capa {{ margin: 0; @top-left {{ content: none; }} @top-right {{ content: none; }} @bottom-right {{ content: none; }} }}

body {{ font-family: "DejaVu Sans", sans-serif; font-size: 9.4pt; line-height: 1.5; color: #1f2633; }}
p, li {{ orphans: 3; widows: 3; text-align: justify; hyphens: auto; }}

/* capa */
.capa {{ page: capa; page-break-after: always; height: 297mm; box-sizing: border-box;
         padding: 70mm 22mm 0 22mm; background: linear-gradient(180deg, {AZUL} 0, {AZUL} 118mm, #ffffff 118mm); }}
.capa .disciplina {{ color: #b9c8e3; font-size: 10pt; letter-spacing: 0.08em; text-transform: uppercase; margin: 0 0 6mm; }}
.capa h1 {{ color: #ffffff; font-size: 27pt; line-height: 1.2; margin: 0 0 4mm; border: none; }}
.capa .subtitulo {{ color: #dfe7f5; font-size: 14pt; margin: 0 0 30mm; }}
.capa table {{ font-size: 9.5pt; width: 100%; border: none; margin-top: 8mm; }}
.capa thead {{ display: none; }}
.capa td {{ border: none; border-bottom: 1px solid {CINZA_LINHA}; padding: 3mm 2mm; background: none !important; }}
.capa td:first-child {{ color: #6b778c; width: 32mm; }}

/* sumário */
.sumario {{ page-break-after: always; }}
.titulo-sumario {{ font-size: 16pt; color: {AZUL}; font-weight: bold; margin: 0 0 6mm; }}
.toc ul {{ list-style: none; padding-left: 0; margin: 0; }}
.toc > ul > li {{ margin: 2.2mm 0; font-weight: bold; }}
.toc ul ul {{ padding-left: 7mm; font-weight: normal; }}
.toc ul ul li {{ margin: 1mm 0; }}
.toc a {{ color: #1f2633; text-decoration: none; }}
.toc a::after {{ content: leader(".") target-counter(attr(href), page); color: #8a94a6; font-weight: normal; }}

/* títulos */
h2 {{ font-size: 14.5pt; color: {AZUL}; margin: 9mm 0 3mm; padding: 1.5mm 0 1.5mm 3.5mm;
      border-left: 4px solid {AZUL_MEDIO}; background: #f2f5fa; page-break-after: avoid; }}
h3 {{ font-size: 11pt; color: {AZUL_MEDIO}; margin: 6mm 0 2mm; page-break-after: avoid; }}
.quebra {{ page-break-before: always; }}
.quebra + h2 {{ margin-top: 0; }}

/* tabelas */
table {{ border-collapse: collapse; width: 100%; margin: 3mm 0 5mm; font-size: 8.2pt; }}
tr {{ page-break-inside: avoid; }}
thead {{ display: table-header-group; }}
th {{ background: {AZUL}; color: #ffffff; text-align: left; font-weight: bold; }}
th, td {{ border: 1px solid {CINZA_LINHA}; padding: 1.6mm 2.2mm; vertical-align: top; text-align: left; }}
tbody tr:nth-child(even) td {{ background: #f6f8fb; }}

/* quadro de destaque */
.destaque {{ margin: 4mm 0 5mm; padding: 1mm 4mm; background: #eef3fb; border: 1px solid #c9d7ee; border-radius: 2mm; }}
.destaque table {{ font-size: 8.8pt; margin: 2mm 0; }}
.destaque th {{ background: none; color: {AZUL}; border: none; border-bottom: 1.5px solid {AZUL_MEDIO}; }}
.destaque td {{ border: none; border-bottom: 1px solid #d3deef; background: none !important; }}
.destaque td:last-child {{ font-weight: bold; color: {AZUL}; }}

/* código e imagens */
code {{ font-family: "DejaVu Sans Mono", monospace; font-size: 7.8pt; background: #eef1f6; padding: 0 1.2mm; border-radius: 1mm; }}
pre {{ background: #1f2633; color: #e8ecf3; padding: 3.5mm; font-size: 7.6pt; border-radius: 1.5mm;
       white-space: pre-wrap; page-break-inside: avoid; }}
pre code {{ background: none; color: inherit; padding: 0; }}
img {{ max-width: 100%; display: block; margin: 3mm auto 4mm; }}
"""


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    source = Path(sys.argv[1]).resolve()
    body = markdown.markdown(
        source.read_text(encoding="utf-8"),
        extensions=["tables", "fenced_code", "sane_lists", "md_in_html", "toc"],
        extension_configs={"toc": {"toc_depth": "2-3"}},
    )
    body = body.replace("<!-- nova-pagina -->", '<div class="quebra"></div>')
    html = f'<html lang="pt-BR"><head><meta charset="utf-8"><style>{CSS}</style></head><body>{body}</body></html>'
    target = source.with_suffix(".pdf")
    HTML(string=html, base_url=str(source.parent)).write_pdf(target)
    print(f"gerado: {target}")


if __name__ == "__main__":
    main()
