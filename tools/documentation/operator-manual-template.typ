// OSCAR Administrator and Operator Manual — Typst template for Pandoc 3.6+ / Typst 0.13+
// Supports all 11 OSCAR locales (LTR: en, es, fr, el, pt, ru, zh, hi, bn; RTL: ar, ur),
// US Letter, 0.72in margins, 10pt Noto script font fallback chain, OSCAR brand palette,
// depth-3 numbering, running header with current non-uppercase H1, repeating multi-page
// table headers, LTR-isolated code/CSV blocks, and non-floating figures clamped to
// <=100% width and <=70% height without upscaling small PNGs.

#let oscar-blue = rgb("#155EA8")
#let oscar-dark = rgb("#263238")
#let oscar-light = rgb("#EAF2F8")
#let oscar-border = rgb("#CFD8DC")
#let oscar-code-bg = rgb("#F6F8FA")

#let is-rtl = "$if(dir)$$dir$$else$ltr$endif$" == "rtl"
#let text-dir = if is-rtl { rtl } else { ltr }

#let page-width = 8.5in
#let page-height = 11in
#let margin-x = 0.72in
#let margin-top = 0.80in
#let margin-bottom = 0.78in
#let max-figure-height = 0.70 * (page-height - margin-top - margin-bottom)

#let horizontalRule = line(length: 100%, stroke: 0.5pt + oscar-border)
#let divider = if "divider" in std { divider } else { horizontalRule }

#set document(
$if(title)$
  title: [$title$],
$endif$
  author: ("Oak Ridge National Laboratory — OSCAR",),
)

#set page(
  paper: "us-letter",
  margin: (
    left: margin-x,
    right: margin-x,
    top: margin-top,
    bottom: margin-bottom,
  ),
  header-ascent: 28%,
  footer-descent: 30%,
  header: context {
    if counter(page).get().first() > 1 {
      let before = query(selector(heading.where(level: 1)).before(here()))
      let current-section = if before.len() > 0 {
        let h = before.last()
        let num = counter(heading).at(h.location())
        if num.len() > 0 {
          [#num.first(). #h.body]
        } else {
          h.body
        }
      } else {
        []
      }
      set text(size: 8.5pt, fill: oscar-dark, hyphenate: false)
      block(width: 100%)[
        #grid(
          columns: (auto, 1fr),
          align: (start + bottom, end + bottom),
          gutter: 1em,
          [*OSCAR*],
          current-section,
        )
        #v(if is-rtl { -3pt } else { -6pt })
        #line(length: 100%, stroke: 0.4pt + oscar-dark.lighten(30%))
      ]
    }
  },
  footer: context {
    set align(center)
    set text(size: 8.5pt, fill: oscar-dark)
    counter(page).display("1")
  },
)

#set text(
  font: (
    "$if(mainfont)$$mainfont$$else$Noto Sans$endif$",
    "Noto Sans",
    "Noto Sans CJK SC",
    "Noto Sans Devanagari",
    "Noto Sans Bengali",
    "Noto Naskh Arabic",
  ),
  size: $if(fontsize)$$fontsize$$else$10pt$endif$,
  fill: oscar-dark,
$if(lang)$
  lang: "$lang$",
$endif$
  dir: text-dir,
  hyphenate: not is-rtl,
)

#set par(
  justify: false,
  leading: if is-rtl { 0.78em } else { 0.62em },
  spacing: 0.85em,
  first-line-indent: 0pt,
)

#set terms(hanging-indent: 1.5em)

// Depth-3 section numbering (1, 1.1, 1.1.1); deeper headings stay unnumbered.
#set heading(
  numbering: (..nums) => {
    let arr = nums.pos()
    if arr.len() <= 3 {
      numbering("1.1.1", ..arr)
    }
  },
)

#show heading.where(level: 1): it => {
  set text(size: 14.5pt, weight: "bold", fill: oscar-blue, hyphenate: false)
  block(above: 1.4em, below: 0.65em, sticky: true)[
    #it
    #v(if is-rtl { -2pt } else { -4pt })
    #line(length: 100%, stroke: 0.6pt + oscar-blue.lighten(45%))
  ]
}

#show heading.where(level: 2): it => {
  set text(size: 12pt, weight: "bold", fill: oscar-dark, hyphenate: false)
  block(above: 1.15em, below: 0.5em, sticky: true, it)
}

#show heading.where(level: 3): it => {
  set text(size: 10.5pt, weight: "bold", fill: oscar-dark, hyphenate: false)
  block(above: 0.95em, below: 0.4em, sticky: true, it)
}

