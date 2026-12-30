"""Tests of bundle_firmware.py with a made-up stock file: python3 -B io-local/tools/test_bundle_firmware.py"""
import json
import struct
import unittest
from unittest import mock

import bundle_firmware as tool
import make_release as release
import test_make_release

CLEAN = b"io-local 261229.2155"


class Bundle(test_make_release.MakeRelease):
    # Only what sets up a build is wanted of it, not its tests.
    def bundle(self):
        self.out = self.at / "Firmware"
        self.out.mkdir(exist_ok=True)
        (self.out / "io-local-payload.bin").write_bytes(b"of the build before")
        return tool.bundle(self.stock, self.at, self.at / "whole.zip", self.out)

    def stops(self, words):
        with self.assertRaises(SystemExit) as stopped:
            self.bundle()
        self.assertIn(words, str(stopped.exception))
        self.assertFalse(self.out.exists(), "something was left for the app to take")

    def test_the_payload_itself_goes_in_and_nothing_else(self):
        built = self.build(CLEAN)
        facts, _ = self.bundle()
        self.assertEqual(sorted(p.name for p in self.out.iterdir()), ["io-local-bundled.json", "io-local-mux.bin", "io-local-payload.bin"])
        self.assertEqual((self.out / "io-local-payload.bin").read_bytes(), built)
        self.assertEqual((self.out / "io-local-mux.bin").read_bytes(), self.mux)
        self.assertEqual(json.loads((self.out / "io-local-bundled.json").read_text()), facts)
        self.assertEqual((facts["audit"], facts["version"]), ("PASS", CLEAN.decode()))
        self.assertEqual(facts["result"], release.piece((self.at / "whole.zip").read_bytes()))

    def test_no_build_or_one_without_a_passed_audit(self):
        self.stops("Run io-local/build-candidate.sh first")
        self.build(CLEAN)
        report = self.at / "whole-audit.json"
        text = json.loads(report.read_text())
        report.write_text(json.dumps({**text, "offlineAudit": "FAIL"}))
        self.stops("not the audited one")
        report.unlink()
        self.stops("Run io-local/build-candidate.sh first")
        self.build(CLEAN)
        (self.at / "io-local-payload.json").write_text("{\"version\": \"io-local 261229.9999\"}")
        self.stops("does not call itself")

    def test_another_payload_than_the_audited_one(self):
        self.build(CLEAN)
        payload = self.at / "io-local-payload.bin"
        payload.write_bytes(payload.read_bytes()[:-4] + b"abcd")
        self.stops("not from the audited package")

    def test_a_whole_package_or_image_is_not_the_io_local_part(self):
        self.build(CLEAN)
        whole = (self.at / "whole.zip").read_bytes()
        image = struct.pack("<I", release.pack.IO_LOCAL_MAGIC) + self.main[4:]
        for data, words in ((whole, "bytes and its slot 778240"), (image, "bytes and its slot 778240"), (whole[:5000], "not the io-local part alone")):
            with mock.patch.object(release, "audited", lambda *_: (self.mux, data, CLEAN.decode())):
                self.stops(words)

    def test_rayneos_bytes_and_private_names(self):
        self.build(CLEAN + self.main[5000:6100])
        self.stops("in common with RayNeo's nuttx_ap.bin")
        self.build(CLEAN + b" by Someone")
        self.stops("holds the user name")
        self.build(CLEAN + b"/home/dev/x.rs")
        self.stops("holds the path of a home folder")


for name in [n for n in dir(test_make_release.MakeRelease) if n.startswith("test_")]:
    if name not in vars(Bundle):
        setattr(Bundle, name, None)


def load_tests(loader, _tests, _pattern):
    return loader.loadTestsFromTestCase(Bundle)


if __name__ == "__main__":
    unittest.main()
