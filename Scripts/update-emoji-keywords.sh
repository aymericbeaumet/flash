#!/usr/bin/env bash
set -euo pipefail

# Refresh the emojis plugin's vendored Unicode CLDR catalog and keyword table:
# the fully-qualified emojis (without skin-tone or facing-right variants) and
# English annotations of Unicode CLDR (https://github.com/unicode-org/cldr,
# Unicode License v3), at one pinned commit:
#   - tools/cldr-code/src/main/resources/org/unicode/cldr/util/data/emoji/emoji-test.txt
#   - common/annotations/en.xml
#   - common/annotationsDerived/en.xml
# Written to Resources/emojis/emoji.txt (fully-qualified glyph + CLDR short name)
# and Resources/emojis/cldr-keywords.tsv (CLDR English keywords), with the
# repository's LICENSE copied into Resources/emojis/notices. Then rebuilds
# Plugins/emojis/emojis.json via Scripts/build-emojis.py; nothing is
# fetched at run time.
#
# Usage: update-emoji-keywords.sh [<ref>]
#   <ref>  a unicode-org/cldr release tag (release-NN) or full commit SHA;
#          default: release-49. The ref is resolved to its SHA so the tables
#          name exactly what they were built from.
#
# Requires: curl, python3.

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$PROJECT_DIR/Resources/emojis"
REPO="unicode-org/cldr"

ref="${1:-release-49}"
commit="$(curl -fsSL "https://api.github.com/repos/$REPO/commits/$ref" |
  python3 -I -c 'import json, sys; print(json.load(sys.stdin)["sha"])')"
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: could not resolve $ref to a full 40-character commit SHA, got: $commit" >&2
  exit 2
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
curl -fsSL "https://raw.githubusercontent.com/$REPO/$commit/tools/cldr-code/src/main/resources/org/unicode/cldr/util/data/emoji/emoji-test.txt" -o "$work/emoji-test.txt"
curl -fsSL "https://raw.githubusercontent.com/$REPO/$commit/common/annotations/en.xml" -o "$work/annotations.xml"
curl -fsSL "https://raw.githubusercontent.com/$REPO/$commit/common/annotationsDerived/en.xml" -o "$work/derived.xml"
curl -fsSL "https://raw.githubusercontent.com/$REPO/$commit/LICENSE" -o "$work/LICENSE"

python3 -I - "$work/emoji-test.txt" "$work/annotations.xml" "$work/derived.xml" \
  "$ref" "$commit" "$PLUGIN_DIR/emoji.txt" "$PLUGIN_DIR/cldr-keywords.tsv" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

emoji_test, annotations, derived, ref, commit, emoji_dest, keyword_dest = sys.argv[1:8]
# CLDR annotations write every code point sequence without the emoji
# presentation selector; emoji-test.txt keeps it on fully-qualified forms,
# so lookups strip it from both sides.
VARIATION_SELECTOR_16 = "\ufe0f"
SKIN_TONES = {chr(code) for code in range(0x1F3FB, 0x1F400)}


def annotation_tables(path):
    names = {}
    keywords = {}
    for element in ET.parse(path).getroot().iter("annotation"):
        glyph = element.get("cp", "").replace(VARIATION_SELECTOR_16, "")
        text = (element.text or "").strip()
        if not glyph or not text:
            raise SystemExit(f"{path}: annotation without a glyph or text: {element.attrib!r}")
        if element.get("type") == "tts":
            if any(ch in text for ch in "\t\r\n"):
                raise SystemExit(f"{path}: {glyph}: short name holds a tab or newline")
            if glyph in names:
                raise SystemExit(f"{path}: {glyph}: short name annotated twice")
            names[glyph] = text
        else:
            items = [item.strip() for item in text.split("|")]
            items = [item for item in items if item]
            if not items:
                raise SystemExit(f"{path}: {glyph}: empty keyword list")
            if any(ch in item for item in items for ch in "\t\r\n|"):
                raise SystemExit(f"{path}: {glyph}: a keyword holds a tab, newline or bar")
            if len(set(items)) != len(items):
                raise SystemExit(f"{path}: {glyph}: repeated keyword")
            if glyph in keywords:
                raise SystemExit(f"{path}: {glyph}: keywords annotated twice")
            keywords[glyph] = items
    return names, keywords


