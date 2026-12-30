"""The maker's own LittleFS (compiled into the updater, 1.0.8.22), run in an emulator over a volume of ours.

    volume = Volume(updater, blocks)       blocks: {logical block: bytes}, changed in place
    volume.mount(); volume.read("ota/x"); volume.write("ota/y", b"..."); volume.remove(...); volume.stat(...)

Real: NuttX's littlefs file operations and all of LittleFS, with the settings the maker's code derives itself.
Modelled: the block device below it (`blocks`), the heap, the lock and the clock. Not covered: the NAND driver, its
error correction, and the maker's block replacement.
"""
import struct
import sys
from pathlib import Path

from unicorn.arm_const import UC_ARM_REG_LR, UC_ARM_REG_R0

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import boot2_check as boot2  # noqa: E402

PAGE, BLOCK, BLOCKS = 2048, 128 * 1024, 539
# struct mountpt_operations at 0x180135C8 in the updater's constants
TABLE = 0x1801_35C0
OPEN, CLOSE, READ, WRITE, BIND, UNLINK, STAT = 0, 1, 2, 3, 19, 22, 26
RETURNED, SCRATCH, HEAP, DATA = 0x2308_0000, 0x1870_0000, 0x1810_0000, 0x1840_0000
ERASE_CALL, READ_CALL, WRITE_CALL, IOCTL_CALL = (RETURNED + 0x100 + 0x10 * n for n in range(4))
DEVICE, INODE, HANDLE, MOUNT, FILE, FILE_INODE, NAME, GEOMETRY, STATUS = (SCRATCH + 0x200 * n for n in range(9))
READ_ONLY, WRITE_CREATE = 1, 2 | 4 | 0x20


class MakerError(OSError):
    pass


