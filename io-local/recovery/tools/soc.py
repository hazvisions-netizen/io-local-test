"""A Cortex-M with the glasses' memory map, for running the maker's updater or our own boot code in Unicorn.

The NOR contents are one buffer seen through both flash windows, so a write shows up in each. Peripherals are
plain registers that remember what was written; counters advance; a few "ready" registers read as ready. This
shows what the code decides, not that the real chip agrees.
"""
import ctypes
import functools
import struct

from unicorn import (UC_ARCH_ARM, UC_HOOK_CODE, UC_HOOK_INSN_INVALID, UC_HOOK_MEM_UNMAPPED, UC_MODE_MCLASS,
                     UC_MODE_THUMB, UC_PROT_EXEC, UC_PROT_READ, Uc, UcError)
from unicorn.arm_const import (UC_ARM_REG_APSR, UC_ARM_REG_LR, UC_ARM_REG_MSP, UC_ARM_REG_PC, UC_ARM_REG_R0, UC_ARM_REG_R1,
                               UC_ARM_REG_R2, UC_ARM_REG_R3, UC_ARM_REG_SP, UC_CPU_ARM_CORTEX_M33)

NOR_SIZE = 0x100_0000
ARGS = (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3)
COUNTERS = (0x4000_0288, 0x4008_0050, 0x4000_0050, 0x4000_0048)
READY = {0x4000_01AC: 0xFFFF_FFFF, 0x4008_0100: 0xFFFF_FFFF, 0x4000_00C8: 0xFFFF_FFFF, 0x4000_A00C: 0xFFFF_FFFF}


@functools.lru_cache(maxsize=8)
def long_shifts(code):
    words = struct.unpack(f"<{len(code) // 2}H", code[:len(code) & ~1])
    return [(2 * i, high, low) for i, (high, low) in enumerate(zip(words, words[1:]))
            if high & 0xFFF1 == 0xEA50 and (low & 0x810F == 0x010F and low >> 4 & 3 != 3 or low & 0x01DF == 0x010D)]


