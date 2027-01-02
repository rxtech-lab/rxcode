import importlib.util
import io
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError


spec = importlib.util.spec_from_file_location("distribution", Path(__file__).with_name("extension-distribution.py"))
distribution = importlib.util.module_from_spec(spec)
spec.loader.exec_module(distribution)
URL = "https://example.test/extensions/provider/download"


def failure(code):
    return HTTPError(URL, code, "Download failed", {}, io.BytesIO())


class ExtensionReleaseSelectionTests(unittest.TestCase):
    def setUp(self):
        repo = tempfile.TemporaryDirectory()
        self.addCleanup(repo.cleanup)
        self.root = Path(repo.name)
        root = patch.object(distribution, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)
        self.git("init", "-q")
        self.manifest("neon", "1.0.0")
        self.manifest("adapter/wan", "1.0.0")
        self.base = self.commit()

    def git(self, *args):
        return distribution.run("git", "-C", self.root, *args).decode().strip()

    def commit(self):
        self.git("add", ".")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.test",
                 "commit", "--no-gpg-sign", "-qm", "Fixture")
        return self.git("rev-parse", "HEAD")

    def manifest(self, folder, version, **fields):
        path = self.root / "Extensions" / folder / "extension.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        distribution.write(path, dict(fields, version=version))

    def test_sdk_and_provider_edits_without_new_versions_do_not_publish(self):
        sdk = self.root / "Packages/Sources/RxCodeExtensionSDK"
        sdk.mkdir(parents=True)
        (sdk / "PlanServices.swift").touch()
        (self.root / "Extensions/neon/Provider.swift").touch()
        self.manifest("neon", "1.0.0", name="Updated")
        self.commit()
        self.assertEqual(distribution.releases_since(self.base, distribution.EXTENSIONS), set())

    def test_new_and_bumped_versions_respect_adapter_paths_and_provider_filter(self):
        self.manifest("adapter/wan", "1.0.1")
        self.manifest("turso", "1.0.0")
        self.manifest("neon", "1.0.0", name="Updated")
        self.commit()
        self.assertEqual(distribution.releases_since(self.base, distribution.EXTENSIONS),
                         {"wan-video-adapter", "turso"})
        self.assertEqual(distribution.releases_since(self.base, {"neon", "turso"}), {"turso"})

    def test_missing_base_cannot_trigger_bulk_publication(self):
        self.assertEqual(distribution.releases_since("0" * 40, distribution.EXTENSIONS), set())
        with self.assertRaisesRegex(ValueError, "Invalid base commit"):
            distribution.releases_since("", distribution.EXTENSIONS)


class ExtensionSigningTests(unittest.TestCase):
    def test_invalid_signer_stops_before_notarization(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(distribution, "run") as run:
            workspace = Path(directory) / "provider"
            run.side_effect = [b"", ValueError("Invalid Developer ID")]
            with self.assertRaisesRegex(ValueError, "Invalid Developer ID"):
                distribution.package("cli", "neon", workspace, workspace / "output.zip",
                                     "Developer ID Application: Publisher (AB12CD34EF)")
            self.assertEqual(run.call_count, 2)
            run.assert_called_with("cli", "verify-developer-id", workspace / "Contributor.app")


class ExtensionDownloadTests(unittest.TestCase):
    def setUp(self):
        self.fetch = self.patch(distribution, "urlopen")
        self.sleep = self.patch(distribution.time, "sleep")

    def patch(self, target, name):
        mock = patch.object(target, name)
        self.addCleanup(mock.stop)
        return mock.start()

    def test_recovers_from_temporary_outage(self):
        response = self.fetch.return_value
        response.__enter__.return_value = response
        response.geturl.return_value = URL
        response.read.return_value = b"provider"
        self.fetch.side_effect = [failure(503), response]
        self.assertEqual(distribution.fetch(URL)[0], b"provider")
        self.assertEqual(self.fetch.call_count, 2)
        self.sleep.assert_called_once_with(1)

    def test_persistent_outage_stops_after_three_attempts(self):
        self.fetch.side_effect = [failure(code) for code in (502, 503, 504)]
        with self.assertRaises(HTTPError) as raised:
            distribution.fetch(URL)
        self.assertEqual(raised.exception.code, 504)
        self.assertEqual(self.sleep.call_count, 2)

    def test_missing_release_is_not_retried(self):
        self.fetch.side_effect = failure(404)
        with self.assertRaises(HTTPError):
            distribution.fetch(URL)
        self.sleep.assert_not_called()

    def test_validation_still_fails_after_recovery(self):
        response = self.fetch.return_value
        response.__enter__.return_value = response
        response.geturl.return_value = URL
        response.read.return_value = b"oversized"
        self.fetch.side_effect = [failure(503), response]
        with self.assertRaisesRegex(ValueError, "size limit"):
            distribution.fetch(URL, limit=4)
        self.assertEqual(self.fetch.call_count, 2)


if __name__ == "__main__":
    unittest.main()
