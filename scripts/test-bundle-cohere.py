#!/usr/bin/env python3
"""Offline regressions for Cohere/pins.json and scripts/bundle-cohere.py patch pinning."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("bundle_cohere", ROOT / "scripts/bundle-cohere.py")
bundle_cohere = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(bundle_cohere)


class BundleCohereTests(unittest.TestCase):
    def test_framework_exports_every_symbol_loaded_by_the_bridge(self) -> None:
        import re

        source = (ROOT / "Sources/CCohereBridge/bridge.c").read_text()
        symbols = re.findall(r"LOAD_SYM\(\w+, (transcribe_\w+)\);", source)
        self.assertIn("transcribe_model_backend", symbols)
        self.assertEqual(set(symbols), set(bundle_cohere.EXPORTS))

    def test_pinned_alignment_metal_and_cpu_patches_verify(self) -> None:
        patches = bundle_cohere.verified_patches()
        names = [pin["name"] for _, pin in patches]
        self.assertEqual(names, [
            "transcribe-auto-cjk.patch",
            "transcribe-metal.patch",
            "transcribe-cpu-pool.patch",
            "transcribe-arm64.patch",
        ])
        for path, pin in patches:
            self.assertTrue(path.is_file())
            self.assertEqual(path.stat().st_size, pin["bytes"])
            self.assertEqual(bundle_cohere.digest(path), pin["sha256"])

    def test_source_stamp_changes_when_patch_pin_changes(self) -> None:
        original = bundle_cohere.source_stamp()
        saved = list(bundle_cohere.PATCHES)
        try:
            bundle_cohere.PATCHES = []
            unpatched = bundle_cohere.source_stamp()
            self.assertNotEqual(original, unpatched)
        finally:
            bundle_cohere.PATCHES = saved

    def test_verify_rejects_mismatched_patch_digest(self) -> None:
        patch_path = ROOT / "Cohere/transcribe-auto-cjk.patch"
        bad_pin = {
            "name": "transcribe-auto-cjk.patch",
            "bytes": patch_path.stat().st_size,
            "sha256": "0" * 64,
        }
        with self.assertRaises(ValueError):
            bundle_cohere.verify(patch_path, bad_pin)

    def test_samples_dir_requires_fleurs_en_and_jfk(self) -> None:
        import tempfile
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            samples = root / "samples"
            samples.mkdir()
            (samples / "fleurs-en.wav").write_bytes(b"RIFF")
            with mock.patch.object(bundle_cohere, "fetch_source", return_value=root):
                with self.assertRaises(FileNotFoundError):
                    bundle_cohere.samples_dir(root, offline=True)
                (samples / "jfk.wav").write_bytes(b"RIFF")
                self.assertEqual(bundle_cohere.samples_dir(root, offline=True), samples)


if __name__ == "__main__":
    unittest.main()
