#!/usr/bin/env python3
"""The glasses' own check of a staged package (../package, Rust), over good and damaged NAND volumes.

The volumes are made by nand_package.py's builder, past its own checks. The code under test is the code meant for the
glasses, run here on the PC through io-local's block table and LittleFS readers. The NAND driver is not covered.
"""
import hashlib
import json
import random
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import boot2_check as boot2  # noqa: E402
import nand_package as nand  # noqa: E402
import stock  # noqa: E402
from installer import FOLDER, Installer, blank_flash  # noqa: E402
from maker_littlefs import Volume  # noqa: E402
from test_nand_package import READBACK, TABLE, block0, carry_out, logical_view  # noqa: E402

UPDATER, WHY = stock.read("nuttx_ota.bin")
STOCK, WHY_STOCK = stock.read("nuttx_ap.bin")
MAGIC = struct.pack("<I", boot2.MAGIC)
MAIN = b"\xff" * 4 + bytes(12) + struct.pack("<HH", 0x4814, 0x4700) + bytes(range(256)) * 1100
SECOND = b"\xff" * 4 + b"second core" * 700
SENSOR = bytes.fromhex("57be0600") + b"sensor" * 900
FILE = b"R" * 5000
IMAGES = {"nuttx_ap.bin": MAIN, "nuttx_bth.bin": SECOND, "pil_algo_vad_demo.dll": SENSOR}
MODES = {"pil_algo_vad_demo.dll": dict(BurnMode=2, BurnAddr="0x2830B000"),
         "nand_x.bin": dict(BurnMode=3, BurnAddr="M", BurnPath="/mnt/nand_resource/x.bin")}


def rows(files):
    return [{"Name": n, "Size": len(d), "Md5": hashlib.md5(d).hexdigest(), "BurnMode": 1, "BurnAddr": "0", "BurnPath": "",
             **MODES.get(n, {})} for n, d in files.items()]


def package(files=None, edit=None, manifest=None, version=b'{"OsVersion": "1.0.8.22"}', gone=()):
    """Files as staged, checked by nobody. `edit` changes the list of rows after it has been made from the files."""
    files = {**IMAGES, "nand_x.bin": FILE} if files is None else files
    listed = rows(files)
    if edit:
        listed = edit(listed) or listed
    out = {**files, "OtaFileInfo.json": json.dumps(listed, indent=2).encode() if manifest is None else manifest,
           "OtaRuntimeInfo.json": version}
    return {f"ota/{n}": d for n, d in out.items() if d is not None and n not in gone}


def known(files=None, updater="0"):
    images = {**IMAGES, **(files or {})}
    return ",".join(["1.0.8.22", updater, *(f"{n}:{len(d)}:{hashlib.md5(d).hexdigest()}" for n, d in images.items())])


def ask(chip, rules=None, damages=()):
    with tempfile.TemporaryDirectory() as folder:
        table = block0()
        pages = {n: table[n * nand.PAGE:(n + 1) * nand.PAGE] for n in range(64)}
        pages = {n: p for n, p in pages.items() if p.strip(b"\xff")} | chip
        at = Path(folder, "pages")
        at.write_bytes(b"".join(struct.pack("<I", n) + d for n, d in pages.items()))
        done = subprocess.run(["cargo", "run", "--offline", "--quiet", "--release", "--manifest-path", str(READBACK / "Cargo.toml"), "--",
                               "check", str(at), rules or known(), *damages], capture_output=True, text=True)
    assert done.returncode == 0, done.stderr
    lines = done.stdout.splitlines()
    assert len(lines) == 1 + len(damages)
    return lines


def on_chip(files):
    return carry_out(nand.build(files, TABLE).steps)