class Soc:
    def __init__(self, nor=(), registers=None):
        self.flash = (ctypes.c_ubyte * NOR_SIZE)()
        ctypes.memset(self.flash, 0xFF, NOR_SIZE)
        for offset, data in nor:
            self.set_nor(offset, data)
        self.uc = uc = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
        uc.ctl_set_cpu_model(UC_CPU_ARM_CORTEX_M33)
        uc.mem_map_ptr(0x1000_0000, NOR_SIZE, UC_PROT_READ | UC_PROT_EXEC, self.flash)
        uc.mem_map_ptr(0x3000_0000, NOR_SIZE, UC_PROT_READ, self.flash)
        for address, size in ((0x10_0000, 0x10_0000), (0x2010_0000, 0x20_0000), (0x2300_0000, 0x10_0000),
                              (0xE000_0000, 0x10_0000), (0x1800_0000, 0x80_0000), (0x3800_0000, 0x80_0000)):
            uc.mem_map(address, size)
        uc.mmio_map(0x4000_0000, 0x40_0000, self._read, 0x4000_0000, self._write, 0x4000_0000)
        uc.mmio_map(0x5000_0000, 0x20_0000, self._read, 0x5000_0000, self._write, 0x5000_0000)
        self.registers = dict(registers or {})
        self.writes, self.reads, self.fault, self.stopped, self.touched_unmapped = [], 0, None, None, []
        uc.hook_add(UC_HOOK_MEM_UNMAPPED, self._unmapped)
        uc.hook_add(UC_HOOK_INSN_INVALID, lambda *_: self.missing_instruction())

    def missing_instruction(self):
        """What a Cortex-M55 has and Unicorn's M33 lacks: low-overhead loops (DLS, WLS, LE), conditional select.

        tools/test_mux_10822.py has the same, but finds a register as R0 + n, which is wrong for lr: the
        maker's MD5 loop (`dls lr, lr`) then never ends.
        """
        uc = self.uc
        number = lambda n: UC_ARM_REG_LR if n == 14 else UC_ARM_REG_SP if n == 13 else UC_ARM_REG_R0 + n
        pc = uc.reg_read(UC_ARM_REG_PC) & ~1
        high, low = struct.unpack("<HH", uc.mem_read(pc, 4))
        offset = (low >> 1 & 0x3FF) << 2 | (low >> 11 & 1) << 1
        target = pc + 4
        if high & 0xFFF0 == 0xF040 and low == 0xE001:              # DLS lr, rn
            uc.reg_write(UC_ARM_REG_LR, uc.reg_read(number(high & 15)))
        elif high & 0xFFF0 == 0xF040 and low & 0xF001 == 0xC001:   # WLS lr, rn, label
            count = uc.reg_read(number(high & 15))
            if count:
                uc.reg_write(UC_ARM_REG_LR, count)
            else:
                target += offset
        elif high == 0xF02F and low & 0xF001 == 0xC001:            # LE label: a loop without a count
            target -= offset
        elif high == 0xF00F and low & 0xF001 == 0xC001:            # LE lr, label
            count = uc.reg_read(UC_ARM_REG_LR)
            if count > 1:
                uc.reg_write(UC_ARM_REG_LR, count - 1)
                target -= offset
        elif high & 0xFFF0 == 0xEA50 and low & 0xC000 == 0x8000:   # CSEL / CSINC / CSINV / CSNEG
            flags = uc.reg_read(UC_ARM_REG_APSR) >> 28
            n, z, c, v = (flags >> bit & 1 for bit in (3, 2, 1, 0))
            condition = low >> 4 & 15
            holds = [z, c, n, v, c and not z, n == v, n == v and not z, 1][condition >> 1]
            if condition & 1 and condition != 15:
                holds = not holds
            read = lambda r: 0 if r == 15 else uc.reg_read(number(r))
            other = read(low & 15)
            other = [other, other + 1, ~other, -other][low >> 12 & 3] & 0xFFFF_FFFF
            uc.reg_write(number(low >> 8 & 15), read(high & 15) if holds else other)
        else:
            self.fault = f"unsupported instruction {high:04x} {low:04x} at {pc:#x}"
            return False
        uc.reg_write(UC_ARM_REG_PC, target | 1)
        return True

    def fix_long_shifts(self, start, size, code=None):
        """LSLL, LSRL and ASRL (64-bit shifts, Cortex-M55) do not fault on Unicorn's M33: they quietly do something
        else. Find them in `size` bytes of code at `start` and do them here. `code`: what will be there later."""
        for at, high, low in long_shifts(code or bytes(self.uc.mem_read(start, size))):
            first, second = high & 15, (low >> 9 & 7) * 2 + 1
            count, kind = ((low >> 12 & 7) << 2 | low >> 6 & 3) or 32, low >> 4 & 3
            by_register = UC_ARM_REG_R0 + (low >> 12) if low & 15 == 13 else None    # LSLL, ASRL: a count below 0 turns it round

            def shift(uc, address, _size, how):
                low_register, high_register, count, kind, by_register = how
                if by_register is not None:
                    count = (uc.reg_read(by_register) & 0xFF ^ 0x80) - 0x80
                value = uc.reg_read(low_register) | uc.reg_read(high_register) << 32
                if kind == 2 and value >> 63:
                    value -= 1 << 64
                left = count if kind == 0 else -count
                value = value << left if left >= 0 else value >> -left
                uc.reg_write(low_register, value & 0xFFFF_FFFF)
                uc.reg_write(high_register, value >> 32 & 0xFFFF_FFFF)
                uc.reg_write(UC_ARM_REG_PC, address + 4 | 1)
            self.uc.hook_add(UC_HOOK_CODE, shift, (UC_ARM_REG_R0 + first, UC_ARM_REG_R0 + second, count, kind, by_register),
                             begin=start + at, end=start + at)

    def set_nor(self, offset, data):
        ctypes.memmove(ctypes.byref(self.flash, offset), bytes(data), len(data))

    def nor(self, offset, size):
        return ctypes.string_at(ctypes.byref(self.flash, offset), size)

    def nor32(self, offset):
        return struct.unpack_from("<I", self.flash, offset)[0]

    def program(self, offset, data):
        """A NOR program can only clear bits."""
        for index, byte in enumerate(data):
            self.flash[offset + index] &= byte

    def erase(self, offset, size):
        ctypes.memset(ctypes.byref(self.flash, offset), 0xFF, size)

    def _read(self, _uc, offset, _size, base):
        self.reads += 1
        return self.mmio_read(base + offset)

    def _write(self, uc, offset, _size, value, base):
        self.writes.append((base + offset, value))
        self.mmio_write(base + offset, value)

    def mmio_read(self, address):
        if address in COUNTERS:
            return self.reads * 50 & 0xFFFF_FFFF
        return READY.get(address, self.registers.get(address, 0))

    def mmio_write(self, address, value):
        self.registers[address] = value

    def _unmapped(self, uc, _access, address, _size, _value, _):
        self.touched_unmapped.append((address, uc.reg_read(UC_ARM_REG_PC)))
        self.fault = f"access to unmapped {address:#x} at pc={uc.reg_read(UC_ARM_REG_PC):#x}"
        return False

    def args(self, count=4):
        registers = [self.uc.reg_read(r) for r in ARGS[:min(count, 4)]]
        if count > 4:
            sp = self.uc.reg_read(UC_ARM_REG_SP)
            registers += struct.unpack(f"<{count - 4}I", self.uc.mem_read(sp, 4 * (count - 4)))
        return registers

    def replace(self, address, function):
        """Run `function(soc)` instead of the code at `address`, then return its value to the caller."""
        def hook(uc, *_):
            result = function(self)
            if result is not None:
                uc.reg_write(UC_ARM_REG_R0, result & 0xFFFF_FFFF)
            uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)
        self.uc.hook_add(UC_HOOK_CODE, hook, begin=address, end=address)

    def jump(self, address, target):
        self.uc.hook_add(UC_HOOK_CODE, lambda uc, *_: uc.reg_write(UC_ARM_REG_PC, target | 1), begin=address, end=address)

    def stop_at(self, address, name):
        def hook(uc, *_):
            self.stopped = name
            uc.emu_stop()
        self.uc.hook_add(UC_HOOK_CODE, hook, begin=address, end=address)

    def run(self, entry, limit=30_000_000, sp=0x2304_0000):
        self.stopped = None
        self.uc.reg_write(UC_ARM_REG_MSP, sp)
        try:
            self.uc.emu_start(entry | 1, 0, count=limit)
        except UcError as error:
            self.fault = f"{error} at pc={self.uc.reg_read(UC_ARM_REG_PC):#x} ({self.fault or 'no detail'})"
        return self.stopped
