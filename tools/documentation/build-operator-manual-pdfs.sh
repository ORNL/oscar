#!/usr/bin/env bash

set -euo pipefail

# Pandoc reads command-line metadata using the active process locale. A plain
# C locale corrupts accented Latin, Greek, Cyrillic, CJK, Indic, and RTL
# characters passed in localized titles even though the UTF-8 Markdown body
# remains intact. Select an available UTF-8 locale so the generated title page
# and PDF text layer match.
current_locale=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
if [[ ! "$current_locale" =~ [Uu][Tt][Ff]-?8 ]]; then
    for utf8_locale in C.UTF-8 C.utf8 en_US.UTF-8; do
        if locale -a 2>/dev/null | grep -Fqix "$utf8_locale"; then
            export LC_ALL=$utf8_locale
            break
        fi
    done
fi

[[ ${LC_ALL:-${LC_CTYPE:-${LANG:-}}} =~ [Uu][Tt][Ff]-?8 ]] || {
    echo "A UTF-8 locale is required to build the localized operator manuals." >&2
    exit 1
}

usage() {
    echo "Usage: $0 <release-version> [output-directory]" >&2
    exit 2
}

[[ $# -ge 1 && $# -le 2 ]] || usage

version=${1#v}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd -- "$script_dir/../.." && pwd)
manual_dir="$repo_root/include/osh-oakridge-modules/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n"
image_dir="$repo_root/include/osh-oakridge-modules/docs/oscar-operator-manual/images"
output_dir=${2:-"$repo_root/build/documentation"}
template_file="$script_dir/operator-manual-template.typ"
table_filter="$script_dir/operator-manual-tables.lua"

# Minimum compatible (pandoc, typst) versions: Ubuntu 24.04's APT pandoc 3.1.3
# emits removed Typst locate()/style() calls that fail on Typst 0.13+.
min_pandoc_version="3.6.0"
min_typst_version="0.13.0"

version_ge() {
    local current=$1 minimum=$2
    python3 - "$current" "$minimum" <<'PY'
import sys

def parse(v: str):
    parts = []
    for seg in v.strip().split("."):
        digits = ""
        for ch in seg:
            if ch.isdigit():
                digits += ch
            else:
                break
        if digits:
            parts.append(int(digits))
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts[:3])

sys.exit(0 if parse(sys.argv[1]) >= parse(sys.argv[2]) else 1)
PY
}

for command_name in pandoc typst pdfinfo pdftotext pdftoppm python3; do
    command -v "$command_name" >/dev/null 2>&1 || {
        echo "Required documentation tool is unavailable: $command_name" >&2
        exit 1
    }
done

pandoc_version=$(pandoc --version | awk 'NR==1 {print $2}')
typst_version=$(typst --version | awk 'NR==1 {print $2}')

version_ge "$pandoc_version" "$min_pandoc_version" || {
    echo "Unsupported pandoc version ($pandoc_version); >= $min_pandoc_version is required for modern Typst (pinned CI pair: pandoc 3.15 + typst 0.15.1)." >&2
    exit 1
}
version_ge "$typst_version" "$min_typst_version" || {
    echo "Unsupported typst version ($typst_version); >= $min_typst_version is required (pinned CI pair: pandoc 3.15 + typst 0.15.1)." >&2
    exit 1
}

[[ -d "$manual_dir" ]] || {
    echo "Manual source directory is missing: $manual_dir" >&2
    exit 1
}
[[ -d "$image_dir" ]] || {
    echo "Manual image directory is missing: $image_dir" >&2
    exit 1
}
[[ -f "$template_file" ]] || {
    echo "PDF Typst template is missing: $template_file" >&2
    exit 1
}
[[ -f "$table_filter" ]] || {
    echo "PDF table filter is missing: $table_filter" >&2
    exit 1
}

mkdir -p "$output_dir"
output_dir=$(cd -- "$output_dir" && pwd -P)
temp_dir=$(mktemp -d)
trap 'rm -rf "$temp_dir"' EXIT

# Stage screenshots inside $temp_dir/images so Typst's --root sandbox can read
# every image via clean relative paths (images/<file>.png) without file:// URIs.
mkdir -p "$temp_dir/images"
cp -al "$image_dir/." "$temp_dir/images/" 2>/dev/null || cp -a "$image_dir/." "$temp_dir/images/"

locales=(en es fr el pt ru zh hi bn ar ur)
pandoc_langs=(en es fr el pt ru zh-Hans hi bn ar ur)
dirs=(ltr ltr ltr ltr ltr ltr ltr ltr ltr rtl rtl)
# Use Noto Naskh Arabic for both ar and ur: Noto Nastaliq Urdu's diagonal
# ligature stacking fragments Poppler pdftotext extraction and searchability.
mainfonts=(
    "Noto Sans"
    "Noto Sans"
    "Noto Sans"
    "Noto Sans"
    "Noto Sans"
    "Noto Sans"
    "Noto Sans CJK SC"
    "Noto Sans Devanagari"
    "Noto Sans Bengali"
    "Noto Naskh Arabic"
    "Noto Naskh Arabic"
)
sources=(
    README.md
    README_es.md
    README_fr.md
    README_el.md
    README_pt.md
    README_ru.md
    README_zh.md
    README_hi.md
    README_bn.md
    README_ar.md
    README_ur.md
)
titles=(
    "OSCAR Administrator and Operator Manual"
    "Manual de administración y operación de OSCAR"
    "Manuel d'administration et d'exploitation d'OSCAR"
    "Εγχειρίδιο διαχείρισης και λειτουργίας OSCAR"
    "Manual de administração e operação do OSCAR"
    "Руководство администратора и оператора OSCAR"
    "OSCAR 管理员与操作员手册"
    "OSCAR प्रशासक और ऑपरेटर मैनुअल"
    "OSCAR অ্যাডমিনিস্ট্রেটর ও অপারেটর ম্যানুয়াল"
    "دليل المسؤول والمشغّل لنظام OSCAR"
    "OSCAR ایڈمنسٹریٹر اور آپریٹر مینوئل"
)
language_names=(English Español Français Ελληνικά Português Русский 中文 हिन्दी বাংলা العربية اردو)
toc_titles=(Contents Índice "Table des matières" Περιεχόμενα Sumário Содержание 目录 विषय-सूची সূচিপত্র المحتويات "فہرستِ مضامین")
# Note: ar uses a shadda-free substring ("دليل المسؤول") because Poppler
# pdftotext duplicates characters carrying Arabic shadda (U+0651).
expected_text=(
    "administrator and operator manual"
    "administración y operación"
    "administration et d'exploitation"
    "διαχείρισης και λειτουργίας"
    "administração e operação"
    "руководство администратора"
    "管理员与操作员手册"
    "प्रशासक और ऑपरेटर मैनुअल"
    "অ্যাডমিনিস্ট্রেটর ও অপারেটর ম্যানুয়াল"
    "دليل المسؤول"
    "ایڈمنسٹریٹر اور آپریٹر مینوئل"
)

raw_image_prefix="https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/"

for index in "${!locales[@]}"; do
    locale=${locales[$index]}
    pandoc_lang=${pandoc_langs[$index]}
    dir=${dirs[$index]}
    mainfont=${mainfonts[$index]}
    source_file="$manual_dir/${sources[$index]}"
    prepared_file="$temp_dir/manual-$locale.md"
    output_file="$output_dir/OSCAR-$version-Administrator-Operator-Manual-$locale.pdf"

    [[ -f "$source_file" ]] || {
        echo "Localized manual is missing: $source_file" >&2
        exit 1
    }

    python3 - "$source_file" "$prepared_file" "$raw_image_prefix" "$dir" <<'PY'
from pathlib import Path
import re
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
raw_prefix = sys.argv[3]
text_dir = sys.argv[4]

text = source.read_text(encoding="utf-8")
lines = text.splitlines()
if lines and lines[0].startswith("# "):
    lines = lines[1:]

# The PDF receives a generated, page-numbered table of contents. Remove the
# hand-authored Markdown contents block from the temporary copy so it does not
# become a numbered section or offset every real section by one.
contents_headings = {
    "## Contents",
    "## Contenido",
    "## Sommaire",
    "## Περιεχόμενα",
    "## Sumário",
    "## Содержание",
    "## 目录",
    "## विषय-सूची",
    "## সূচিপত্র",
    "## المحتويات",
    "## فہرستِ مضامین",
}
for start, line in enumerate(lines):
    if line.strip() not in contents_headings:
        continue
    end = start + 1
    while end < len(lines) and not lines[end].startswith("## "):
        end += 1
    del lines[start:end]
    break

# The Markdown manual uses H1 for its title and H2 for top-level sections.
# The title moves into PDF metadata, so promote the remaining headings to keep
# PDF section numbers at 1, 1.1, 1.1.1 instead of 0.1, 0.1.1, 0.1.1.1.
in_fence = False
for index, line in enumerate(lines):
    if line.lstrip().startswith("```"):
        in_fence = not in_fence
    elif not in_fence and line.startswith("##"):
        promoted = line[1:]
        # Markdown headings already carry operator-facing section numbers.
        # Typst supplies PDF numbering, so remove the literal prefix from the
        # prepared copy to avoid headings such as "9.2 8.2 Event Details".
        cleaned = re.sub(
            r"^(#{1,6})\s+\d+(?:\.\d+)*\.?\s+",
            r"\1 ",
            promoted,
        )
        # In RTL manuals (ar, ur), bookend heading text with Unicode RLM
        # (U+200F) so headings starting or ending with LTR tokens (such as
        # "/admin/", "RPM", or "`config.csv`") keep section numbers, dot
        # leaders, and page numbers in exact RTL order in the TOC and header.
        if text_dir == "rtl":
            m = re.match(r"^(#{1,6}\s+)(.*)$", cleaned)
            if m and m.group(2):
                cleaned = f"{m.group(1)}\u200f{m.group(2)}\u200f"
        lines[index] = cleaned

text = "\n".join(lines).lstrip()
# Keep the hand-authored Contents links valid after removing the numeric
# heading prefixes in the PDF-only copy (for example #8-operate... becomes
# #operate...). The generated Typst table of contents uses the same targets.
text = re.sub(r"\]\(#\d+-", "](#", text)
# Interactive HTML5 <video> disclosures render in SensorHub Admin's README panel;
# strip them from the printable PDF source so static print layout stays clean.
text = re.sub(r"<details class=\"oscar-video-guide\">[\s\S]*?</details>\n?", "", text)
text = text.replace(raw_prefix, "images/")
destination.write_text(text, encoding="utf-8")
PY

    (
        cd "$temp_dir"
        pandoc "$prepared_file" \
            --from=gfm \
            --standalone \
            --toc \
            --toc-depth=3 \
            --pdf-engine=typst \
            --pdf-engine-opt=--root="$temp_dir" \
            --template="$template_file" \
            --lua-filter="$table_filter" \
            --metadata="title:${titles[$index]}" \
            --metadata="subtitle:OSCAR $version - ${language_names[$index]}" \
            --metadata="toc-title:${toc_titles[$index]}" \
            --metadata="lang:$pandoc_lang" \
            --variable="dir:$dir" \
            --variable="mainfont:$mainfont" \
            --variable="monofont:Noto Sans Mono" \
            --variable="fontsize:10pt" \
            --output="$output_file"
    )

    [[ -s "$output_file" ]] || {
        echo "PDF was not created: $output_file" >&2
        exit 1
    }

    page_count=$(pdfinfo "$output_file" | awk '/^Pages:/ {print $2}')
    [[ "$page_count" =~ ^[0-9]+$ && "$page_count" -ge 20 ]] || {
        echo "PDF has an unexpected page count ($page_count): $output_file" >&2
        exit 1
    }

    extracted_text="$temp_dir/manual-$locale.txt"
    pdftotext "$output_file" "$extracted_text"
    grep -Fqi "${expected_text[$index]}" "$extracted_text" || {
        echo "Localized text validation failed: $output_file" >&2
        exit 1
    }
    grep -Fq "OSCAR $version" "$extracted_text" || {
        echo "Release-version validation failed: $output_file" >&2
        exit 1
    }

    # Verify all 4 CSV schema blocks survived and contain zero U+200B corruption.
    python3 - "$extracted_text" "$output_file" <<'PY'
from pathlib import Path
import sys

text = Path(sys.argv[1]).read_text(encoding="utf-8")
pdf_path = sys.argv[2]

zws_count = text.count("\u200b")
if zws_count > 0:
    print(f"Found {zws_count} U+200B zero-width-space character(s) in extracted text of {pdf_path}", file=sys.stderr)
    sys.exit(1)

for marker in ("UniqueID,AutoStart", "RPMConfigType,RPMHost"):
    if marker not in text:
        print(f"Expected CSV schema marker {marker!r} missing from {pdf_path}", file=sys.stderr)
        sys.exit(1)
PY

    # Reject any text whose rendered bounding box enters the page-edge safety
    # area. This guards against clipped tables and unbroken CSV records.
    bbox_file="$temp_dir/manual-$locale-bbox.html"
    pdftotext -bbox-layout "$output_file" "$bbox_file"
    python3 - "$bbox_file" "$output_file" <<'PY'
import sys
import xml.etree.ElementTree as ET

bbox_path, pdf_path = sys.argv[1:]
root = ET.parse(bbox_path).getroot()
violations = []
for page_number, page in enumerate(root.iter("{http://www.w3.org/1999/xhtml}page"), 1):
    width = float(page.attrib["width"])
    for word in page.iter("{http://www.w3.org/1999/xhtml}word"):
        x_min = float(word.attrib["xMin"])
        x_max = float(word.attrib["xMax"])
        # Keep glyphs inside a safe margin inset. The PDF uses 0.72-inch
        # (51.84 pt) margins; full-width CJK opening punctuation such as
        # U+FF08 ("（") at 10pt carries a 5.0 pt invisible em-box left
        # sidebearing that Typst aligns optically flush at x=51.84 pt
        # (reporting em-box xMin=46.84 pt in pdftotext -bbox-layout).
        # Using 46.0 pt (~0.64 in) accommodates optical CJK alignment while
        # still rejecting any prose or table cell leaking past the margin.
        safe_inset = 46.0
        if x_min < safe_inset or x_max > width - safe_inset:
            violations.append((page_number, x_min, x_max, "".join(word.itertext())))

if violations:
    print(f"Text crosses a page boundary in {pdf_path}:", file=sys.stderr)
    for item in violations[:20]:
        print(f"  page {item[0]}: x={item[1]:.2f}..{item[2]:.2f} {item[3]!r}", file=sys.stderr)
    sys.exit(1)
PY

    pdftoppm -f 1 -singlefile -png -r 96 "$output_file" "$temp_dir/render-$locale" >/dev/null 2>&1
    [[ -s "$temp_dir/render-$locale.png" ]] || {
        echo "PDF rendering validation failed: $output_file" >&2
        exit 1
    }

    echo "Created $(basename "$output_file") ($page_count pages)"
done