class Check(unittest.TestCase):
    def says(self, files, wanted, rules=None):
        line = ask(on_chip(files), rules)[0]
        self.assertTrue(line.startswith(wanted + " "), f"{line!r}, wanted {wanted!r}")

    def test_a_good_package(self):
        self.says(package(), f"right 4 {sum(map(len, IMAGES.values())) + len(FILE)}")
        self.says(package({"nuttx_ap.bin": MAIN}), f"right 1 {len(MAIN)}")

    def test_the_watchdog_is_fed_for_every_piece(self):
        alive = int(ask(on_chip(package({"nuttx_ap.bin": MAIN})))[0].split()[3])
        self.assertGreaterEqual(alive, len(MAIN) // 2048)

    def test_what_the_installer_left_behind_is_still_good(self):
        """The version file as the maker's installer rewrites it at its end (seen in installer.py)."""
        version = b'{"OsVersion":"1.0.8.22","OtaVersion":"","OtaMode":2,"OtaInstallResultCode":-3,"OtaInstallDurationMs":15}'
        self.says(package(version=version), "right 4")

    def test_size(self):
        for name, at in (("nuttx_ap.bin", 0), ("nuttx_bth.bin", 1), ("pil_algo_vad_demo.dll", 2), ("nand_x.bin", 3)):
            whole = {**IMAGES, "nand_x.bin": FILE}
            for data in (b"", whole[name][:3], whole[name][:-1], whole[name] + b"\xff"):
                with self.subTest(name, size=len(data)):
                    files = package()
                    files[f"ota/{name}"] = data
                    self.says(files, f"refused Length Some({at})")

    def test_sum(self):
        for at, name in enumerate([*IMAGES, "nand_x.bin"]):
            data = bytearray({**IMAGES, "nand_x.bin": FILE}[name])
            for byte in (4, len(data) // 2, len(data) - 1):
                with self.subTest(name, byte=byte):
                    changed = bytes(data[:byte]) + bytes([data[byte] ^ 1]) + bytes(data[byte + 1:])
                    self.says({**package(), f"ota/{name}": changed}, f"refused Sum Some({at})")

    def test_first_word(self):
        """Also when list and rules agree with the file: the installer would then switch the old program off and stop."""
        for at, name in enumerate(IMAGES):
            for head in (bytes(4), MAGIC, b"\xff\xff\xff\0"):
                images = {**IMAGES, name: head + IMAGES[name][4:]}
                with self.subTest(name, head=head.hex()):
                    self.says(package(images), f"refused FirstWord Some({at})", known(images))
        empty = {**IMAGES, "nuttx_bth.bin": b""}
        self.says(package(empty), "refused FirstWord Some(1)", known(empty))

    def test_missing(self):
        for at, name in enumerate([*IMAGES, "nand_x.bin"]):
            self.says(package(gone=[name]), f"refused Missing Some({at})")
        self.says(package(gone=["OtaFileInfo.json"]), "refused Manifest None")
        self.says(package(gone=["OtaRuntimeInfo.json"]), "refused NoVersion None")
        self.says({"other/file": b"x"}, "refused NoVersion None")

    def test_version(self):
        for version in (b"", b"{}", b'{"OsVersion": 1}', b'{"OsVersion": "1.0.8.22"', b"x" * 9000):
            self.says(package(version=version), "refused NoVersion None")
        for version in (b'{"OsVersion": "1.0.8.13"}', b'{"OsVersion": ""}'):
            self.says(package(version=version), "refused OtherVersion None")

    def test_list(self):
        whole = package()["ota/OtaFileInfo.json"]
        self.says(package(manifest=b"[]"), "refused EmptyList None")
        for manifest in (b"", b"{}", whole[:-2], whole + b"x", whole.replace(b'"Size"', b'"Length"', 1), b" " * 9000 + whole):
            self.says(package(manifest=manifest), "refused Manifest None")
        self.says(package({"nuttx_bth.bin": SECOND}), "refused NoMainProgram None")
        self.says(package(edit=lambda r: [*r, r[0]]), "refused Twice Some(4)")

    def test_only_the_makers_own_images(self):
        """A package that agrees with itself, as one of io-local's own updates does, is not stock."""
        self.says(package({"nuttx_ap.bin": MAIN + b"io-local"}), "refused NotStock Some(0)")
        self.says(package({"nuttx_ap.bin": MAIN, "nuttx_apc1.bin": SECOND}), "refused NotAllowed Some(1)")
        self.says(package(edit=lambda r: r[0].update(Md5="0" * 32)), "refused NotStock Some(0)")
        self.says(package(edit=lambda r: r[0].update(Size=5)), "refused NotStock Some(0)")

    def test_a_new_updater_only_when_it_is_asked_for(self):
        images = {**IMAGES, "nuttx_ota.bin": MAGIC + b"updater" * 500}
        self.says(package(images), "refused UpdaterInside Some(3)", known(images))
        self.says(package(images), "right 4", known(images, "1"))
        bad = {**images, "nuttx_ota.bin": bytes(3504)}
        self.says(package(bad), "refused FirstWord Some(3)", known(bad, "1"))

    def test_places(self):
        def change(at, **what):
            return package(edit=lambda r: r[at].update(what))
        for at, what in ((0, dict(BurnAddr="0x1000")), (0, dict(BurnPath="/mnt/x")), (0, dict(BurnMode=7)), (0, dict(BurnMode=3)),
                         (0, dict(BurnMode=2)), (2, dict(BurnAddr="0x28000000")), (2, dict(BurnMode=1)), (3, dict(BurnAddr="0")),
                         (3, dict(BurnPath="/mnt/nand_data/x")), (3, dict(BurnPath="/mnt/nand_resource/")), (3, dict(BurnPath="")),
                         (3, dict(BurnPath="/mnt/nand_resource/../nand_data/x")), (3, dict(Name="../x")), (3, dict(Name=""))):
            with self.subTest(at=at, **what):

                self.says(change(at, **what), f"refused NotAllowed Some({at})")

    def test_two_files_for_one_place(self):
        files = {**IMAGES, "nand_x.bin": FILE, "nand_y.bin": FILE}
        self.says(package(files, edit=lambda r: r[4].update(r[3] | {"Name": "nand_y.bin"})), "refused Twice Some(4)")


class Damage(unittest.TestCase):
    """Damage to the volume itself, not to what was put in it."""

    def test_no_turned_bit_gets_past(self):
        chip, chance = on_chip(package()), random.Random(1)
        heads = [p for p in chip if p % 64 == 0]
        damages = [f"{p}:{byte}:{bit}" for p in heads for byte in (0, 1, 2, 3, 4, 5, 7, 11) for bit in (0, 7)]
        damages += [f"{chance.choice(sorted(chip))}:{chance.randrange(2048)}:{chance.randrange(8)}" for _ in range(1500)]
        lines = ask(chip, damages=damages)
        for damage, line in zip(["none", *damages], lines):
            self.assertTrue(line.startswith("refused") or line.endswith(" same"), f"{damage}: {line}")
        refused = sum(line.startswith("refused") for line in lines)
        self.assertGreater(refused, 1000)
        self.assertLess(refused, len(lines), "a bit in the unused end of a block does no harm")

    def test_every_pointer_between_blocks_counts(self):
        """io-local's own reader does not use them all; the maker's may."""
        chip = on_chip(package({"nuttx_ap.bin": MAIN * 6}))
        blocks = sorted({p // 64 for p in chip})[-13:]
        rules = known({"nuttx_ap.bin": MAIN * 6})
        damages = [f"{b * 64}:{4 * i}:{bit}" for b in blocks for i in range(4) for bit in range(8)]
        for damage, line in zip(damages, ask(chip, rules, damages)[1:]):
            self.assertTrue(line.startswith("refused"), f"{damage}: {line}")

    def test_no_lost_page_gets_past(self):
        chip = on_chip(package())
        lines = ask(chip, damages=[f"-{p}" for p in chip])
        self.assertTrue(lines[0].startswith("right"))
        for page, line in zip(chip, lines[1:]):
            self.assertTrue(line.startswith("refused") or line.endswith(" same"), f"{page}: {line}")
        passed = {page // 64 for page, line in zip(chip, lines[1:]) if line.startswith("right")}
        self.assertEqual(len(passed), 4, "only the root and the folder have two copies")

    def test_cut_while_staging(self):
        steps, old = nand.build(package(), TABLE).steps, carry_out(nand.build({"ota/old": b"old" * 9000}, TABLE).steps)
        for cut in (0, 1, 2, 3, 50, len(steps) // 2, len(steps) - 2):
            self.assertTrue(ask(carry_out(steps[:cut], dict(old)))[0].startswith("refused"), cut)
        for cut in (len(steps) - 1, len(steps)):
            self.assertTrue(ask(carry_out(steps[:cut], dict(old)))[0].startswith("right"), cut)

    def test_an_empty_partition_and_no_block_table(self):
        self.assertTrue(ask({})[0].startswith("refused mount"))
        self.assertIn("block table", ask(on_chip(package()), damages=["2:0:0"])[1])


@unittest.skipIf(UPDATER is None, WHY)
class AgainstTheMakersInstaller(unittest.TestCase):
    """What our check lets through, the maker's installer installs; what it alone would have let through is named."""

    def install(self, files):
        view = Volume(UPDATER, logical_view(on_chip(files)))
        view.mount()
        read = {f"{FOLDER}/{p.removeprefix('ota/')}": view.read(p) for p in files}
        old = blank_flash(UPDATER, MAGIC + MAIN[4:-4] + b"old!")
        return Installer(UPDATER, old, read, boot_mode=boot2.STAY_IN_UPDATER).run()

    def test_what_is_right_is_installed(self):
        files = package({"nuttx_ap.bin": MAIN, "nand_x.bin": FILE})
        self.assertTrue(ask(on_chip(files))[0].startswith("right 2"))
        result = self.install(files)
        self.assertEqual(str(result), "restart")
        self.assertEqual(result.soc.nor(boot2.APP, len(MAIN)), MAGIC + MAIN[4:])
        after = {f"ota/{p.removeprefix(FOLDER + '/')}": d for p, d in result.files.items() if p.startswith(FOLDER + "/")}
        self.assertTrue(ask(on_chip(after))[0].startswith("right 2"), "and right again afterwards")

    def test_what_only_our_check_notices(self):
        good = package({"nuttx_ap.bin": MAIN})
        for name, files in {"cut short": {**good, "ota/nuttx_ap.bin": MAIN[:9000]},
                            "a changed byte": {**good, "ota/nuttx_ap.bin": MAIN[:9000] + b"?" + MAIN[9001:]}}.items():
            with self.subTest(name):
                self.assertEqual(self.install(files).outcome, "restart")
                self.assertTrue(ask(on_chip(files))[0].startswith("refused"))

    def test_the_installer_takes_any_updater_and_chooses_it(self):
        """The reason why the check refuses a package with an updater inside."""
        result = self.install(package({"nuttx_ap.bin": MAIN, "nuttx_ota.bin": bytes(5000)}))
        self.assertEqual(result.outcome, "restart into updater")
        self.assertEqual(result.soc.nor(0x0E_0000, 5000), bytes(5000))
        self.assertEqual(result.soc.nor32(0x18_0004), 0x5A5A_5A5A, "slot B is chosen")

    def test_a_wrong_second_image_also_kills_the_old_program(self):
        files = package({"nuttx_ap.bin": MAIN, "nuttx_bth.bin": bytes(4) + SECOND[4:]})
        result = self.install(files)
        self.assertEqual((result.outcome, result.code), ("stopped", 10))
        self.assertFalse(boot2.check(UPDATER, result.soc.nor(boot2.APP, 0x8000)).accepted)


@unittest.skipIf(STOCK is None, WHY_STOCK)
class RealStock(unittest.TestCase):
    def test_stocks_own_main_program(self):
        good = package({"nuttx_ap.bin": STOCK})
        self.assertTrue(ask(on_chip(good), "stock")[0].startswith("right 1 9472576 "))
        self.assertTrue(ask(on_chip(package({"nuttx_ap.bin": STOCK[:-4]})), "stock")[0].startswith("refused NotStock"))


if __name__ == "__main__":
    unittest.main()
