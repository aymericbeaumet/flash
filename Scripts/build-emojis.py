#!/usr/bin/env python3
"""Compile Resources/emojis/{emoji.txt,aliases.txt,cldr-keywords.tsv,synonyms.tsv}
into the pre-indexed Plugins/emojis/emojis.json static catalog loaded by Flash's
declarative PluginDataPack loader at runtime.
"""

from __future__ import annotations

import json
import pathlib
import sys

VARIATION_SELECTOR_16 = "\ufe0f"

# Single-word CLDR filler tokens that add noise without helping search
# (multi-word phrases like `in love` or `on fire` stay intact).
STOPWORDS = frozenset(
    {
        "am",
        "an",
        "and",
        "as",
        "at",
        "be",
        "by",
        "cost",
        "do",
        "for",
        "he",
        "here",
        "hm",
        "if",
        "in",
        "into",
        "is",
        "it",
        "me",
        "my",
        "not",
        "of",
        "off",
        "oh",
        "on",
        "or",
        "out",
        "over",
        "so",
        "the",
        "there",
        "to",
        "totally",
        "uh",
        "uhh",
        "um",
        "us",
        "way",
        "we",
        "where",
        "you",
    }
)

# Iconic everyday emojis promoted to `high` priority so cold-start same-tier
# ties surface familiar reactions ahead of obscure ones.
HIGH_PRIORITY_GLYPHS = (
    # Core smileys & emotions
    "😀",
    "😃",
    "😄",
    "😁",
    "😆",
    "😅",
    "🤣",
    "😂",
    "🙂",
    "🙃",
    "🫠",
    "😉",
    "😊",
    "😇",
    "🥰",
    "😍",
    "🤩",
    "😘",
    "☺️",
    "🥲",
    "😋",
    "😛",
    "😜",
    "🤪",
    "😝",
    "🤑",
    "🤗",
    "🤭",
    "🫢",
    "🫣",
    "🤫",
    "🤔",
    "🫡",
    "🤐",
    "🤨",
    "😐",
    "😑",
    "😶",
    "🫥",
    "😶‍🌫️",
    "😏",
    "😒",
    "🙄",
    "😬",
    "😮‍💨",
    "🤥",
    "🫨",
    "😌",
    "😔",
    "😪",
    "🤤",
    "😴",
    "😷",
    "🤒",
    "🤕",
    "🤢",
    "🤮",
    "🤧",
    "🥵",
    "🥶",
    "🥴",
    "😵",
    "😵‍💫",
    "🤯",
    "🤠",
    "🥳",
    "😎",
    "🤓",
    "🧐",
    "😕",
    "🫤",
    "😟",
    "🙁",
    "☹️",
    "😮",
    "😯",
    "😲",
    "😳",
    "🥺",
    "🥹",
    "😨",
    "😰",
    "😥",
    "😢",
    "😭",
    "😱",
    "😖",
    "😣",
    "😞",
    "😓",
    "😩",
    "😫",
    "🥱",
    "😤",
    "😡",
    "😠",
    "🤬",
    "😈",
    "💀",
    "☠️",
    "💩",
    "🤡",
    "👻",
    "👽",
    "🤖",
    "🙈",
    "🙉",
    "🙊",
    "🙂‍↕️",
    "🙂‍↔️",
    # Hearts & emotion marks
    "❤️",
    "🩷",
    "🧡",
    "💛",
    "💚",
    "💙",
    "🩵",
    "💜",
    "🤎",
    "🖤",
    "🩶",
    "🤍",
    "💔",
    "❤️‍🔥",
    "❤️‍🩹",
    "💕",
    "💖",
    "💗",
    "💓",
    "💞",
    "💘",
    "💝",
    "💌",
    "💋",
    "💯",
    "💢",
    "💥",
    "💫",
    "💦",
    "💨",
    "💬",
    "💭",
    "💤",
    # Hands & people gestures
    "👋",
    "✋",
    "👌",
    "🤌",
    "🤏",
    "✌️",
    "🤞",
    "🤟",
    "🤘",
    "🤙",
    "👈",
    "👉",
    "👆",
    "👇",
    "☝️",
    "👍",
    "👎",
    "✊",
    "👊",
    "👏",
    "🙌",
    "🫶",
    "🤝",
    "🙏",
    "✍️",
    "💅",
    "💪",
    "🧠",
    "👀",
    "🫂",
    "🤷",
    "🤦",
    "🙋",
    "🙆",
    "🙅",
    "🙇",
    "🧑‍💻",
    "💃",
    "🕺",
    "🏃",
    "🧘",
    # Nature, weather & animals
    "🐶",
    "🐱",
    "🦊",
    "🐻",
    "🐼",
    "🦁",
    "🦄",
    "🐝",
    "🐛",
    "🦋",
    "🐍",
    "🦀",
    "🐳",
    "🦈",
    "🐐",
    "🦥",
    "🌹",
    "🥀",
    "🌸",
    "🌻",
    "🌱",
    "🌲",
    "🌴",
    "🍀",
    "🍁",
    "🌍",
    "🌙",
    "⭐",
    "🌟",
    "✨",
    "⚡",
    "🔥",
    "🌈",
    "☀️",
    "☁️",
    "🌧️",
    "⛈️",
    "❄️",
    "🌊",
    "💧",
    # Food & drink
    "🍎",
    "🥑",
    "🌶️",
    "🍳",
    "🍔",
    "🍟",
    "🍕",
    "🌮",
    "🥗",
    "🍜",
    "🍣",
    "🍦",
    "🍩",
    "🍪",
    "🎂",
    "🍰",
    "🍫",
    "🍿",
    "☕",
    "🍵",
    "🍺",
    "🍻",
    "🥂",
    "🍷",
    "🍸",
    "🍹",
    "🍾",
    # Travel, activities, work & objects
    "🚗",
    "🏎️",
    "✈️",
    "🚀",
    "🏠",
    "🏢",
    "🏖️",
    "🎉",
    "🎊",
    "🎈",
    "🎁",
    "🎆",
    "🎃",
    "🎄",
    "🏆",
    "🥇",
    "🎯",
    "🎮",
    "🎨",
    "🎬",
    "🎤",
    "🎧",
    "🎵",
    "🎶",
    "📱",
    "💻",
    "⌨️",
    "🖥️",
    "💾",
    "📷",
    "📸",
    "⏰",
    "⏱️",
    "⏳",
    "⌛",
    "🔋",
    "🪫",
    "🔌",
    "💡",
    "🗑️",
    "💸",
    "💵",
    "💰",
    "💳",
    "💎",
    "🔧",
    "🔨",
    "🛠️",
    "⚙️",
    "💣",
    "🛡️",
    "🔮",
    "🪄",
    "🔬",
    "🧪",
    "🧹",
    "🔑",
    "🚪",
    "✉️",
    "📧",
    "📥",
    "📤",
    "📦",
    "🏷️",
    "📄",
    "📊",
    "📈",
    "📉",
    "📅",
    "📋",
    "📁",
    "📚",
    "📖",
    "🔖",
    "🔗",
    "📎",
    "📌",
    "📍",
    "✂️",
    "📝",
    "✏️",
    "🔍",
    "🔐",
    "🔒",
    "🔓",
    "🔔",
    "🔕",
    "📢",
    "🔊",
    "🔇",
    "👑",
    "💍",
    "🎓",
    "🧢",
    "🕊️",
    "🗿",
    "🚧",
    # Core symbols & markers
    "🚨",
    "✅",
    "❌",
    "❓",
    "❗",
    "‼️",
    "⁉️",
    "⚠️",
    "🚫",
    "⛔",
    "🛑",
    "⬆️",
    "➡️",
    "⬇️",
    "⬅️",
    "🔄",
    "▶️",
    "⏩",
    "⏸️",
    "⏹️",
    "➕",
    "➖",
    "✔️",
    "☑️",
    "🔴",
    "🟠",
    "🟡",
    "🟢",
    "🔵",
    "🟣",
    "⚫",
    "⚪",
    "🆗",
    "🆒",
    "🆕",
    "🆓",
    "🆘",
    "ℹ️",
    "♻️",
    "🏁",
    "🚩",
    "🏳️‍🌈",
    "🏴‍☠️",
)


