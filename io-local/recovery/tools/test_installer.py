#!/usr/bin/env python3
"""The maker's installer over good and damaged packages. See installer.py for what is real and what is modelled.

The important results are the uncomfortable ones: the installer does NOT check the size or MD5 that the manifest
gives for the main program, and it switches the old program off before it has looked at the new one's first bytes.
A staged package must therefore be checked by us, in full, before the updater may run.
"""
import struct
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import boot2_check as boot2  # noqa: E402
import stock  # noqa: E402
from installer import FOLDER, Installer, blank_flash, package  # noqa: E402

UPDATER, WHY = stock.read("nuttx_ota.bin")
SECOND_CORE, WHY_SECOND = stock.read("nuttx_apc1.bin")
MAGIC = struct.pack("<I", boot2.MAGIC)
AP_NAME, AP_FILE, RUNTIME = "nuttx_ap.bin", f"{FOLDER}/nuttx_ap.bin", f"{FOLDER}/OtaRuntimeInfo.json"
# As in every maker's package: the first word is blank, the installer writes the magic itself, last.
PROGRAM = b"\xff" * 4 + bytes(12) + struct.pack("<HH", 0x4814, 0x4700) + bytes(range(256)) * 70


def with_magic(program):
    return MAGIC + program[4:]


@unittest.skipIf(UPDATER is None, WHY)
class InstallerTest(unittest.TestCase):
    def start(self, files, flash=None, **options):
        return Installer(UPDATER, blank_flash(UPDATER) if flash is None else flash, files, **options).run()

    def program(self, result):
        return result.soc.nor(boot2.APP, len(PROGRAM))

    def refused(self, result, code):
        self.assertEqual((result.outcome, result.code), ("stopped", code), result)
        self.assertIn("protected install stopped; keep recovery and package for repair", [t for _, _, t in result.log])

    # --- a good package ---
    def test_a_package_with_only_the_main_program_is_installed(self):
        result = self.start(package({AP_NAME: PROGRAM}))
        self.assertEqual(str(result), "restart")
        self.assertEqual(self.program(result), with_magic(PROGRAM))
        flag = result.soc.nor(boot2.FLAG, 0x40)
        self.assertEqual(struct.unpack_from("<II", flag, 0x20), (boot2.OTAV, boot2.PEND))
        self.assertEqual(struct.unpack_from("<I", flag, 0x38), (0,))
        self.assertIn(AP_FILE, result.files, "the package is kept")

    def test_order_the_old_program_goes_first_and_the_magic_comes_last(self):
        result = self.start(package({AP_NAME: PROGRAM}))
        flash = [o for o in result.operations if o[0] in ("erase", "program")]
        self.assertEqual(flash[0], ("program", boot2.APP, 4))
        self.assertEqual(flash[-1], ("program", boot2.APP, 4))

    def test_without_a_confirmation_it_starts_once_and_is_then_installed_again(self):
        result = self.start(package({AP_NAME: PROGRAM}))
        flash = bytearray(result.soc.flash)
        first = self.start(result.files, flash)
        self.assertEqual(first.outcome, "BOOT2 chose application")
        flash[boot2.FLAG:boot2.FLAG + 0x1000] = first.soc.nor(boot2.FLAG, 0x1000)
        second = self.start(result.files, flash)
        self.assertEqual(second.outcome, "restart")
        self.assertIn(("program", boot2.APP, 4), second.operations)

    def test_a_package_with_an_updater_goes_to_the_other_slot_and_takes_two_starts(self):
        result = self.start(package({AP_NAME: PROGRAM, "nuttx_ota.bin": UPDATER}))
        self.assertEqual(result.outcome, "restart into updater")
        self.assertEqual(result.soc.nor(0x0E_0000, len(UPDATER)), UPDATER)
        self.assertEqual(result.soc.nor32(0x18_0004), 0x5A5A_5A5A, "slot B is chosen")
        result = self.start(result.files, bytearray(result.soc.flash))
        self.assertEqual(result.outcome, "restart")
        self.assertEqual(self.program(result), with_magic(PROGRAM))

    def test_asked_for_by_boot_mode_bit_23_over_a_working_program(self):
        old = with_magic(PROGRAM[:-4] + b"old!")
        result = self.start(package({AP_NAME: PROGRAM}), blank_flash(UPDATER, old), boot_mode=boot2.STAY_IN_UPDATER)
        self.assertEqual(result.outcome, "restart")
        self.assertEqual(self.program(result), with_magic(PROGRAM))

    # --- damage the installer does NOT notice ---
    def test_a_main_program_cut_short_is_installed_and_would_be_started(self):
        for size in (4, 8191, 8192, len(PROGRAM) - 2):      # its last byte is FF, as erased flash
            with self.subTest(size=size):
                result = self.start({**package({AP_NAME: PROGRAM}), AP_FILE: PROGRAM[:size]})
                self.assertEqual(result.outcome, "restart")
                self.assertNotEqual(self.program(result), with_magic(PROGRAM))
                self.assertTrue(boot2.check(UPDATER, result.soc.nor(boot2.APP, 0x8000)).accepted)

    def test_a_wrong_checksum_is_not_noticed_for_the_main_program(self):
        damaged = bytearray(PROGRAM)
        damaged[9000] ^= 1
        for name, files in {"one bit of the program": {**package({AP_NAME: PROGRAM}), AP_FILE: bytes(damaged)},
                            "the MD5 in the manifest": package({AP_NAME: PROGRAM}, Md5="0" * 32)}.items():
            with self.subTest(name):
                self.assertEqual(self.start(files).outcome, "restart")

    def test_a_wrong_length_in_the_manifest_is_not_noticed_for_the_main_program(self):
        for size in (0, 100, 10 ** 8):
            with self.subTest(size=size):
                result = self.start(package({AP_NAME: PROGRAM}, Size=size))
                self.assertEqual(result.outcome, "restart")
                self.assertEqual(self.program(result), with_magic(PROGRAM), "the file's own length counts")

    # --- damage it notices only after it has switched the old program off ---
    def test_a_wrong_first_word_stops_the_install_with_the_old_program_already_dead(self):
        for head in (MAGIC, bytes(4), b"\xff\xff\xff\0"):
            with self.subTest(head=head.hex()):
                files = package({AP_NAME: head + PROGRAM[4:]})
                result = self.start(files, blank_flash(UPDATER, with_magic(PROGRAM)), boot_mode=boot2.STAY_IN_UPDATER)
                self.refused(result, 10)
                self.assertEqual(result.soc.nor32(boot2.APP), 0)
                self.assertFalse(boot2.check(UPDATER, self.program(result)).accepted)

    def test_an_empty_list_of_files_also_kills_the_old_program(self):
        files = package({AP_NAME: PROGRAM})
        files[f"{FOLDER}/OtaFileInfo.json"] = b"[]"
        result = self.start(files, blank_flash(UPDATER, with_magic(PROGRAM)), boot_mode=boot2.STAY_IN_UPDATER)
        self.refused(result, 11)
        self.assertEqual(result.soc.nor32(boot2.APP), 0)

    # --- damage it refuses before touching the flash ---
    def untouched(self, files, code):
        old = with_magic(PROGRAM)
        for flash, mode in ((None, 0), (blank_flash(UPDATER, old), boot2.STAY_IN_UPDATER)):
            result = self.start(dict(files), flash, boot_mode=mode)
            self.refused(result, code)
            self.assertEqual([o for o in result.operations if o[0] in ("erase", "program")], [])

    def test_refuses_a_main_program_of_less_than_four_bytes(self):
        for size in (0, 3):
            with self.subTest(size=size):
                self.untouched({**package({AP_NAME: PROGRAM}), AP_FILE: PROGRAM[:size]}, 10)

    def test_refuses_a_main_program_larger_than_its_area(self):
        self.untouched(package({AP_NAME: b"\xff" * 4 + bytes(boot2.APP_END - boot2.APP)}), 10)

    def test_refuses_missing_files_and_an_unreadable_manifest(self):
        whole = package({AP_NAME: PROGRAM})
        manifest = f"{FOLDER}/OtaFileInfo.json"
        self.untouched({k: v for k, v in whole.items() if k != AP_FILE}, 8)
        self.untouched({k: v for k, v in whole.items() if k != manifest}, 2)
        self.untouched({**whole, manifest: whole[manifest][:60]}, 4)
        self.untouched(package({AP_NAME: PROGRAM}, BurnMode=7), 6)

    def test_refuses_when_the_version_file_is_missing_or_unreadable(self):
        self.untouched(package({AP_NAME: PROGRAM}, version=None), 18)
        self.untouched(package({AP_NAME: PROGRAM}, version="abc"), 18)

    def test_an_empty_folder_stops_without_touching_the_program(self):
        self.untouched({}, 18)

    def test_files_for_the_nand_are_checked_by_size_and_md5(self):
        data = b"hello" * 3000
        modes = {"nand_x.bin": dict(BurnMode=3, BurnAddr="M", BurnPath="/mnt/nand_resource/x.bin")}
        files = package({AP_NAME: PROGRAM, "nand_x.bin": data}, modes)
        result = self.start(dict(files))
        self.assertEqual(result.outcome, "restart")
        self.assertEqual(result.files["/mnt/nand_resource/x.bin"], data)
        for damaged in (data[:-1] + b"?", data[:-1]):
            self.untouched({**files, f"{FOLDER}/nand_x.bin": damaged}, 8)

    # --- power cuts ---
    def test_a_power_cut_after_or_inside_any_change_still_ends_in_the_whole_program(self):
        whole = self.start(package({AP_NAME: PROGRAM}))
        for torn in (False, True):
            for cut in range(1, len(whole.operations) + 1):
                with self.subTest(cut=cut, torn=torn, at=whole.operations[cut - 1]):
                    flash, files = blank_flash(UPDATER), package({AP_NAME: PROGRAM})
                    result = self.start(files, flash, cut_after=cut, torn=torn)
                    self.assertEqual(result.outcome, "power cut")
                    for _ in range(3):
                        flash = bytearray(result.soc.flash)
                        result = self.start(files, flash)
                        if result.outcome == "BOOT2 chose application":
                            break
                        self.assertEqual(result.outcome, "restart", result)
                    self.assertEqual(result.outcome, "BOOT2 chose application")
                    self.assertEqual(self.program(result), with_magic(PROGRAM))

    def test_a_cut_while_the_version_file_is_rewritten_leaves_one_start_only(self):
        """Each run deletes and rewrites OtaRuntimeInfo.json at its end. Cut there, the new program starts once; if it
        does not confirm itself, the next run finds no version and stops for good."""
        whole = self.start(package({AP_NAME: PROGRAM}))
        for cut in [n for n, o in enumerate(whole.operations, 1) if o[0] in ("file delete", "file create")]:
            files = package({AP_NAME: PROGRAM})
            flash = bytearray(self.start(files, cut_after=cut).soc.flash)
            first = self.start(files, flash)
            self.assertEqual(first.outcome, "BOOT2 chose application")
            flash[boot2.FLAG:boot2.FLAG + 0x1000] = first.soc.nor(boot2.FLAG, 0x1000)
            self.refused(self.start(files, flash), 18)


