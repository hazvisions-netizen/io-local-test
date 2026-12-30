#!/usr/bin/env python3
"""Runs the maker's own installer (in the updater, 1.0.8.22) over a staged package, in an emulator.

    IO_LOCAL_STOCK=<folder or zip> python -I installer.py package.zip      what would it do with this package?

BOOT2 runs first and has to choose the updater; then the updater's `install_ota_files` runs, the maker's code.
Replaced by models: file calls (a dictionary of files, so NOT LittleFS or the NAND driver), the flash driver,
clock, heap, log output, the screen, and the reset. Kept: the manifest reader, every check, the order of erase,
program and verify, `ota_info`/`ota_flag` changes, and the decision to restart or stop.
Not covered: the rest of the updater's start (NuttX, mounting the NAND, the watchdog, the charger). Nothing here
has been tried on hardware.
"""
import argparse
import hashlib
import json
import re
import struct
import sys
import zipfile
from dataclasses import dataclass, field
from fractions import Fraction
from pathlib import Path

from unicorn.arm_const import (UC_ARM_REG_APSR, UC_ARM_REG_D0, UC_ARM_REG_FPSCR, UC_ARM_REG_LR, UC_ARM_REG_PC, UC_ARM_REG_R0,
                               UC_ARM_REG_S0, UC_ARM_REG_SP)

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import boot2_check as boot2  # noqa: E402
import stock  # noqa: E402

FOLDER = "/mnt/nand_data/ota"
MAIN = 0x100B_17D8
RETURNED = 0x2308_0000
HEAP, ERRNO = 0x1810_0000, 0x182F_0000
# Erase sizes as the updater's own geometry routine (0x100AA0) works them out: the main flash is two dies side by
# side, the second flash (at 0x28000000, sensor hub) is one. (block, sector, page)
GEOMETRY = {0: (0x1_0000, 0x2000, 0x200), 1: (0x8000, 0x1000, 0x100)}
SECOND, SECOND_SIZE = 0x2800_0000, 0x40_0000
ENOENT, EEXIST, ENOTDIR = 2, 17, 20
OTA_INFO = 0x18_0000


@dataclass
class Result:
    outcome: str            # "restart", "restart into updater", "stopped", "power cut", "lost"
    code: int | None = None
    reason: str = ""
    log: list = field(default_factory=list)
    operations: list = field(default_factory=list)      # flash and file changes, in order
    soc: object = None
    files: dict = field(default_factory=dict)

    def __str__(self):
        return f"{self.outcome}" + (f": code {self.code}, {self.reason}" if self.code else "")


def as_double(raw):
    return struct.unpack("<d", struct.pack("<Q", raw))[0]


