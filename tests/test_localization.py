#!/usr/bin/env python3
"""Regression checks for MacRemote multi-language localization resources."""

from __future__ import annotations

import json
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MACOS_DIR = ROOT / "apps" / "macos"
RESOURCES_DIR = MACOS_DIR / "Resources"

EXPECTED_LANGS = [
    "en",
    "zh-Hans",
    "zh-Hant",
    "ja",
    "ko",
    "es",
    "fr",
    "de",
    "it",
    "pt",
    "ru",
]

TR_PATTERN = re.compile(
    r'L10n\.tr\(\s*"([^"]+)"\s*,\s*default:\s*"((?:[^"\\]|\\.)*)"',
    re.S,
)
FMT_PATTERN = re.compile(r"%(?:%|[0-9$]*[-+#0 ]*(?:\d+)?(?:\.\d+)?(?:ll|l|hh|h|z)?[@dDuUxXoOfeEgGcCsSp])")


def unescape_swift_string(raw: str) -> str:
    return (
        raw.replace(r"\n", "\n")
        .replace(r"\t", "\t")
        .replace(r"\"", '"')
        .replace(r"\\", "\\")
    )


def format_specifiers(text: str) -> list[str]:
    return [m for m in FMT_PATTERN.findall(text) if m != "%%"]


def load_strings(path: Path) -> dict[str, str]:
    subprocess.run(["plutil", "-lint", "-s", str(path)], check=True)
    raw = subprocess.check_output(
        ["plutil", "-convert", "json", "-o", "-", str(path)]
    )
    data = json.loads(raw.decode("utf-8"))
    assert isinstance(data, dict), f"{path}: expected dictionary"
    return data


def collect_source_keys() -> dict[str, str]:
    keys: dict[str, str] = {}
    for swift_file in sorted(MACOS_DIR.rglob("*.swift")):
        content = swift_file.read_text(encoding="utf-8")
        for key, raw_default in TR_PATTERN.findall(content):
            default_val = unescape_swift_string(raw_default)
            if key in keys and keys[key] != default_val:
                raise AssertionError(
                    f"Conflicting default for key {key!r}: {keys[key]!r} vs {default_val!r} in {swift_file}"
                )
            keys[key] = default_val
    return keys


def check_plists(lproj_langs: set[str]) -> None:
    for plist_path in (MACOS_DIR / "Info.plist", MACOS_DIR / "ClientApp" / "Info.plist"):
        subprocess.run(["plutil", "-lint", "-s", str(plist_path)], check=True)
        with plist_path.open("rb") as fh:
            plist = plistlib.load(fh)
        declared = plist.get("CFBundleLocalizations")
        assert isinstance(declared, list), f"{plist_path}: missing CFBundleLocalizations"
        assert set(declared) == lproj_langs, (
            f"{plist_path}: CFBundleLocalizations {sorted(declared)} != lproj dirs {sorted(lproj_langs)}"
        )


def main() -> int:
    lproj_dirs = sorted(p for p in RESOURCES_DIR.glob("*.lproj") if p.is_dir())
    lproj_langs = {p.name[:-6] for p in lproj_dirs}
    assert lproj_langs == set(EXPECTED_LANGS), (
        f"Expected languages {sorted(EXPECTED_LANGS)}, found {sorted(lproj_langs)}"
    )
    check_plists(lproj_langs)

    source_keys = collect_source_keys()
    assert source_keys, "No L10n.tr keys found in apps/macos"

    en_table = load_strings(RESOURCES_DIR / "en.lproj" / "Localizable.strings")
    missing_en = sorted(set(source_keys) - set(en_table))
    extra_en = sorted(set(en_table) - set(source_keys))
    assert not missing_en, f"en.lproj missing keys: {missing_en}"
    assert not extra_en, f"en.lproj has unused keys: {extra_en}"
    for key, expected in source_keys.items():
        assert en_table[key] == expected, (
            f"en.lproj mismatch for {key!r}: {en_table[key]!r} != {expected!r}"
        )

    for lang in EXPECTED_LANGS:
        table = load_strings(RESOURCES_DIR / f"{lang}.lproj" / "Localizable.strings")
        missing = sorted(set(source_keys) - set(table))
        extra = sorted(set(table) - set(source_keys))
        assert not missing, f"{lang}.lproj missing keys: {missing}"
        assert not extra, f"{lang}.lproj has unused keys: {extra}"
        for key, en_val in en_table.items():
            val = table[key]
            assert isinstance(val, str) and val.strip(), f"{lang}.lproj empty value for {key!r}"
            en_fmts = format_specifiers(en_val)
            loc_fmts = format_specifiers(val)
            assert loc_fmts == en_fmts, (
                f"{lang}.lproj format specifiers mismatch for {key!r}: {loc_fmts} != {en_fmts} ({val!r})"
            )

    print(
        f"Localization check: passed ({len(EXPECTED_LANGS)} languages, {len(source_keys)} keys each)."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