def glyph_rows(text: str) -> list[tuple[str, str]]:
    rows: list[tuple[str, str]] = []
    for line in text.splitlines():
        if "\t" not in line:
            continue
        glyph, value = line.split("\t", 1)
        glyph = glyph.strip()
        value = value.strip()
        if glyph and value:
            rows.append((glyph, value))
    return rows


def glyph_key(glyph: str) -> str:
    return glyph.replace(VARIATION_SELECTOR_16, "")


def parse_glyph_table(text: str) -> dict[str, str]:
    table: dict[str, str] = {}
    for glyph, value in glyph_rows(text):
        table[glyph_key(glyph)] = value
    return table


def normalized_phrase(text: str) -> str:
    out: list[str] = []
    prev_space = False
    for ch in text:
        for lower in ch.lower():
            if lower.isalnum() or lower == "#":
                out.append(lower)
                prev_space = False
            elif not prev_space and out:
                out.append(" ")
                prev_space = True
    if out and out[-1] == " ":
        out.pop()
    return "".join(out)


def collect_keywords(
    name: str,
    shortcodes: list[str],
    synonyms: str | None,
    cldr: str | None,
) -> list[str]:
    seen: set[str] = set()
    norm_name = normalized_phrase(name)
    if norm_name:
        seen.add(norm_name)
    for code in shortcodes:
        norm = normalized_phrase(code)
        if norm:
            seen.add(norm)

    out: list[str] = []
    for source in (synonyms, cldr):
        if source is None:
            continue
        for raw in source.split("|"):
            trimmed = raw.strip()
            if not trimmed:
                continue
            norm = normalized_phrase(trimmed)
            if len(norm) < 2:
                continue
            if " " not in norm:
                if norm in STOPWORDS:
                    continue
            elif all(len(tok) < 2 for tok in norm.split(" ")):
                continue
            if norm not in seen:
                seen.add(norm)
                out.append(trimmed)
    return out