class Volume:
    def __init__(self, updater, blocks):
        self.blocks, self.heap, self.changes, self.said = blocks, HEAP, [], []
        self.cut_after = None
        self.soc, _ = boot2.run_boot2(updater, b"")
        assert self.soc.stopped == "updater"
        s, self.uc = self.soc, self.soc.uc
        zero = lambda _: 0
        for address, function in {
            0x1008_CC04: self.allocate, 0x1008_CC4C: self.allocate, 0x1008_CBF0: zero,          # malloc, zalloc, free
            0x100A_9828: self.allocate, 0x100A_9874: zero,                                    # path buffers
            0x1008_8E60: zero, 0x1008_8E84: zero, 0x1008_8ED0: zero, 0x1008_8FE8: zero,         # the lock
            0x1008_34FC: self.clock, 0x1008_C170: self.log,
            ERASE_CALL: self.erase, READ_CALL: self.read_pages, WRITE_CALL: self.write_pages, IOCTL_CALL: self.ioctl,
        }.items():
            s.replace(address, function)
        s.stop_at(0x1008_8AF0, "assertion")
        s.stop_at(RETURNED, "returned")
        self.uc.mem_write(RETURNED, b"\x00\xbf" * 0x400)
        self.uc.mem_write(RETURNED + 0x20, bytes.fromhex("80f30a88") + b"\x00\xbf")            # msr msplim, r0
        self.uc.reg_write(UC_ARM_REG_R0, 0)
        self.uc.emu_start(RETURNED + 0x20 | 1, RETURNED + 0x24)
        self.table = struct.unpack("<27I", self.uc.mem_read(TABLE, 108))
        # struct mtd_dev_s and an inode of type 7 (a raw flash device) that points to it
        self.uc.mem_write(DEVICE, struct.pack("<5I", ERASE_CALL | 1, READ_CALL | 1, WRITE_CALL | 1, 0, IOCTL_CALL | 1))
        self.uc.mem_write(INODE, bytes(14) + struct.pack("<HI", 7, DEVICE))

    # --- models ---
    def allocate(self, s):
        address = self.heap
        self.heap += (s.args()[0] + 15) & ~15
        self.uc.mem_write(address, bytes((s.args()[0] + 15) & ~15))
        assert self.heap < DATA
        return address

    def clock(self, s):
        self.uc.mem_write(s.args()[1], struct.pack("<QII", 1_798_000_000, 0, 0))
        return 0

    def log(self, s):
        raw = bytes(self.uc.mem_read(s.args()[1], 200)).split(b"\0")[0]
        self.said.append((raw.decode("latin1"), *s.args(6)[3:]))
        return 0

    def change(self, *what):
        self.changes.append(what)
        if self.cut_after is not None and len(self.changes) >= self.cut_after:
            self.soc.stopped = "power cut"
            self.uc.emu_stop()

    def erase(self, s):
        _, _, block, _, count = s.args(5)
        for n in range(block, block + count):
            self.blocks.pop(n, None)
        self.change("erase", block, count)
        return count

    def read_pages(self, s):
        _, _, start, _, count, target = s.args(6)
        for page in range(start, start + count):
            data = self.blocks.get(page // 64, b"")[page % 64 * PAGE:(page % 64 + 1) * PAGE]
            self.uc.mem_write(target + (page - start) * PAGE, bytes(data).ljust(PAGE, b"\xff"))
        return count

    def write_pages(self, s):
        _, _, start, _, count, source = s.args(6)
        for page in range(start, start + count):
            old = bytearray(self.blocks.get(page // 64, b"").ljust(BLOCK, b"\xff"))
            at = page % 64 * PAGE
            if old[at:at + PAGE] != b"\xff" * PAGE:
                raise AssertionError(f"page {page} was written twice without an erase")
            old[at:at + PAGE] = self.uc.mem_read(source + (page - start) * PAGE, PAGE)
            self.blocks[page // 64] = bytes(old)
        self.change("write", start, count)
        return count

    def ioctl(self, s):
        _, command, target, _ = s.args()
        if command == 0x601:
            self.uc.mem_write(target, struct.pack("<3I", PAGE, BLOCK, BLOCKS))
            return 0
        return -25

    # --- calls into the maker's code ---
    def call(self, function, *args):
        for index, value in enumerate(args):
            self.uc.reg_write(UC_ARM_REG_R0 + index, value & 0xFFFF_FFFF)
        self.uc.reg_write(UC_ARM_REG_LR, RETURNED | 1)
        self.soc.fault = None
        stopped = self.soc.run(function & ~1, limit=2_000_000_000, sp=0x202F_8000)
        if stopped == "power cut":
            raise MakerError(0, "power cut")
        if stopped != "returned":
            raise MakerError(0, f"{stopped or self.soc.fault or 'ran out of steps'} {self.said[-1:]}")
        value = self.uc.reg_read(UC_ARM_REG_R0)
        value -= (value >> 31) << 32
        if value < 0:
            raise MakerError(-value, f"the maker's code returned {value} {self.said[-1:]}")
        return value

    def name(self, text):
        self.uc.mem_write(NAME, text.encode() + b"\0")
        return NAME

    def mount(self):
        """Without the format options stock's start uses: a volume that is not right must show up as an error here."""
        self.heap = HEAP
        self.call(self.table[BIND], INODE, 0, HANDLE)
        handle = struct.unpack("<I", self.uc.mem_read(HANDLE, 4))[0]
        self.uc.mem_write(MOUNT, bytes(24) + struct.pack("<I", handle))
        # struct file: flags at 0, position at 8, inode at 16 (its private field at 24 is the mounted volume)
        self.uc.mem_write(FILE_INODE, bytes(24) + struct.pack("<I", handle))

    def opened(self, path, flags):
        self.uc.mem_write(FILE, struct.pack("<I", flags) + bytes(12) + struct.pack("<I", FILE_INODE) + bytes(64))
        self.call(self.table[OPEN], FILE, self.name(path), flags, 0o666)

    def size(self, path):
        self.call(self.table[STAT], MOUNT, self.name(path), STATUS)
        return struct.unpack("<Q", self.uc.mem_read(STATUS + 0x20, 8))[0]

    def mode(self, path):
        self.call(self.table[STAT], MOUNT, self.name(path), STATUS)
        return struct.unpack("<I", self.uc.mem_read(STATUS + 8, 4))[0]

    def read(self, path, step=0x10_0000):
        out = bytearray()
        self.opened(path, READ_ONLY)
        while count := self.call(self.table[READ], FILE, DATA, step):
            out += self.uc.mem_read(DATA, count)
        self.call(self.table[CLOSE], FILE)
        return bytes(out)

    def write(self, path, data):
        self.opened(path, WRITE_CREATE)
        self.uc.mem_write(DATA, data)
        self.call(self.table[WRITE], FILE, DATA, len(data))
        self.call(self.table[CLOSE], FILE)

    def remove(self, path):
        self.call(self.table[UNLINK], MOUNT, self.name(path))
