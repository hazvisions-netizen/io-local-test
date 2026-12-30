#!/usr/bin/env python3
"""Would the maker's updater (BOOT2) start this image? Asks BOOT2's own code, in an emulator.

    IO_LOCAL_STOCK=<folder or zip> python -I boot2_check.py image.bin [--as-installed]

The image is placed at NOR 0x190000 and BOOT2 runs from its reset entry. ACCEPT means it jumped to 0x10190010.
BOOT2 looks at four bytes of the image and nothing else, so ACCEPT says nothing about whether the image works.
Exit code: 0 accepted, 1 refused, 2 could not tell.

Not run: clock and power-chip set-up, DMA set-up and the bodies of seven flash-driver calls and two small
copy/fill routines, which are replaced. The decision itself is the maker's code. Never tried on hardware.
"""
import argparse
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import stock  # noqa: E402
from soc import Soc  # noqa: E402

BOOT2, APP, APP_END, FLAG = 0x04_0000, 0x19_0000, 0xD5_0000, 0x18_8000
MAGIC = 0xBE57_EC1C
CODE = 0x10
BOOT_MODE = 0x4008_0038
STAY_IN_UPDATER = 1 << 23
OTAV, PEND, ROLL_BACK, ADOP, IDLE = 0x4F54_4156, 0x5045_4E44, 0x5242_4B21, 0x4144_4F50, 0xFFFF_FFFF


@dataclass
class Verdict:
    accepted: bool | None       # None: BOOT2 reached neither exit
    reason: str
    warnings: list
    soc: Soc
    flash_calls: list


def ota_flag(state=IDLE, attempts=IDLE):
    """The first bytes of the updater's own record at NOR 0x188000."""
    block = bytearray(b"\xff" * 0x1000)
    struct.pack_into("<III", block, 0x20, OTAV, state, IDLE)
    struct.pack_into("<I", block, 0x38, attempts)
    return bytes(block)


def explain(image, flag, boot_mode):
    """What we expect and why. Compared with what BOOT2 does, so a wrong idea of ours shows."""
    word = struct.unpack_from("<I", image)[0] if len(image) >= 4 else None
    if word != MAGIC:
        return False, "the image is empty or shorter than its magic word" if word is None else \
            f"the word at 0x190000 is {word:#010x}, not {MAGIC:#010x}"
    if boot_mode & STAY_IN_UPDATER:
        return False, "boot-mode bit 23 asks for the updater"
    magic, state = struct.unpack_from("<II", flag, 0x20) if flag else (IDLE, IDLE)
    attempts = struct.unpack_from("<I", flag, 0x38)[0] if flag else IDLE
    if magic == OTAV and state == ROLL_BACK:
        return False, "ota_flag asks for a roll-back"
    if magic == OTAV and state == PEND and attempts not in (0, IDLE):
        return False, f"an update trial is pending and has used {attempts} start(s)"
    return True, "the magic word is right and nothing asks for the updater"


def run_boot2(updater, image, flag=None, boot_mode=0):
    nor = [(BOOT2, updater), (APP, image)] + ([(FLAG, flag)] if flag else [])
    soc = Soc(nor, {BOOT_MODE: boot_mode, 0x4008_5044: 0xF, 0x4019_0204: 1 << 19})
    calls = []

    def read(s):
        _, source, target, size = s.args()
        s.uc.mem_write(target, s.nor(source, size))
        return 0

    def erase(s):
        _, start, size, _ = s.args()
        calls.append(("erase", start, size))
        s.erase(start, size)
        return 0

    def write(s):
        _, start, source, size = s.args()
        calls.append(("write", start, size))
        s.program(start, s.uc.mem_read(source, size))
        return 0

    base = 0x1000_0000 + BOOT2
    for offset, function in ((0x5FA0, lambda s: 1), (0x6028, lambda s: 0), (0x6068, lambda s: 0), (0x5FB0, lambda s: 0),
                             (0x6130, read), (0x60A8, erase), (0x6030, write)):
        soc.replace(base + offset, function)

    def copy(s):
        target, source, size = s.args(3)
        if size:
            s.uc.mem_write(target, bytes(s.uc.mem_read(source, size)))
            if target < 0x20_0000:
                s.fix_long_shifts(target, size)              # code moved to the fast memory

    def fill(s):
        target, value, size = s.args(3)
        if size:
            s.uc.mem_write(target, bytes([value & 0xFF]) * size)

    soc.replace(0x10_0000, copy)
    soc.replace(0x10_0018, fill)
    soc.fix_long_shifts(base, len(updater))
    soc.jump(base + 0x91E, base + 0x922)     # clock and power-chip set-up
    soc.jump(base + 0x916, base + 0x91A)     # DMA set-up
    soc.stop_at(0x1000_0000 + APP + CODE, "application")
    soc.stop_at(base + 0x3E, "updater")
    soc.run(base + 0x10)
    return soc, calls


def check(updater, image, flag=None, boot_mode=0):
    if len(image) > APP_END - APP:
        return Verdict(False, f"{len(image)} bytes do not fit the application area ({APP_END - APP})", [], None, [])
    soc, calls = run_boot2(updater, image, flag, boot_mode)
    accepted = {"application": True, "updater": False}.get(soc.stopped)
    expected, reason = explain(image, flag, boot_mode)
    if accepted is None:
        reason = f"BOOT2 reached neither exit: {soc.fault or 'ran out of steps'}"
    elif accepted != expected:
        reason = f"NOT EXPLAINED: BOOT2 {'accepts' if accepted else 'refuses'}, we expected otherwise because {reason}"
    warnings = []
    code = image[CODE:CODE + 4]
    if accepted and (len(code) < 4 or code in (b"\xff" * 4, bytes(4))):
        warnings.append("there is no code at +0x10: BOOT2 starts it anyway and the glasses would restart for ever")
    if accepted is False and image[:4] == b"\xff" * 4:
        warnings.append("the magic is blank, as in an update package: the installer writes it last (--as-installed)")
    return Verdict(accepted, reason, warnings, soc, calls)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("image", type=Path)
    parser.add_argument("--as-installed", action="store_true", help="put the magic in, as the installer does at its end")
    options = parser.parse_args()
    updater, why = stock.read("nuttx_ota.bin")
    if updater is None:
        print(f"CANNOT TELL: {why}")
        return 2
    image = options.image.read_bytes()
    if options.as_installed:
        image = struct.pack("<I", MAGIC) + image[4:]
    verdict = check(updater, image)
    print(f"{ {True: 'ACCEPT', False: 'REFUSE', None: 'CANNOT TELL'}[verdict.accepted]}: {verdict.reason}")
    for warning in verdict.warnings:
        print(f"  note: {warning}")
    return {True: 0, False: 1, None: 2}[verdict.accepted]


if __name__ == "__main__":
    sys.exit(main())
