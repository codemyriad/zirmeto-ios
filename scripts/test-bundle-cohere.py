#!/usr/bin/env python3
"""Offline regressions for Cohere/pins.json and scripts/bundle-cohere.py patch pinning."""
import hashlib
import importlib.util
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest import mock
import urllib.error

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("bundle_cohere", ROOT / "scripts/bundle-cohere.py")
bundle_cohere = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(bundle_cohere)


class BundleCohereTests(unittest.TestCase):
    @staticmethod
    def failure(code, headers=None):
        return urllib.error.HTTPError("https://example.invalid", code, "Unavailable", headers or {}, io.BytesIO())

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_gateway_timeout_then_verified_archive_and_offline_reuse(self, request, sleep):
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w:gz") as tar:
            tar.addfile(tarfile.TarInfo(f"transcribe.cpp-{bundle_cohere.ENGINE_REVISION}/source"))
        data = archive.getvalue()
        pin = dict(bundle_cohere.PINS["archive"], bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        failure = self.failure(504)
        request.side_effect = [failure, io.BytesIO(data)]
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(bundle_cohere.PINS, archive=pin), \
                mock.patch.object(bundle_cohere, "verified_patches", return_value=[]):
            cache = Path(tmp)
            with self.assertRaises(FileNotFoundError):
                bundle_cohere.fetch_source(cache, offline=True)
            request.assert_not_called()
            source = bundle_cohere.fetch_source(cache)
            self.assertTrue((source / "source").is_file())
            self.assertEqual(source, bundle_cohere.fetch_source(cache, offline=True))
            self.assertTrue(failure.closed)
            self.assertEqual([call.args[0] for call in request.call_args_list], [pin["url"], pin["url"]])
            sleep.assert_called_once_with(3)

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_outage_and_server_delays_are_bounded(self, request, sleep):
        last = self.failure(504)
        request.side_effect = [self.failure(502), self.failure(503, {"Retry-After": "18"}), last]
        with self.assertRaises(urllib.error.HTTPError) as caught:
            bundle_cohere.open_archive("https://example.invalid")
        self.assertIs(caught.exception, last)
        self.assertEqual(request.call_count, 3)
        self.assertEqual(sleep.call_args_list, [mock.call(3), mock.call(18)])

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_no_retry_for_missing_source_long_wait_or_elapsed_budget(self, request, sleep):
        for error in [self.failure(404), self.failure(503, {"Retry-After": "31"}),
                      self.failure(503, {"Retry-After": "Fri, 31 Dec 2099 23:59:59 GMT"})]:
            request.side_effect = error
            with self.assertRaises(urllib.error.HTTPError) as caught:
                bundle_cohere.open_archive("https://example.invalid")
            self.assertIs(caught.exception, error)
        request.side_effect = self.failure(504)
        with mock.patch.object(bundle_cohere.time, "monotonic", side_effect=[0, 0, 178]):
            with self.assertRaises(urllib.error.HTTPError):
                bundle_cohere.open_archive("https://example.invalid")
        sleep.assert_not_called()

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_a_bad_response_is_never_retried_or_cached(self, request, sleep):
        for data in [b"too long", b"no"]:
            pin = dict(bundle_cohere.PINS["archive"], bytes=2, sha256=hashlib.sha256(b"ok").hexdigest())
            request.return_value = io.BytesIO(data)
            with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(bundle_cohere.PINS, archive=pin):
                with self.assertRaises(ValueError):
                    bundle_cohere.fetch_source(Path(tmp))
                self.assertEqual(list(Path(tmp).iterdir()), [])
        sleep.assert_not_called()
        self.assertEqual(request.call_count, 2)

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