names, keywords = annotation_tables(annotations)
derived_names, derived_keywords = annotation_tables(derived)
for glyph, name in derived_names.items():
    if glyph in names:
        raise SystemExit(f"{glyph}: short name annotated in both files")
    names[glyph] = name
for glyph, items in derived_keywords.items():
    if glyph in keywords:
        raise SystemExit(f"{glyph}: keywords annotated in both files")
    keywords[glyph] = items

emoji_rows = []
keyword_rows = []
seen_keys = set()
for line in open(emoji_test, encoding="utf-8"):
    if "; fully-qualified" not in line:
        continue
    left, right = line.split("#", 1)
    codepoints = left.split(";", 1)[0].strip().split()
    glyph = "".join(chr(int(cp, 16)) for cp in codepoints)
    if any(ch in SKIN_TONES for ch in glyph):
        continue
    match = re.match(r"\s*\S+\s+E[\d.]+\s+(.*)", right)
    fallback_name = match.group(1).strip() if match else right.strip()
    if "facing right" in fallback_name:
        continue
    key = glyph.replace(VARIATION_SELECTOR_16, "")
    if key in seen_keys:
        raise SystemExit(f"{glyph}: duplicate glyph in emoji-test.txt")
    seen_keys.add(key)
    short_name = names.get(key, fallback_name)
    emoji_rows.append((glyph, short_name))
    items = keywords.get(key)
    if items is not None:
        keyword_rows.append((glyph, items))

pinned = f"commit {commit}" if ref == commit else f"{ref}, commit {commit}"
with open(emoji_dest, "w", encoding="utf-8", newline="\n") as output:
    output.write(
        "# Unicode CLDR emoji catalog (https://github.com/unicode-org/cldr),\n"
        "# emoji-test.txt (fully-qualified, no skin tones or facing-right variants)\n"
        "# and English CLDR short names at\n"
        f"# {pinned}.\n"
        "# Unicode License v3: notices/cldr-annotations-LICENSE.\n"
        "# Generated by Scripts/update-emoji-keywords.sh; do not edit by hand.\n"
        "# Columns (tab-separated): fully-qualified glyph, CLDR short name.\n"
    )
    for glyph, short_name in emoji_rows:
        output.write(f"{glyph}\t{short_name}\n")

with open(keyword_dest, "w", encoding="utf-8", newline="\n") as output:
    output.write(
        "# Unicode CLDR emoji keywords (https://github.com/unicode-org/cldr),\n"
        "# common/annotations/en.xml and common/annotationsDerived/en.xml at\n"
        f"# {pinned}.\n"
        "# Unicode License v3: notices/cldr-annotations-LICENSE.\n"
        "# Generated by Scripts/update-emoji-keywords.sh; do not edit by hand.\n"
        "# Columns (tab-separated): glyph as written in emoji.txt, keywords\n"
        "# (|-separated, in CLDR order). Only the glyphs of emoji.txt are listed,\n"
        "# in its order; rerun the script after extending it.\n"
    )
    for glyph, items in keyword_rows:
        output.write(f"{glyph}\t{'|'.join(items)}\n")

print(
    f"Wrote {len(emoji_rows)} emojis to {emoji_dest} and keywords for "
    f"{len(keyword_rows)} glyphs to {keyword_dest}"
)
PY

mkdir -p "$PLUGIN_DIR/notices"
cp "$work/LICENSE" "$PLUGIN_DIR/notices/cldr-annotations-LICENSE"
python3 -I "$PROJECT_DIR/Scripts/build-emojis.py" "$PLUGIN_DIR" "$PROJECT_DIR/Plugins/emojis/emojis.json"
echo "Pinned $REPO at $commit"
