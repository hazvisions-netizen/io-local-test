#!/usr/bin/env python3
"""BOOT2's own code deciding over accepted and refused images. See boot2_check.py for what is replaced."""
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import stock  # noqa: E402
import boot2_check as b  # noqa: E402

UPDATER, WHY = stock.read("nuttx_ota.bin")
MAGIC = struct.pack("<I", b.MAGIC)


def stub(magic=MAGIC, size=128):
    return magic + bytes(12) + struct.pack("<HH", 0x4814, 0x4700) + bytes(size - 20)


@unittest.skipIf(UPDATER is None, WHY)
class Boot2(unittest.TestCase):
    def verdict(self, accepted, image, **state):
        v = b.check(UPDATER, image, **state)
        self.assertEqual(v.accepted, accepted, v.reason)
        self.assertNotIn("NOT EXPLAINED", v.reason)
        self.assertEqual(v.soc.touched_unmapped, [])
        return v

    def test_accepts_a_stub_of_magic_and_code(self):
        self.verdict(True, stub())
        self.verdict(True, MAGIC + b"\x12\x34\x56\x78" * 3 + struct.pack("<HH", 0x4814, 0x4700))   # rest of header: anything

    def test_accepts_the_whole_stock_program_once_the_installer_has_put_the_magic_in(self):
        ap, why = stock.read("nuttx_ap.bin")
        if ap is None:
            self.skipTest(why)
        self.assertTrue(self.verdict(False, ap).warnings)
        self.verdict(True, MAGIC + ap[4:])

    def test_refuses_a_missing_cut_or_cleared_magic(self):
        for name, image in {"blank": stub(b"\xff" * 4), "programmed to zero": stub(bytes(4)), "empty file": b"",
                            "three bytes": MAGIC[:3], "swapped": stub(MAGIC[::-1])}.items():
            with self.subTest(name):
                self.verdict(False, image)

    def test_refuses_every_single_wrong_bit_of_the_magic(self):
        for bit in range(32):
            with self.subTest(bit=bit):
                self.verdict(False, stub(struct.pack("<I", b.MAGIC ^ 1 << bit)))

    def test_accepts_an_image_without_code_and_says_so(self):
        self.assertTrue(self.verdict(True, MAGIC).warnings)
        self.assertTrue(self.verdict(True, MAGIC + b"\xff" * 124).warnings)
        self.assertEqual(self.verdict(True, stub()).warnings, [])

    def test_ota_flag_states(self):
        for state, attempts, accepted in ((b.IDLE, 1, True), (0, 1, True), (b.ADOP, 1, True), (b.ROLL_BACK, 1, False),
                                          (b.PEND, 0, True), (b.PEND, b.IDLE, True), (b.PEND, 1, False)):
            with self.subTest(state=hex(state), attempts=attempts):
                v = self.verdict(accepted, stub(), flag=b.ota_flag(state, attempts))
                if state == b.PEND and accepted:
                    self.assertEqual(v.soc.nor32(b.FLAG + 0x38), 1, "the trial start is counted")
                else:
                    self.assertEqual(v.flash_calls, [], "BOOT2 wrote to the flash")

    def test_boot_mode_bits(self):
        self.verdict(False, stub(), boot_mode=b.STAY_IN_UPDATER)
        self.verdict(True, stub(), boot_mode=1 << 25 | 1 << 16 | 1 << 7)    # crash bits are not counted

    def test_refuses_an_image_that_does_not_fit(self):
        self.assertFalse(b.check(UPDATER, bytes(b.APP_END - b.APP + 1)).accepted)

    def test_command_line(self):
        with tempfile.TemporaryDirectory() as folder:
            image = Path(folder) / "image.bin"
            for data, extra, code, word in ((stub(), [], 0, "ACCEPT"), (stub(b"\xff" * 4), [], 1, "REFUSE"),
                                            (stub(b"\xff" * 4), ["--as-installed"], 0, "ACCEPT")):
                image.write_bytes(data)
                out = subprocess.run([sys.executable, "-I", b.__file__, str(image), *extra], capture_output=True, text=True)
                self.assertEqual((out.returncode, out.stdout.split(":")[0]), (code, word), out.stdout + out.stderr)


if __name__ == "__main__":
    unittest.main()
