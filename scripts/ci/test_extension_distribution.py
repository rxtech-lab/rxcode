import importlib.util
import io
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
