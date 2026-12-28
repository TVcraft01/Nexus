#!/usr/bin/env python3
"""Regenerate lib/l10n/app_localizations_data.dart from the ARB files.

The ARB files are the source of truth: one table per language, keyed by the
English source string, with a missing key falling back to English.
"""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
L10N = ROOT / "lib" / "l10n"
LOCALES = ["en", "fr", "es", "de", "it", "pt", "hi", "ar", "zh", "ja"]


def dart_str(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def main() -> None:
    tables = {}
    for code in LOCALES:
        data = json.loads((L10N / f"app_{code}.arb").read_text(encoding="utf-8"))
        tables[code] = {k: v for k, v in data.items() if not k.startswith("@")}
    lines = [
        "// GENERATED from lib/l10n/app_*.arb by tool/gen_l10n.py. Do not edit by hand.",
        "",
        "const Map<String, Map<String, String>> appLocalizationTables = "
        "<String, Map<String, String>>{",
    ]
    for code in LOCALES:
        lines.append(f"  '{code}': <String, String>{{")
        for key, value in tables[code].items():
            lines.append(f"    {dart_str(key)}: {dart_str(value)},")
        lines.append("  },")
    lines.append("};")
    (L10N / "app_localizations_data.dart").write_text(
        "\n".join(lines) + "\n", encoding="utf-8"
    )


if __name__ == "__main__":
    main()
