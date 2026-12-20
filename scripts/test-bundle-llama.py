#!/usr/bin/env python3
"""Offline regressions for Llama/pins.json and scripts/bundle-llama.py."""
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
SPEC = importlib.util.spec_from_file_location("bundle_llama", ROOT / "scripts/bundle-llama.py")
bundle_llama = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(bundle_llama)


class BundleLlamaTests(unittest.TestCase):
    def test_numeric_framework_version(self):
        self.assertEqual(bundle_llama.framework_version("b12847"), "12847")
        self.assertEqual(bundle_llama.framework_version("1.2.3"), "1.2.3")
        self.assertRegex(bundle_llama.framework_version(bundle_llama.ENGINE_VERSION), r"^[0-9]+([.][0-9]+){0,2}$")
        for invalid in ("b", "v123", "b123-rc", "1.2.3.4"):
            with self.assertRaises(ValueError):
                bundle_llama.framework_version(invalid)

    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.cache = Path(root.name)

    def limited(self, delay=None):
        headers = {} if delay is None else {"Retry-After": delay}
        error = urllib.error.HTTPError("https://example.invalid", 429, "Too Many Requests", headers, io.BytesIO())
        self.addCleanup(error.close)
        return error

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_limit_then_success_checks_bytes_and_offline_cache(self, open_url, sleep):
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w:gz") as tar:
            tar.addfile(tarfile.TarInfo(f"llama.cpp-{bundle_llama.ENGINE_REVISION}/test"))
        raw = archive.getvalue()
        pin = dict(bundle_llama.PINS["archive"], bytes=len(raw), sha256=hashlib.sha256(raw).hexdigest())
        open_url.side_effect = [self.limited("4"), io.BytesIO(raw)]
        with mock.patch.dict(bundle_llama.PINS, archive=pin):
            path = bundle_llama.fetch_source(self.cache)
            self.assertTrue((path / "test").is_file())
            self.assertEqual((self.cache / pin["name"]).read_bytes(), raw)
            self.assertEqual(bundle_llama.fetch_source(self.cache, offline=True), path)
        sleep.assert_called_once_with(4)
        self.assertEqual(open_url.call_args_list, [mock.call(pin["url"], timeout=180)] * 2)

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_limit_retries_are_bounded(self, open_url, sleep):
        open_url.side_effect = [self.limited(), self.limited("bad header"), self.limited()]
        with self.assertRaises(urllib.error.HTTPError):
            bundle_llama.fetch_source(self.cache)
        self.assertEqual(open_url.call_count, 3)
        self.assertEqual(sleep.call_args_list, [mock.call(15), mock.call(60)])
        self.assertFalse(list(self.cache.iterdir()))

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    @mock.patch("time.time", return_value=0)
    def test_observe_http_date_and_stop_when_budget_exhausted(self, clock, open_url, sleep):
        open_url.side_effect = [self.limited("Thu, 01 Jan 1970 00:01:00 GMT"), self.limited("40")]
        with self.assertRaises(urllib.error.HTTPError):
            bundle_llama.fetch_source(self.cache)
        self.assertEqual(open_url.call_count, 2)
        sleep.assert_called_once_with(60)

    @mock.patch("time.sleep")
    @mock.patch("urllib.request.urlopen")
    def test_no_retry_for_missing_offline_input_forbidden_or_bad_pin(self, open_url, sleep):
        with self.assertRaises(FileNotFoundError):
            bundle_llama.fetch_source(self.cache, offline=True)
        open_url.assert_not_called()
        forbidden = urllib.error.HTTPError("https://example.invalid", 403, "Forbidden", {}, io.BytesIO())
        self.addCleanup(forbidden.close)
        errors = [forbidden, self.limited("120"), self.limited("9" * 5000)]
        open_url.side_effect = errors + [io.BytesIO(b"wrong")]
        for error in errors:
            with self.assertRaises(urllib.error.HTTPError) as caught:
                bundle_llama.fetch_source(self.cache)
            self.assertIs(caught.exception, error)
        with self.assertRaisesRegex(ValueError, "pinned input differs"):
            bundle_llama.fetch_source(self.cache)
        self.assertEqual(open_url.call_count, 4)
        sleep.assert_not_called()
        self.assertFalse(list(self.cache.iterdir()))

    def test_pins_and_shim_exist(self) -> None:
        self.assertEqual(bundle_llama.PINS["engine"], "llama.cpp")
        self.assertEqual(bundle_llama.DEPLOYMENT_TARGET, "18.0")
        self.assertTrue(bundle_llama.SHIM_SOURCE.is_file())
        self.assertEqual(len(bundle_llama.PINS["archive"]["sha256"]), 64)
        self.assertGreater(bundle_llama.PINS["archive"]["bytes"], 1_000_000)

    def test_exports_cover_all_runtime_symbols(self) -> None:
        expected = {
            "zirmeto_llama_rt_open",
            "zirmeto_llama_rt_count_tokens",
            "zirmeto_llama_rt_complete",
            "zirmeto_llama_rt_cancel",
            "zirmeto_llama_rt_result_free",
            "zirmeto_llama_rt_close",
        }
        self.assertEqual(set(bundle_llama.EXPORTS), expected)

    def test_check_build_version_accepts_ios_18_and_rejects_higher(self) -> None:
        bundle_llama.check_build_version("ios-arm64", "platform IOS\nminos 18.0\nsdk 27.0\n")
        bundle_llama.check_build_version("ios-sim-arm64", "platform IOSSIMULATOR\nminos 18.0\nsdk 27.0\n")
        with self.assertRaises(ValueError):
            bundle_llama.check_build_version("ios-arm64", "platform IOS\nminos 26.0\nsdk 27.0\n")

    def test_verify_rejects_mismatched_digest(self) -> None:
        bad_pin = {
            "name": bundle_llama.SHIM_SOURCE.name,
            "bytes": bundle_llama.SHIM_SOURCE.stat().st_size,
            "sha256": "0" * 64,
        }
        with self.assertRaises(ValueError):
            bundle_llama.verify(bundle_llama.SHIM_SOURCE, bad_pin)


if __name__ == "__main__":
    unittest.main()
