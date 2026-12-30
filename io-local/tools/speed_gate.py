"""The comparing half of speed_gate.sh: speed_gate.py ELF SPEED_LINES BASELINE [--raise]"""
import json
import struct
import sys

SLOWER = 1.15  # A page may take this much of what it took.
FLASH_GROWTH = 4096  # Bytes the payload may grow before the baseline is raised on purpose.
LEAST_FREE_RAM = 36_000  # Bytes between the last variable and the stack.
FLASH_ROOM = 0xBE000  # What the update slot holds (link-mux-10822.ld).


def sizes(path):
    """How many bytes of flash the payload takes, and how much RAM is left under the stack."""
    elf = open(path, "rb").read()
    assert elf[:6] == b"\x7fELF\x01\x01", "a 32-bit little-endian ELF file"
    offset, count = struct.unpack_from("<I", elf, 28)[0], struct.unpack_from("<H", elf, 44)[0]
    first, last, ram = 1 << 32, 0, 0
    for at in range(count):
        kind, _, virtual, physical, filed, held, _, _ = struct.unpack_from("<8I", elf, offset + at * 32)
        if kind != 1:
            continue
        if filed:
            first, last = min(first, physical), max(last, physical + filed)
        if 0x20100000 <= virtual < 0x20300000:
            ram = max(ram, virtual + held)
    return {"flash": last - first, "free_ram": 0x202D0000 - ram}


def speeds(path):
    pages = {}
    for line in open(path):
        # The test's own output may stand before the first one.
        words = line[line.find("SPEED "):].split()
        if "SPEED " in line and len(words) == 4:
            pages.setdefault(words[1], {})[words[2]] = int(words[3])
    return pages


def compare(now, before):
    """(is it all right, what to say) for each measure."""
    flash, was = now["flash"], before["flash"]
    yield flash <= min(was + FLASH_GROWTH, FLASH_ROOM), f"flash {flash} bytes, {flash - was:+} (at most {FLASH_GROWTH:+}), {FLASH_ROOM - flash} left"
    yield now["free_ram"] >= LEAST_FREE_RAM, f"free RAM {now['free_ram']} bytes, {now['free_ram'] - before['free_ram']:+} (at least {LEAST_FREE_RAM})"
    for name in sorted(before["pages"].keys() | now["pages"].keys()):
        page, old = now["pages"].get(name), before["pages"].get(name)
        if page is None:
            yield False, f"{name}: no longer measured"
            continue
        faults = []
        if page.get("allocations"):
            faults.append(f"{page['allocations']} allocations")
        if old is None:
            yield not faults, ", ".join([f"{name}: new, not in the baseline", *faults])
            continue
        # The count of instructions is the same each time; the time is not, but every computer has it.
        what = "instructions" if "instructions" in page and "instructions" in old else "ns"
        for less in ("overflows", "redraws"):
            if page.get(less, 0) > old.get(less, 0):
                faults.append(f"{less} {old.get(less, 0)} -> {page[less]}")
        if page[what] > old[what] * SLOWER:
            faults.append("slower")
        change = (page[what] / max(old[what], 1) - 1) * 100
        yield not faults, ", ".join([f"{name}: {page[what]} {what}, {change:+.1f}%", *faults])


def main():
    elf, lines, baseline = sys.argv[1:4]
    now = {**sizes(elf), "pages": speeds(lines)}
    if not now["pages"]:
        sys.exit("speed_gate: the benchmark said nothing")
    if "--raise" in sys.argv[4:]:
        with open(baseline, "w") as out:
            pages = ",\n".join(f"    {json.dumps(name)}: {json.dumps(page)}" for name, page in sorted(now["pages"].items()))
            out.write(f'{{\n  "flash": {now["flash"]},\n  "free_ram": {now["free_ram"]},\n  "pages": {{\n{pages}\n  }}\n}}\n')
        print(f"saved: flash {now['flash']}, free RAM {now['free_ram']}, {len(now['pages'])} measures")
        return
    said = list(compare(now, json.load(open(baseline))))
    for good, words in said:
        print("ok  " if good else "FAIL", words)
    bad = sum(not good for good, _ in said)
    if bad:
        sys.exit(f"speed_gate: {bad} of {len(said)} worse than the baseline. Mend it, or save the new state with --raise and say why.")
    print(f"speed_gate: all {len(said)} measures hold")


if __name__ == "__main__":
    main()
