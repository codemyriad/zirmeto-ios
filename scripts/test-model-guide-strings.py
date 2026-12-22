#!/usr/bin/env python3
"""Verify generated offline model guide strings match the pinned shared catalog verbatim."""
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('gen_model_guide', ROOT / 'scripts/generate-model-guide-strings.py')
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)


def main():
    gen.check(ROOT)
    source_entries = {e['id']: e for e in json.loads((ROOT / gen.SOURCE).read_text())['entries']}
    catalog = json.loads((ROOT / gen.OUTPUT).read_text())['strings']
    assert set(catalog) == gen.IDS, 'Catalog key mismatch'
    for key in sorted(gen.IDS):
        entry = source_entries[key]
        locs = catalog[key]['localizations']
        for language in gen.LANGUAGES:
            expected = entry['en'] if language == 'en' else entry['l10n'][language]['text']
            actual = locs[language]['stringUnit']['value']
            assert actual == expected, f'{key} [{language}] drift: {actual!r} != {expected!r}'
    print('Model guide: verbatim six-language catalog verified')


if __name__ == '__main__':
    main()
