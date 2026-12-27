"""Regression coverage for the sample manifest generator."""

import hashlib
from pathlib import Path
import runpy
import tempfile
import unittest


build_manifest = runpy.run_path(
    str(Path(__file__).with_name("build-verified-sample-manifest.py"))
)["build_manifest"]


class SampleManifestTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.data = b"synthetic sample fixture"
        (self.root / "test sample.wav").write_bytes(self.data)
        self.record = {
            "id": "sample-01",
            "path": "test sample.wav",
            "provenance": "Synthetic test bytes",
            "redistribution_basis": "Owned test fixture",
        }

    def build(self, inventory):
        return build_manifest(inventory, self.root, "https://one.example/s", "https://two.example/s")

    def test_emits_verified_descriptor_with_same_path_on_both_hosts(self):
        result = self.build([self.record])
        audio = result["samples"]["sample-01"]["audio"]
        self.assertEqual(audio["sha256"], hashlib.sha256(self.data).hexdigest())
        self.assertEqual(audio["bytes"], len(self.data))
        self.assertEqual(audio["origins"], [
            "https://one.example/s/test%20sample.wav",
            "https://two.example/s/test%20sample.wav",
        ])

    def test_requires_review_and_unique_sample_ids(self):
        with self.assertRaisesRegex(ValueError, "redistribution_basis"):
            self.build([dict(self.record, redistribution_basis="")])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            self.build([self.record, self.record])

    def test_rejects_path_outside_inventory(self):
        with self.assertRaisesRegex(ValueError, "relative"):
            self.build([dict(self.record, path="../outside.wav")])


if __name__ == "__main__":
    unittest.main()
