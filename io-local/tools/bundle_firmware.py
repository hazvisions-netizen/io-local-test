#!/usr/bin/env python3
"""Put the last audited build of io-local into Lens, so that the app brings its own firmware.

Called by ios/bundle-firmware.sh, which ios/upload.sh calls. It writes three files to
ios/Lens/Resources/Firmware/, which git ignores: the payload, the boot switcher, and what Lens checks
them with. Never anything of RayNeo's, and never the whole package. If anything is not as it should be
it stops, and the folder is gone.

The checks are those of make_release.py, but for the signature: Apple signs the app these files are in.
"""
import argparse
import json
import os
import shutil
from pathlib import Path

import make_release as release

ROOT = release.ROOT
BUILT = release.HERE.parent / "firmware/target"
PAYLOAD, MUX, FACTS = "io-local-payload.bin", "io-local-mux.bin", "io-local-bundled.json"
need = release.need


def bundle(stock_zip, build, candidate, out):
    if out.exists():
        shutil.rmtree(out)
    for file in (build / PAYLOAD, build / MUX, build / "io-local-payload.json", candidate, candidate.with_name(candidate.stem + "-audit.json")):
        need(file.is_file(), f"{file} is not there. Run io-local/build-candidate.sh first")
    need(stock_zip.is_file(), f"RayNeo's file is not at {stock_zip}. It is only compared with; name it with STOCK_ZIP")
    mux, payload, version = release.audited(build, candidate)
    # What fills the io-local slot, not a package or an image: those hold RayNeo's firmware.
    slot = release.candidate_tool.IO_LOCAL_MAX
    need(len(payload) <= slot, f"the payload has {len(payload)} bytes and its slot {slot}: this is not the io-local part alone")
    need(payload[:4] == release.pack.IO_LOCAL_MAGIC.to_bytes(4, "little") and int.from_bytes(payload[8:12], "little") == len(payload),
         "the payload is not the io-local part alone")
    need(len(mux) <= release.pack.MUX_MAX_SIZE, "the boot switcher is too long")
    need(version.encode() in payload, f"the payload does not call itself {version}")
    # The audit once more, now, on the package as it lies there.
    audit = release.candidate_tool.audit(stock_zip, candidate)
    facts = {"format": 1, "version": version, "layout": release.LAYOUT, "audit": audit["offlineAudit"],
             **release.package_facts(stock_zip, mux, payload, candidate, audit)}
    files = {PAYLOAD: payload, MUX: mux, FACTS: (json.dumps(facts, indent=2) + "\n").encode()}
    release.check_private(files, release.private_names())
    shared = release.check_rayneo({name: files[name] for name in (PAYLOAD, MUX)}, stock_zip)
    out.mkdir(parents=True)
    for name, data in files.items():
        (out / name).write_bytes(data)
    return facts, shared


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--stock-zip", type=Path, default=os.environ.get("STOCK_ZIP") or Path.home() / ".hermes/work/rayneo-io-re/firmware/Strix-OS-1.0.8.22-original.zip")
    parser.add_argument("--build", type=Path, default=BUILT / "dual-10822")
    parser.add_argument("--candidate", type=Path, default=BUILT / "candidate/io-local-dual-1.0.8.22.zip")
    parser.add_argument("--out", type=Path, default=ROOT / "ios/Lens/Resources/Firmware")
    args = parser.parse_args()
    facts, shared = bundle(args.stock_zip, args.build, args.candidate, args.out)
    print(f"In Lens: {facts['version']}, {facts['payload']['size']} bytes, SHA-256 {facts['payload']['sha256']}")
    for name, (total, longest) in shared.items():
        print(f"{name}: at most {total} bytes in common with any one file of RayNeo's (hardware tables), {longest} in one piece")


if __name__ == "__main__":
    main()
