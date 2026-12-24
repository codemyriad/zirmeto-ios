#!/usr/bin/env python3
"""Compile the pinned shared offline model guide strings into native localization assets."""
import argparse
import hashlib
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
STRINGS_PIN = Path('contracts/shared-strings/UPSTREAM.json')
SOURCE = Path('Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/strings/strings.json')
OUTPUT = Path('Zirmeto/Resources/Strings/ModelGuide.xcstrings')
LOOKUP = Path('Zirmeto/Strings/ModelGuideCopy.swift')
LANGUAGES = ('en', 'it', 'fr', 'es', 'pt-BR', 'pt-PT')
PROPERTIES = {
    'models.guide.details': 'details',
    'models.guide.details.address': 'detailsAddress',
    'models.guide.details.checksum': 'detailsChecksum',
    'models.guide.details.credits': 'detailsCredits',
    'models.guide.details.installed': 'detailsInstalled',
    'models.guide.details.licence': 'detailsLicence',
    'models.guide.details.source': 'detailsSource',
    'models.guide.draft': 'draft',
    'models.guide.entry': 'entry',
    'models.guide.nano': 'nano',
    'models.guide.nano.languages': 'nanoLanguages',
    'models.guide.nano.offer': 'nanoOffer',
    'models.guide.nano.question': 'nanoQuestion',
    'models.guide.offline': 'offline',
    'models.guide.parakeet': 'parakeet',
    'models.guide.parakeet.languages': 'parakeetLanguages',
    'models.guide.ready.question': 'readyQuestion',
    'models.guide.ready.recordFirst': 'readyRecordFirst',
    'models.guide.refine': 'refine',
    'models.guide.remaining': 'remaining',
    'models.guide.search': 'search',
    'models.guide.search.question': 'searchQuestion',
    'models.guide.speakers.question': 'speakersQuestion',
    'models.guide.speech.question': 'speechQuestion',
    'models.guide.title': 'title',
    'models.guide.titles.question': 'titlesQuestion',
    'models.guide.voices': 'voices',
    'models.guide.wait': 'wait',
    'models.guide.wifi.question': 'wifiQuestion',
    'models.guide.words': 'words',
    'models.offer.guide.link': 'offerGuideLink',
    'models.selection.noAutoRouting': 'noAutoRouting',
    'models.status.downloaded': 'statusDownloaded',
    'models.status.downloading': 'statusDownloading',
    'models.status.inUse': 'statusInUse',
    'models.status.needsTellApart': 'statusNeedsTellApart',
    'models.status.notDownloaded': 'statusNotDownloaded',
    'models.status.offUntilTellApart': 'statusOffUntilTellApart',
    'models.tellSpeakersApart.description': 'tellSpeakersApartDescription',
}
IDS = set(PROPERTIES)


def outputs(root=ROOT):
    pin_path = root / STRINGS_PIN
    pin = json.loads(pin_path.read_text())
    if (pin.get('repository') != 'https://github.com/codemyriad/cassini-ux'
            or not re.fullmatch(r'[a-f0-9]{40}', pin.get('commit', ''))
            or pin.get('path') != 'strings/strings.json'
            or pin.get('vendored_path') != SOURCE.as_posix()):
        raise ValueError('Invalid immutable model guide string pin')
    source = root / SOURCE
    digest = hashlib.sha256(source.read_bytes()).hexdigest()
    if digest != pin.get('sha256'):
        raise ValueError('Model guide string pin/hash mismatch')
    entries = json.loads(source.read_text())['entries']
    selected = [entry for entry in entries if entry['id'] in IDS]
    if len(selected) != len(IDS) or {entry['id'] for entry in selected} != IDS:
        raise ValueError('Missing or duplicate model guide string IDs')
    strings = {}
    for entry in sorted(selected, key=lambda item: item['id']):
        if 'ios' not in entry.get('platforms', []):
            raise ValueError(f'Entry is not declared for iOS: {entry["id"]}')
        locales = {}
        for language in LANGUAGES:
            translation = entry if language == 'en' else entry['l10n'][language]
            value = entry['en'] if language == 'en' else translation['text']
            placeholders = set(re.findall(r'\{\w+\}', value))
            if (not isinstance(value, str) or not value.strip()
                    or re.search(r'%(?:\d+\$)?(?:lld|ld|d|@|f|s)', value)):
                raise ValueError(f'Placeholder drift: {entry["id"]} {language}')
            if placeholders != set(re.findall(r'\{\w+\}', entry['en'])):
                raise ValueError(f'Placeholder drift: {entry["id"]} {language}')
            if translation.get('plural'):
                raise ValueError(f'Unexpected plural requirement: {entry["id"]} {language}')
            locales[language] = {'stringUnit': {'state': 'translated', 'value': value}}
        strings[entry['id']] = {
            'comment': f'Generated from shared UX revision {pin["commit"]}, {entry["id"]}.',
            'extractionState': 'manual',
            'localizations': locales,
        }
    catalog = (json.dumps({'sourceLanguage': 'en', 'strings': strings, 'version': '1.0'},
                          ensure_ascii=False, indent=2) + '\n').encode()
    lines = [
        f'// Generated from shared UX revision {pin["commit"]}; do not edit.',
        'import Foundation',
        'import ZirmetoNotebook',
        '',
        '/// Shared offline model guide copy, resolved using the current app language.',
        'enum ModelGuideCopy {',
    ]
    for key, name in sorted(PROPERTIES.items()):
        lines += [
            f'    static var {name}: String {{',
            f'        String(localized: "{key}", table: "ModelGuide")',
            '    }',
        ]
    lines += [
        '',
        '    static func template(_ key: String, language: String = DefaultLabels.appLanguage, bundle: Bundle = .main) -> String {',
        '        let locale = Locale(identifier: language)',
        '        let selected = Bundle.preferredLocalizations(from: bundle.localizations,',
        '            forPreferences: [language.replacingOccurrences(of: "_", with: "-")]).first ?? "en"',
        '        let localized = bundle.path(forResource: selected, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle',
        '        switch key {',
    ]
    for key in sorted(IDS):
        lines += [
            f'        case "{key}":',
            f'            return String(localized: "{key}", table: "ModelGuide", bundle: localized, locale: locale)',
        ]
    lines += [
        '        default:',
        r'            preconditionFailure("Unknown shared model guide key: \(key)")',
        '        }',
        '    }',
        '}',
        '',
    ]
    return {OUTPUT: catalog, LOOKUP: '\n'.join(lines).encode()}


def check(root=ROOT):
    for path, expected in outputs(root).items():
        if not (root / path).exists() or (root / path).read_bytes() != expected:
            raise ValueError(f'Generated {path.name} drift; run scripts/generate-model-guide-strings.py')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='fail if generated outputs are out of date')
    args = parser.parse_args()
    if args.check:
        check()
        return
    for path, content in outputs().items():
        target = ROOT / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)


if __name__ == '__main__':
    main()