class Installer:
    """One start of the glasses: `files` and `flash` are changed in place, as a real start would."""

    def __init__(self, updater, flash, files, boot_mode=0, cut_after=None, torn=False, second=None):
        self.torn, self.shadow = torn, None
        self.second = second if second is not None else bytearray(b"\xff" * SECOND_SIZE)
        self.files, self.directories = files, {"/mnt", "/mnt/nand_data", FOLDER, "/mnt/nand_ota", "/mnt/nand_resource",
                                               "/mnt/nand_resource_backup", "/mnt/nand_data/syslog"}
        for path in files:
            while path := path.rpartition("/")[0]:
                self.directories.add(path)
        self.open_files, self.next_fd, self.heap, self.clock = {}, 3, HEAP, 0
        self.log, self.operations, self.modules, self.cut_after = [], [], {}, cut_after
        self.cut = False
        self.updater, self.start_flash, self.boot_mode = updater, flash, boot_mode

    # --- small helpers ---
    def text(self, address):
        if not address:
            return ""
        out = bytearray()
        while chunk := bytes(self.uc.mem_read(address + len(out), 64)):
            end = chunk.find(b"\0")
            out += chunk if end < 0 else chunk[:end]
            if end >= 0:
                return out.decode("utf-8", "replace")

    def fail(self, number):
        self.uc.mem_write(ERRNO, struct.pack("<I", number))
        return -1

    def changed(self, *what):
        """Every lasting change passes here, so a power cut can fall right after any of them."""
        self.operations.append(what)
        if self.cut_after is not None and len(self.operations) == self.cut_after:
            self.cut = True
            if self.torn and what[0] in ("erase", "program"):     # only the first half reached the chip
                _, start, size = what
                chip = self.second if start >> 24 else self.soc
                half = (start & 0xFF_FFFF) + size // 2
                old = self.shadow[start][size // 2:]
                if start >> 24:
                    chip[half:half + len(old)] = old
                else:
                    chip.set_nor(half, old)
            self.soc.stopped = "power cut"
            self.uc.emu_stop()

    # --- log: the maker's own words are our best witness ---
    def message(self, s):
        level, _tag, _module, function = s.args()
        sp = self.uc.reg_read(UC_ARM_REG_SP)
        fmt = self.text(struct.unpack("<I", self.uc.mem_read(sp, 4))[0])
        at = sp + 4

        def argument(match):
            nonlocal at
            kind = match.group(0)
            if kind == "%%":
                return "%"
            wide = "ll" in kind
            if wide:
                at = at + 7 & ~7
            size = 8 if wide else 4
            raw = bytes(self.uc.mem_read(at, size))
            at += size
            if kind.endswith("s"):
                return self.text(struct.unpack("<I", raw)[0])
            value = int.from_bytes(raw, "little", signed=kind[-1] == "d")
            flags = re.sub(r"[lzh]", "", kind).replace("u", "d")
            return flags % value
        self.log.append((level, self.text(function), re.sub(r"%[-0-9.]*(?:ll|l|z|h)*[a-zA-Z%]", argument, fmt)))
        return 0

    # --- files ---
    def stat(self, path, target):
        path = path.rstrip("/")
        if path in self.files:
            mode, size = 0x81A4, len(self.files[path])
        elif path in self.directories:
            mode, size = 0x41ED, 0
        else:
            return self.fail(ENOENT)
        self.uc.mem_write(target, bytes(8) + struct.pack("<I", mode) + bytes(20) + struct.pack("<Q", size) + bytes(64))
        return 0

    def do_open(self, s):
        path, flags = self.text(s.args()[0]), s.args()[1]
        create, writing = flags & 4, flags & 2
        if path not in self.files:
            if not create:
                return self.fail(ENOENT)
            if path.rpartition("/")[0] not in self.directories:
                return self.fail(ENOENT)
        if writing and (create or flags & 0x20):
            self.files[path] = b""
            self.changed("file create", path)
        self.next_fd += 1
        self.open_files[self.next_fd] = [path, 0]
        return self.next_fd

    def do_read(self, s):
        fd, target, size, _ = s.args()
        entry = self.open_files[fd]
        data = self.files[entry[0]][entry[1]:entry[1] + size]
        if data:
            self.uc.mem_write(target, bytes(data))
        entry[1] += len(data)
        return len(data)

    def do_write(self, s):
        fd, source, size, _ = s.args()
        entry = self.open_files[fd]
        old, data = self.files[entry[0]], bytes(self.uc.mem_read(source, size))
        self.files[entry[0]] = old[:entry[1]] + data + old[entry[1] + size:]
        entry[1] += size
        self.changed("file write", entry[0], size)
        return size

    def do_seek(self, s):
        fd, _, low, high = s.args()
        whence = s.args(5)[4]
        offset = struct.unpack("<q", struct.pack("<II", low, high))[0]
        entry = self.open_files[fd]
        position = offset + {0: 0, 1: entry[1], 2: len(self.files[entry[0]])}[whence]
        if position < 0:
            position = self.fail(22)
        else:
            entry[1] = position
        self.uc.reg_write(UC_ARM_REG_R0 + 1, (position >> 32) & 0xFFFF_FFFF)
        return position

    def do_unlink(self, s):
        path = self.text(s.args()[0])
        if path not in self.files:
            return self.fail(ENOENT)
        del self.files[path]
        self.changed("file delete", path)
        return 0

    def do_rename(self, s):
        old, new = (self.text(a) for a in s.args(2))
        if old not in self.files:
            return self.fail(ENOENT)
        self.files[new] = self.files.pop(old)
        self.changed("file rename", old, new)
        return 0

    def do_mkdir(self, s):
        path = self.text(s.args()[0])
        if path in self.directories or path in self.files:
            return self.fail(EEXIST)
        self.directories.add(path)
        self.changed("folder create", path)
        return 0

    def do_rmdir(self, s):
        path = self.text(s.args()[0])
        if path not in self.directories:
            return self.fail(ENOENT)
        if any(p.startswith(path + "/") for p in (*self.files, *self.directories)):
            return self.fail(39)
        self.directories.discard(path)
        self.changed("folder delete", path)
        return 0

    def do_opendir(self, s):
        path = self.text(s.args()[0]).rstrip("/")
        if path not in self.directories:
            self.fail(ENOENT)
            return 0
        names = sorted({p[len(path) + 1:].split("/")[0] for p in (*self.files, *self.directories) if p.startswith(path + "/")})
        self.next_fd += 1
        handle = self.allocate(0x120)
        self.open_files[handle] = names
        return handle

    def do_readdir(self, s):
        handle = s.args()[0]
        if not self.open_files[handle]:
            return 0
        self.uc.mem_write(handle, b"\x01" + self.open_files[handle].pop(0).encode() + b"\0")
        return handle

    def do_close(self, s):
        self.open_files.pop(s.args()[0], None)
        return 0

    # --- memory and time ---
    def allocate(self, size):
        address = self.heap
        self.heap += (size + 15) & ~15
        assert self.heap < ERRNO, "the model's heap is used up"
        return address

    def do_realloc(self, s):
        old, size = s.args(2)
        new = self.allocate(size)
        if old:
            self.uc.mem_write(new, bytes(self.uc.mem_read(old, size)))
        return new

    def do_clock(self, s):
        self.clock += 1
        self.uc.mem_write(s.args()[1], struct.pack("<QII", 1000 + self.clock // 1000, self.clock % 1000 * 1_000_000, 0))
        return 0

    # --- flash driver ---
    def device(self, address):
        return 1 if address >> 24 == SECOND >> 24 else 0

    def do_geometry(self, s):
        for pointer, value in zip(s.args(5)[2:], GEOMETRY[s.args()[0]]):
            self.uc.mem_write(pointer, struct.pack("<I", value))
        return 0

    def do_register(self, s):
        module, _, start, size = s.args()
        self.modules[module] = (start, size)
        return 0

    def do_base(self, s):
        module, target = s.args(2)
        self.uc.mem_write(target, struct.pack("<I", self.modules[module][0]))
        return 0

    def do_device(self, s):
        module, target = s.args(2)
        self.uc.mem_write(target, bytes([self.device(self.modules[module][0])]))
        return 0

    def do_dual(self, s):
        module, dual, other = s.args(3)
        self.uc.mem_write(dual, struct.pack("<I", 1 - self.device(self.modules[module][0])))
        self.uc.mem_write(other, struct.pack("<I", 0))
        return 0

    def remember(self, address, size):
        """What a torn write would leave in its second half."""
        start = address & 0xFF_FFFF
        old = bytes(self.second[start:start + size]) if self.device(address) else self.soc.nor(start, size)
        self.shadow = {address & 0x0FFF_FFFF: old}

    def do_flash_read(self, s):
        _, address, target, size = s.args()
        start = address & 0xFF_FFFF
        self.uc.mem_write(target, bytes(self.second[start:start + size]) if self.device(address) else s.nor(start, size))
        return 0

    def do_flash_erase(self, s):
        _, address, size, _ = s.args()
        start, sector = address & 0xFF_FFFF, GEOMETRY[self.device(address)][1]
        assert start % sector == 0 and size % sector == 0, "erase not on a sector"
        self.remember(address, size)
        if self.device(address):
            self.second[start:start + size] = b"\xff" * size
        else:
            s.erase(start, size)
        self.changed("erase", address & 0x0FFF_FFFF, size)
        return 0

    def do_flash_write(self, s):
        _, address, source, size = s.args()
        start, data = address & 0xFF_FFFF, bytes(self.uc.mem_read(source, size))
        self.remember(address, size)
        if self.device(address):
            for index, byte in enumerate(data):
                self.second[start + index] &= byte
        else:
            s.program(start, data)
        self.changed("program", address & 0x0FFF_FFFF, size)
        return 0

    # --- double-precision instructions the emulator's core does not have ---
    def double_instruction(self, uc):
        pc = uc.reg_read(UC_ARM_REG_PC) & ~1
        high, low = struct.unpack("<HH", uc.mem_read(pc, 4))
        if high & 0xFF00 not in (0xEE00, 0xFE00) or low & 0x0F00 != 0x0B00:
            return False
        d = lambda n: UC_ARM_REG_D0 + n
        get, put = lambda n: as_double(uc.reg_read(d(n))), lambda n, v: uc.reg_write(d(n), struct.unpack("<Q", struct.pack("<d", v))[0])
        vd, vn, vm = low >> 12 | (high >> 6 & 1) << 4, high & 15 | (low >> 7 & 1) << 4, low & 15 | (low >> 5 & 1) << 4
        op, sub = high >> 4 & 0xB, low >> 6 & 1
        sd, sm = (low >> 12) << 1 | high >> 6 & 1, (low & 15) << 1 | low >> 5 & 1
        if high & 0xFF80 == 0xFE00 and not sub:                # VSEL: eq, vs, ge, gt
            flags = uc.reg_read(UC_ARM_REG_APSR) >> 28
            n, z, v = flags >> 3 & 1, flags >> 2 & 1, flags & 1
            put(vd, get(vn) if (z, v, n == v, not z and n == v)[high >> 4 & 3] else get(vm))
        elif high & 0xFF00 == 0xFE00:
            return False
        elif op == 2:
            put(vd, -(get(vn) * get(vm)) if sub else get(vn) * get(vm))
        elif op == 3:
            put(vd, get(vn) - get(vm) if sub else get(vn) + get(vm))
        elif op == 8 and not sub:
            put(vd, get(vn) / get(vm))
        elif op in (0, 1):
            product = get(vn) * get(vm) * (-1 if sub else 1)
            put(vd, (get(vd) if op == 0 else -get(vd)) + (product if op == 0 else -product))
        elif op in (9, 10):                                   # fused: one rounding only
            product = Fraction(get(vn)) * Fraction(get(vm)) * (-1 if sub else 1)
            put(vd, float((product if op == 10 else -product) + Fraction(get(vd)) * (1 if op == 10 else -1)))
        elif op == 0xB and sub:
            kind, wide = high & 15, low >> 7 & 1
            if kind == 0:
                put(vd, abs(get(vm))) if wide else put(vd, get(vm))
            elif kind == 1:
                put(vd, get(vm) ** 0.5 if wide else -get(vm))
            elif kind in (4, 5):
                a, b = get(vd), 0.0 if kind == 5 else get(vm)
                flags = 0x3 if a != a or b != b else 0x6 if a == b else 0x8 if a < b else 0x2
                uc.reg_write(UC_ARM_REG_FPSCR, uc.reg_read(UC_ARM_REG_FPSCR) & 0x0FFF_FFFF | flags << 28)
            elif kind == 8:
                raw = uc.reg_read(UC_ARM_REG_S0 + sm)
                put(vd, float(raw - (1 << 32) if wide and raw >> 31 else raw))
            elif kind in (12, 13):
                value = int(get(vm))
                low_end, top = (-(1 << 31), (1 << 31) - 1) if kind == 13 else (0, (1 << 32) - 1)
                uc.reg_write(UC_ARM_REG_S0 + sd, max(low_end, min(top, value)) & 0xFFFF_FFFF)
            else:
                return False
        elif op == 0xB:                                      # VMOV.F64 Dd, #constant
            constant = (high & 15) << 4 | low & 15
            exponent = (0x3FC if constant >> 6 & 1 else 0x400) | constant >> 4 & 3
            uc.reg_write(d(vd), (constant >> 7) << 63 | exponent << 52 | (constant & 15) << 48)
        else:
            return False
        uc.reg_write(UC_ARM_REG_PC, pc + 4 | 1)
        return True

    # --- running it ---
    def run(self):
        application = bytes(self.start_flash[boot2.APP:boot2.APP_END])
        flag = bytes(self.start_flash[boot2.FLAG:boot2.FLAG + 0x1000])
        self.soc, _ = boot2.run_boot2(self.updater, application, flag, self.boot_mode)
        if self.soc.stopped != "updater":
            return Result(f"BOOT2 chose {self.soc.stopped}", soc=self.soc, files=self.files)
        s, self.uc = self.soc, self.soc.uc
        kept = s.nor(boot2.FLAG, 0x1000)
        s.set_nor(0, bytes(self.start_flash))
        s.set_nor(boot2.FLAG, kept)

        others = s.missing_instruction
        s.missing_instruction = lambda: self.double_instruction(self.uc) or others()
        zero = lambda _: 0
        for address, function in {
            0x100B_2DB0: self.message, 0x1008_C170: zero, 0x1008_C14C: zero, 0x100B_2C8C: zero, 0x100B_2D64: zero,
            0x100A_E598: zero, 0x100A_8458: zero, 0x10_FAF0: zero, 0x10_E22C: zero, 0x10_E314: zero, 0x10_E2C8: zero,
            0x1008_CAD4: zero, 0x1008_CA94: zero,
            0x1008_34FC: self.do_clock, 0x1008_8B18: lambda _: ERRNO,
            0x1008_CC04: lambda x: self.allocate(x.args()[0]), 0x1008_CBF0: zero, 0x1008_CC28: self.do_realloc,
            0x1009_7974: lambda x: self.stat(self.text(x.args()[0]), x.args()[1]),
            0x1009_7992: lambda x: self.stat(self.text(x.args()[0]), x.args()[1]),
            0x100B_B302: lambda x: self.stat(self.open_files[x.args()[0]][0], x.args()[1]),
            0x1009_7008: self.do_open, 0x1009_7436: self.do_read, 0x1009_7B7C: self.do_write, 0x1009_7ECA: zero,
            0x1009_65C4: self.do_close, 0x1009_65E0: zero, 0x1009_7A88: self.do_unlink, 0x1009_6CFC: self.do_mkdir,
            0x1009_7450: self.do_rename, 0x1009_7714: self.do_rmdir, 0x100A_968E: self.do_opendir,
            0x100A_96EE: self.do_readdir, 0x100A_96C6: self.do_close, 0x1009_6CD0: self.do_seek,
            0x11_090C: lambda x: self.device(x.args()[0]), 0x10_0AA0: self.do_geometry, 0x11_0890: self.do_register, 0x11_0DD0: self.do_base,
            0x11_0E24: self.do_device, 0x11_0E74: lambda x: GEOMETRY[x.args()[0]][0], 0x11_0E80: lambda x: GEOMETRY[x.args()[0]][1], 0x11_0EF0: self.do_dual,
            0x11_0A88: self.do_flash_read, 0x11_0B9C: self.do_flash_erase, 0x11_0CA4: self.do_flash_write, 0x11_0FF0: zero,
        }.items():
            s.replace(address, function)
        # boot2_check already models the small driver calls used for ota_info and ota_flag; count them as changes here.
        self.watch_small_writes()
        s.stop_at(0x100A_9550, "restart into updater")
        s.stop_at(0x1008_3318, "restart")
        s.stop_at(RETURNED, "stopped")
        self.uc.mem_write(RETURNED, b"\x00\xbf\x00\xbf")
        # BOOT2 left its own small stack limit behind; the installer's thread has its own stack. msr msplim, r0
        self.uc.mem_write(RETURNED + 0x10, bytes.fromhex("80f30a88") + b"\x00\xbf")
        self.uc.reg_write(UC_ARM_REG_R0, 0)
        self.uc.emu_start(RETURNED + 0x10 | 1, RETURNED + 0x14)
        self.uc.reg_write(UC_ARM_REG_LR, RETURNED | 1)
        stopped = s.run(MAIN, limit=4_000_000_000, sp=0x202F_8000)
        if self.cut:
            stopped = "power cut"
        result = Result(stopped or "lost", None, "", self.log, self.operations, s, self.files)
        if not stopped:
            result.reason = s.fault or f"ran out of steps at {self.uc.reg_read(UC_ARM_REG_PC):#x}"
            result.code = -1
        for _, _, text in self.log:
            if match := re.match(r"install exception code=(\d+) reason=(.*) caller=", text):
                result.code, result.reason = int(match[1]), match[2]
                break
        return result

    def watch_small_writes(self):
        from unicorn import UC_HOOK_CODE
        base = 0x1000_0000 + boot2.BOOT2
        records = self.soc.nor(OTA_INFO, 0x1_0000)      # ota_info and ota_flag as they were before the call

        def note(kind):
            def hook(uc, *_):
                nonlocal records
                _, start, a, b = self.soc.args()
                size = a if kind == "erase" else b
                self.pending = (kind, start, size)
                self.shadow = {start: records[start - OTA_INFO:start - OTA_INFO + size]}
                records = self.soc.nor(OTA_INFO, 0x1_0000)
            return hook
        for offset, kind in ((0x60A8, "erase"), (0x6030, "program")):
            self.uc.hook_add(UC_HOOK_CODE, note(kind), begin=base + offset, end=base + offset)
        # The change is made by the replaced call; count it when its caller goes on.
        for address in self.returns_of_small_writes():
            self.uc.hook_add(UC_HOOK_CODE, lambda uc, *_: self.changed(*self.pending), begin=address, end=address)

    def returns_of_small_writes(self):
        """Where the updater continues after calling the small erase and program routines."""
        base, found = 0x1000_0000 + boot2.BOOT2, []
        for site in range(0x80, 0x400, 2):
            high, low = struct.unpack_from("<HH", self.updater, site)
            if high & 0xF800 != 0xF000 or low & 0xD000 != 0xD000:
                continue
            sign = high >> 10 & 1
            value = sign << 24 | (1 - (low >> 13 & 1 ^ sign)) << 23 | (1 - (low >> 11 & 1 ^ sign)) << 22 | (high & 0x3FF) << 12 | (low & 0x7FF) << 1
            if site + 4 + value - (sign << 25) in (0x60A8, 0x6030):
                found.append(base + site + 4)
        return found


def blank_flash(updater, application=b""):
    """The glasses' NOR with the updater in slot A and an application (its magic decides who starts)."""
    flash = bytearray(b"\xff" * 0x100_0000)
    flash[boot2.BOOT2:boot2.BOOT2 + len(updater)] = updater
    flash[boot2.APP:boot2.APP + len(application)] = application
    return flash


def package(images, modes=None, version="1.0.8.22", **changes):
    """Files of a staged package. `images`: name -> bytes. `changes`: field=value, on the first manifest row."""
    rows = [{"Name": name, "Size": len(data), "Md5": hashlib.md5(data).hexdigest(), "BurnMode": 1, "BurnAddr": "0", "BurnPath": "",
             **(modes or {}).get(name, {})} for name, data in images.items()]
    rows[0].update(changes)
    files = {f"{FOLDER}/{name}": data for name, data in images.items()}
    files[f"{FOLDER}/OtaFileInfo.json"] = json.dumps(rows, indent=2).encode()
    if version:
        files[f"{FOLDER}/OtaRuntimeInfo.json"] = json.dumps({"OsVersion": version}).encode()
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("package", type=Path, help="an update zip, or a folder with its files")
    parser.add_argument("--version", default="1.0.8.22", help="OsVersion to stage beside it; empty for none")
    parser.add_argument("--log", action="store_true", help="show everything the installer says")
    options = parser.parse_args()
    updater, why = stock.read("nuttx_ota.bin")
    if updater is None:
        print(f"CANNOT TELL: {why}")
        return 2
    if options.package.is_dir():
        members = {p.name: p.read_bytes() for p in options.package.iterdir() if p.is_file()}
    else:
        with zipfile.ZipFile(options.package) as archive:
            members = {name: archive.read(name) for name in archive.namelist()}
    files = {f"{FOLDER}/{name}": data for name, data in members.items()}
    if options.version:
        files.setdefault(f"{FOLDER}/OtaRuntimeInfo.json", json.dumps({"OsVersion": options.version}).encode())
    flash, second = blank_flash(updater), bytearray(b"\xff" * SECOND_SIZE)
    for start in range(1, 4):
        result = Installer(updater, flash, files, second=second).run()
        if options.log:
            print("\n".join(f"  {level} {function}: {text}" for level, function, text in result.log))
        print(f"start {start}: {result}")
        flash = bytearray(result.soc.flash)
        if result.outcome != "restart into updater":
            break
    return 0 if result.outcome == "restart" else 1


if __name__ == "__main__":
    sys.exit(main())