#show heading.where(level: 4): it => {
  set text(size: 10pt, weight: "semibold", fill: oscar-dark, hyphenate: false)
  block(above: 0.8em, below: 0.35em, sticky: true, it)
}

#show link: set text(fill: oscar-blue)

#show raw: set text(
  font: (
    "$if(monofont)$$monofont$$else$Noto Sans Mono$endif$",
    "$if(mainfont)$$mainfont$$else$Noto Sans$endif$",
    "Noto Sans",
    "Noto Sans CJK SC",
    "Noto Sans Devanagari",
    "Noto Sans Bengali",
    "Noto Naskh Arabic",
  ),
  dir: ltr,
)

#show raw.where(block: false): it => {
  set text(size: 8.8pt, dir: ltr)
  it
}

#show raw.where(block: true): it => {
  set text(size: 8.2pt, fill: oscar-dark, dir: ltr)
  set par(justify: false, leading: 0.52em)
  set align(left)
  block(
    fill: oscar-code-bg,
    stroke: 0.45pt + oscar-border,
    inset: 7pt,
    radius: 3pt,
    width: 100%,
    breakable: true,
    it,
  )
}

// Blockquotes (operational notes / cautions)
#show quote.where(block: true): it => {
  block(
    fill: oscar-light.lighten(30%),
    stroke: if is-rtl { (right: 2.5pt + oscar-blue) } else { (left: 2.5pt + oscar-blue) },
    inset: if is-rtl {
      (right: 9pt, left: 8pt, top: 6pt, bottom: 6pt)
    } else {
      (left: 9pt, right: 8pt, top: 6pt, bottom: 6pt)
    },
    width: 100%,
    breakable: true,
    it.body,
  )
}

// Tables: booktabs-inspired rules, soft header tint, breakable across pages
// with repeating table.header rows.
#set table(
  inset: (x: 5pt, y: 4.5pt),
  stroke: (x, y) => if y == 0 {
    (top: 0.9pt + oscar-blue, bottom: 0.6pt + oscar-blue)
  } else {
    (bottom: 0.35pt + oscar-border)
  },
  fill: (x, y) => if y == 0 { oscar-light } else { none },
)

#show table: set align(start)
#show table: set text(size: 9.2pt)
#show table: set par(justify: false, leading: if is-rtl { 0.68em } else { 0.52em })
#show table.cell.where(y: 0): set text(weight: "semibold", fill: oscar-dark)

#show figure.where(kind: table): set block(breakable: true)
#show figure.where(kind: table): set figure.caption(position: top)
#show figure.where(kind: image): set figure(placement: none)
#show figure.where(kind: image): set figure.caption(position: bottom)
#show figure.caption: it => {
  set text(size: 8.8pt, fill: oscar-dark.lighten(20%))
  it
}

// Non-floating images clamped to <=100% available width and <=70% page text
// height without ever upscaling small PNGs. Invoked via Lua Image filter to
// avoid #show image self-recursion on measure().
#let oscar-image(src, alt: none) = layout(avail => {
  let raw-img = image(src, alt: alt)
  let nat = measure(raw-img)
  let w = nat.width
  let h = nat.height
  if w > 0pt and h > 0pt {
    let scale-w = if w > avail.width { avail.width / w } else { 1.0 }
    let scale-h = if h > max-figure-height { max-figure-height / h } else { 1.0 }
    let s = calc.min(scale-w, scale-h)
    if s < 1.0 {
      box(image(src, alt: alt, width: w * s, height: h * s, fit: "contain"))
    } else {
      box(raw-img)
    }
  } else {
    box(image(src, alt: alt, width: 100%))
  }
})

$if(highlighting-definitions)$
$highlighting-definitions$
$endif$

$if(smart)$
$else$
#set smartquote(enabled: false)
$endif$

// Title banner
$if(title)$
#block(
  width: 100%,
  fill: oscar-light,
  stroke: (top: 3pt + oscar-blue, bottom: 0.8pt + oscar-blue),
  inset: (x: 16pt, y: 18pt),
  below: 16pt,
)[
  #align(start)[
    #text(size: 19pt, weight: "bold", fill: oscar-blue, hyphenate: false)[$title$]
$if(subtitle)$
    #v(6pt)
    #text(size: 11.5pt, weight: "semibold", fill: oscar-dark, hyphenate: false)[$subtitle$]
$endif$
  ]
]
$endif$

// Localized table of contents
$if(toc)$
#show outline.entry.where(level: 1): it => {
  v(4pt, weak: true)
  strong(it)
}
#outline(
  title: [$if(toc-title)$$toc-title$$else$Contents$endif$],
  depth: $if(toc-depth)$$toc-depth$$else$3$endif$,
  indent: 1.4em,
)
#pagebreak()
$endif$

$body$