@unittest.skipIf(UPDATER is None or SECOND_CORE is None, WHY or WHY_SECOND)
class WithTheSecondCoresImage(unittest.TestCase):
    """As on the glasses: stock's image for the second core still lies at 0xDE0000. With a main program that has its
    magic, the installer tells the layout from it and can do without the version file."""

    def flash(self):
        flash = blank_flash(UPDATER)
        flash[0xDE_0000:0xDE_0000 + len(SECOND_CORE)] = with_magic(SECOND_CORE)
        return flash

    def start(self, flash, files, cut=None):
        """One start. BOOT2 on its way to the application changes nothing but the flag."""
        result = Installer(UPDATER, flash, files, cut_after=cut).run()
        if result.outcome != "BOOT2 chose application":
            return result, bytearray(result.soc.flash)
        flash = bytearray(flash)
        flash[boot2.FLAG:boot2.FLAG + 0x1000] = result.soc.nor(boot2.FLAG, 0x1000)
        return result, flash

    def after_a_cut_at_the_end(self):
        """The version file is gone, the new program had its one start, and nobody confirmed it."""
        files = package({AP_NAME: PROGRAM})
        _, flash = self.start(self.flash(), files, cut=25)
        self.assertNotIn(RUNTIME, files)
        first, flash = self.start(flash, files)
        self.assertEqual(first.outcome, "BOOT2 chose application")
        return flash, files

    def test_a_cut_while_the_version_file_is_rewritten_does_no_harm(self):
        flash, files = self.after_a_cut_at_the_end()
        for wanted in ("restart", "BOOT2 chose application", "restart"):
            result, flash = self.start(flash, files)
            self.assertEqual(result.outcome, wanted)

    def test_a_second_cut_in_the_next_install_is_the_end(self):
        """The magic is gone and the version with it. Only a new package, or another program, helps then."""
        for cut in (1, 5, 20):
            flash, files = self.after_a_cut_at_the_end()
            _, flash = self.start(flash, files, cut)
            result, flash = self.start(flash, files)
            self.assertEqual((result.outcome, result.code), ("stopped", 18))
            self.assertFalse(boot2.check(UPDATER, bytes(flash[boot2.APP:boot2.APP + 0x8000])).accepted)

    def test_with_a_confirmed_program_it_never_comes_to_that(self):
        flash, files = self.after_a_cut_at_the_end()
        flash[boot2.FLAG + 0x24:boot2.FLAG + 0x28] = flash[boot2.FLAG + 0x38:boot2.FLAG + 0x3C] = b"\xff" * 4     # idle, as stock does
        for _ in range(3):
            result, flash = self.start(flash, files)
            self.assertEqual(result.outcome, "BOOT2 chose application")


if __name__ == "__main__":
    unittest.main()
