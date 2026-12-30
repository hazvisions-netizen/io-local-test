#!/usr/bin/env python3
"""Every line of the glasses' log, coded by the firmware's own code and put together again by the
relay's, against the same line as plain text, byte for byte.

    test_log_codes.py [ELF]

Every `log_println!` of the firmware is taken from the source with its text as it is there, and
printed with several sets of values: once by Rust's own format!, and once coded and expanded.
With an ELF of a build that has the feature log-codes, its words are held against the source too.
Needs cargo and node; uses nothing from the network and does not touch the glasses.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import log_words

ROOT = Path(__file__).resolve().parents[2]
FIRMWARE = ROOT / "io-local/firmware"
WORK = FIRMWARE / "target/log-codes-test"
STRING = re.compile(r'"(?:[^"\\]|\\.)*"', re.S)
PLACE = re.compile(r"\{\{|\}\}|\{([^{}]*)\}")


def lines_of_the_source():
    """(file, line, the literal as written) of each log line that is coded."""
    found = []
    for path in sorted((FIRMWARE / "crates").rglob("src/**/*.rs")):
        if path.name == "tests.rs" or "desktop-sim" in str(path) or "log-words" in str(path):
            continue
        text = path.read_text("utf-8")
        for call in re.finditer(r"log_println!\s*\(\s*", text):
            line = text.count("\n", 0, call.start()) + 1
            before = text[text.rfind("\n", 0, call.start()) + 1:call.start()]
            if "//" in before or "macro_rules" in before:
                continue
            literal = STRING.match(text, call.end())
            assert literal, f"{path}:{line}: a log line whose text is not written out"
            found.append((str(path.relative_to(FIRMWARE)), line, literal.group()))
    return found


def values(spec: str, turn: int) -> str:
    """A value that this kind of place can print, another for each turn."""
    kind = spec.partition(":")[2]
    if "x" in kind or "X" in kind:
        if kind.endswith("?"):
            return ["[0u16, 0xBEEF]", "[1u16, 2]", "[0xFFFFu16, 0x10]", "[7u16, 8]"][turn]
        return ["0u32", "0xDEAD_BEEFu32", "0x7Fu32", "0x1234u32"][turn]
    if kind.endswith("?"):
        return ["Some(\"a\\nb\")", "[1u8, 2, 3]", "None::<u8>", "\"~abc123\""][turn]
    if "." in kind:
        return ["0.0f32", "-12.345f32", "3.999f32", "f32::NAN"][turn]
    if re.search(r"\d", kind):
        return ["0i32", "-7i32", "123456i32", "42i32"][turn]
    return ["-42i32", "\"\"", "\"two\\nlines, \u00b5T | ~\"", "\"x\""][turn]


def main() -> None:
    lines = lines_of_the_source()
    assert len(lines) > 300, len(lines)
    calls = []
    for path, at, literal in lines:
        specs = [m.group(1) for m in PLACE.finditer(literal[1:-1]) if m.group(1) is not None]
        for turn in range(4 if specs else 1):
            given = []
            for n, spec in enumerate(specs):
                name = spec.partition(":")[0]
                value = values(spec, (turn + n) % 4)
                given.append(f"{name} = {value}" if name and not name.isdigit() else value)
            args = "".join(", " + value for value in given)
            calls.append(f"    line!({json.dumps(f'{path}:{at}')}; {literal}{args});")
    source = """use std::fmt::Write;
fn sink(words: &'static [u8], args: std::fmt::Arguments<'_>) {
    KEPT.with(|kept| {
        let mut kept = kept.borrow_mut();
        let code = kept.len() as u16;
        let mut said = String::new();
        io_local_hal::uart::write_coded(&mut said, b"tst0ab", code, args).unwrap();
        kept.push((words.to_vec(), said));
    });
}
thread_local!(static KEPT: std::cell::RefCell<Vec<(Vec<u8>, String)>> = const { std::cell::RefCell::new(Vec::new()) });
fn hex(bytes: &[u8]) -> String { bytes.iter().fold(String::new(), |mut s, b| { let _ = write!(s, "{b:02x}"); s }) }
macro_rules! line {
    ($at:literal; $($arg:tt)*) => {
        io_local_log_words::coded!(sink; $($arg)*);
        let plain = format!($($arg)*) + "\\n";
        KEPT.with(|kept| {
            let kept = kept.borrow();
            let (words, said) = kept.last().unwrap();
            println!("{} {} {} {}", $at, hex(words), hex(said.as_bytes()), hex(plain.as_bytes()));
        });
    };
}
"""
    parts = [calls[i:i + 200] for i in range(0, len(calls), 200)]
    for n, part in enumerate(parts):
        source += f"fn part{n}() {{\n" + "\n".join(part) + "\n}\n"
    source += "fn main() {\n" + "".join(f"    part{n}();\n" for n in range(len(parts))) + "}\n"
    (WORK / "src").mkdir(parents=True, exist_ok=True)
    (WORK / "src/main.rs").write_text(source, "utf-8")
    (WORK / "Cargo.toml").write_text(f"""[package]
name = "log-codes-test"
version = "0.0.0"
edition = "2024"
[workspace]
[dependencies]
io-local-hal = {{ path = "{FIRMWARE}/crates/io-local-hal" }}
io-local-log-words = {{ path = "{FIRMWARE}/crates/io-local-log-words" }}
""", "utf-8")
    (WORK / "Cargo.lock").write_text((FIRMWARE / "Cargo.lock").read_text("utf-8"), "utf-8")
    env = {**os.environ, "CARGO_TARGET_DIR": str(WORK / "target")}
    out = subprocess.run(["cargo", "run", "-q", "--offline", "--target", "x86_64-unknown-linux-gnu"], cwd=WORK, env=env,
                         check=True, stdout=subprocess.PIPE).stdout.decode()
    rows = [row.split(" ") for row in out.splitlines()]
    assert len(rows) == len(calls)
    table = {f"{n:04x}": bytes.fromhex(words)[2:].decode("utf-8").split("\x1f") for n, (_, words, _, _) in enumerate(rows)}
    said = b"".join(bytes.fromhex(coded) for _, _, coded, _ in rows)
    plain = b"".join(bytes.fromhex(text) for *_, text in rows)
    for name, data in (("table.json", json.dumps(table).encode()), ("coded", said), ("plain", plain)):
        (WORK / name).write_bytes(data)
    subprocess.run(["node", "--input-type=module", "-e", """
import fs from "node:fs";
const { expandLog } = await import(process.argv[1]);
const table = JSON.parse(fs.readFileSync("table.json", "utf8"));
fs.writeFileSync("expanded", expandLog(fs.readFileSync("coded"), (id) => id === "tst0ab" ? table : null));
""", str(ROOT / "relay/glasses-log.mjs")], cwd=WORK, check=True)
    expanded = (WORK / "expanded").read_bytes()
    if expanded != plain:
        for got, want in zip(expanded.split(b"\n"), plain.split(b"\n")):
            assert got == want, (got, want)
        raise SystemExit("the logs differ in length")
    print(f"{len(lines)} log lines, {len(calls)} printed: the same bytes. {len(plain)} plain, {len(said)} coded")

    if len(sys.argv) > 1:
        _, words = log_words.words(log_words.section(Path(sys.argv[1]).read_bytes(), ".logtext"))
        ours = {"\x1f".join(pieces) for pieces in table.values()}
        other = [pieces for pieces in words.values() if "\x1f".join(pieces) not in ours]
        assert not other, other[:3]
        print(f"{len(words)} lines in the ELF, each one of the source")


if __name__ == "__main__":
    main()
