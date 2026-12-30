"""Where the tests find the owner's own copy of the maker's 1.0.8.22 files.

IO_LOCAL_STOCK names a folder or an update zip holding them. Nothing of the maker's is kept in this repo.
`nuttx_ota.bin` is the updater (BOOT2); `nuttx_ap.bin` is the stock main program,
`nuttx_apc1.bin` the second core's. All are pinned by hash,
because every address the emulator uses is for exactly these bytes.
"""
import hashlib
import os
import zipfile
from pathlib import Path

SHA256 = {
    "nuttx_ota.bin": "f8dfe4a6944adf7a1539592537686572402928744722a65b1369d940d5993da0",
    "nuttx_ap.bin": "d386a2853a879bdbe2086f39681e68757720584780d552fb86de8e217b9cd3d4",
    "nuttx_apc1.bin": "6bd0024a45055e4375a6c0f456ed2f206b7cf3b8f6e079ca7bc3ace14ab64ecd",
}
HELP = "set IO_LOCAL_STOCK to a folder or zip with the stock 1.0.8.22 {name}"


def read(name):
    """(bytes, None), or (None, why not)."""
    where = os.environ.get("IO_LOCAL_STOCK")
    if not where:
        return None, HELP.format(name=name)
    path = Path(where)
    try:
        if path.is_dir():
            data = (path / name).read_bytes()
        else:
            with zipfile.ZipFile(path) as archive:
                data = archive.read(name)
    except (OSError, KeyError, zipfile.BadZipFile) as error:
        return None, f"cannot read {name} from {path}: {error}"
    if name in SHA256 and hashlib.sha256(data).hexdigest() != SHA256[name]:
        return None, f"{name} in {path} is not the stock 1.0.8.22 one (wrong SHA-256)"
    return data, None