def is_clock_face(glyph: str) -> bool:
    stripped = glyph_key(glyph)
    return len(stripped) == 1 and 0x1F550 <= ord(stripped) <= 0x1F567


def is_gendered_zwj_variant(glyph: str) -> bool:
    return "\u200d" in glyph and ("\u2640" in glyph or "\u2642" in glyph)


def is_cjk_ideograph_button(glyph: str) -> bool:
    stripped = glyph_key(glyph)
    if len(stripped) != 1:
        return False
    cp = ord(stripped)
    return (0x1F200 <= cp <= 0x1F251) or cp in (0x3297, 0x3299)


def row_priority(glyph: str, name: str, high_keys: frozenset[str]) -> str | None:
    if glyph_key(glyph) in high_keys:
        return "high"
    if (
        name.startswith("flag:")
        or is_clock_face(glyph)
        or is_gendered_zwj_variant(glyph)
        or is_cjk_ideograph_button(glyph)
    ):
        return "low"
    return None


def build_rows(source_dir: pathlib.Path) -> list[dict[str, str]]:
    emoji_data = (source_dir / "emoji.txt").read_text(encoding="utf-8")
    alias_data = (source_dir / "aliases.txt").read_text(encoding="utf-8")
    keyword_data = (source_dir / "cldr-keywords.tsv").read_text(encoding="utf-8")
    synonym_data = (source_dir / "synonyms.tsv").read_text(encoding="utf-8")

    shortcodes_table = parse_glyph_table(alias_data)
    cldr_table = parse_glyph_table(keyword_data)
    synonym_table = parse_glyph_table(synonym_data)
    high_keys = frozenset(glyph_key(glyph) for glyph in HIGH_PRIORITY_GLYPHS)

    rows: list[dict[str, str]] = []
    for glyph, name in glyph_rows(emoji_data):
        key = glyph_key(glyph)
        raw_shortcodes = shortcodes_table.get(key)
        shortcodes = raw_shortcodes.split() if raw_shortcodes else []
        keywords = collect_keywords(
            name,
            shortcodes,
            synonym_table.get(key),
            cldr_table.get(key),
        )
        entry: dict[str, str] = {
            "i": glyph,
            "t": f"{glyph} {name}",
        }
        priority = row_priority(glyph, name, high_keys)
        if priority is not None:
            entry["p"] = priority
        if shortcodes:
            entry["a"] = " ".join(shortcodes)
        if keywords:
            cleaned = [kw.replace("|", " ").strip() for kw in keywords]
            cleaned = [kw for kw in cleaned if kw]
            if cleaned:
                entry["k"] = "|".join(cleaned)
        rows.append(entry)
    return rows


def main(argv: list[str]) -> int:
    root = pathlib.Path(__file__).resolve().parent.parent
    source_dir = pathlib.Path(argv[1]) if len(argv) > 1 else root / "Resources" / "emojis"
    output_path = (
        pathlib.Path(argv[2])
        if len(argv) > 2
        else root / "Plugins" / "emojis" / "emojis.json"
    )
    rows = build_rows(source_dir)
    if not rows:
        raise SystemExit(f"no emoji rows built from {source_dir}")
    output_path.parent.mkdir(parents=True, exist_ok=True)
    document = {
        "kind": "emoji",
        "subtitle": "emoji",
        "rows": rows,
    }
    payload = json.dumps(document, ensure_ascii=False, separators=(",", ":"))
    output_path.write_text(payload + "\n", encoding="utf-8")
    print(f"Wrote {len(rows)} emojis to {output_path} ({len(payload.encode('utf-8'))} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
