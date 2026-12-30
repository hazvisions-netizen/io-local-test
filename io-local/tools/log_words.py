#!/usr/bin/env python3
"""The words of the glasses' log, taken from a firmware ELF built with the feature log-codes.

    log_words.py ELF FOLDER [VERSION]

writes FOLDER/<the build's six letters>.json. The firmware logs a code and its values; the relay
(relay/glasses-log.mjs) puts the sentence together from this file. One file is one build: an
existing file with other words under the same name is never written over.
"""
import json
import struct
import sys
from pathlib import Path


def section(elf: bytes, name: str) -> bytes:
    if elf[:6] != b"\x7fELF\x01\x01":
        raise SystemExit("not a 32-bit little-endian ELF")
    at, = struct.unpack_from("<I", elf, 0x20)
    size, count, names = struct.unpack_from("<HHH", elf, 0x2E)
    heads = [struct.unpack_from("<10I", elf, at + size * i) for i in range(count)]
    strings = heads[names][4]
    for head in heads:
        start = strings + head[0]
        if elf[start:elf.index(b"\0", start)].decode() == name:
            if head[2] & 2:
                raise SystemExit(f"{name} is loaded on the glasses: the linker script lacks its rule")
            return elf[head[4]:head[4] + head[5]]
    raise SystemExit(f"no {name}: this build logs plain text")


def words(data: bytes) -> tuple[str, dict[str, list[str]]]:
    if len(data) > 0x10000:
        raise SystemExit("more words than a code of four figures can name")
    name = data[:6].decode("ascii")
    if len(name) != 6 or not (name.isalnum() and name == name.lower()):
        raise SystemExit("the build has no name for its words (IO_LOCAL_LOG_ID)")
    lines, at = {}, 6
    while at < len(data):
        size, = struct.unpack_from("<H", data, at)
        text = data[at + 2:at + 2 + size]
        if len(text) != size:
            raise SystemExit("the words are cut short")
        lines[f"{at:04x}"] = text.decode("utf-8").split("\x1f")
        at += 2 + size
    return name, lines


def main() -> None:
    elf, folder = Path(sys.argv[1]), Path(sys.argv[2])
    name, lines = words(section(elf.read_bytes(), ".logtext"))
    text = json.dumps({"id": name, "version": sys.argv[3] if len(sys.argv) > 3 else "", "lines": lines},
                      ensure_ascii=False, indent=0) + "\n"
    out = folder / f"{name}.json"
    if out.exists() and json.loads(out.read_text("utf-8"))["lines"] != lines:
        raise SystemExit(f"{out} has the words of another build: build again with another IO_LOCAL_LOG_ID")
    folder.mkdir(parents=True, exist_ok=True)
    out.write_text(text, "utf-8")
    print(f"{out}: {len(lines)} lines of the log")


if __name__ == "__main__":
    main()
