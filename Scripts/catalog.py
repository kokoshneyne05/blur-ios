"""Generate the launcher update index from a verified game release."""
import hashlib
import json
import re
from pathlib import Path
import sys
import zlib


def make_catalog(package, tag, output):
    if not re.fullmatch(r"game-v[0-9]+", tag):
        raise ValueError("Invalid release tag")
    raw = (package / "manifest.json").read_bytes()
    manifest = json.loads(raw)
    hashes, offsets = {}, {}
    for i, part in enumerate(manifest["parts"]):
        data = (package / f"part-{i:04d}.z").read_bytes()
        if len(data) != part["size"] or hashlib.sha256(data).hexdigest() != part["sha256"]:
            raise ValueError(f"Corrupt part {i}")
        buf = memoryview(zlib.decompress(data))
        for record in part["records"]:
            name, length = record["path"], record["length"]
            if not 0 <= length <= len(buf) or offsets.get(name, 0) != record["offset"]:
                raise ValueError(name)
            hashes.setdefault(name, hashlib.sha256()).update(buf[:length])
            offsets[name] = record["offset"] + length
            buf = buf[length:]
        if buf:
            raise ValueError(f"Unclaimed bytes in part {i}")
    catalog = dict(tag=tag, manifestHash=hashlib.sha256(raw).hexdigest(),
                   files={name: h.hexdigest() for name, h in hashes.items()})
    output.write_text(json.dumps(catalog, indent=1, sort_keys=True) + "\n")
    print(f"{len(hashes)} files, {len(manifest['parts'])} parts")


if __name__ == "__main__":
    make_catalog(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
