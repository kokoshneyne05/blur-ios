"""Pack a reviewed HTML game directory for the BLUR iOS installer."""
import hashlib
import json
from pathlib import Path
import sys
import unicodedata
import zlib

LIMIT = 32 * 1024**2


def pack(root, output, limit=LIMIT):
    root = root.resolve(strict=True)
    if output.resolve().is_relative_to(root):
        raise ValueError("Output must be outside the game")
    output.mkdir(parents=True, exist_ok=False)
    parts, records, seen = [], [], set()
    buf = bytearray()

    def flush():
        data = zlib.compress(buf, 6)
        (output / f"part-{len(parts):04d}.z").write_bytes(data)
        parts.append(dict(sha256=hashlib.sha256(data).hexdigest(),
                          size=len(data), records=records.copy()))
        buf.clear()
        records.clear()

    for item in sorted(root.rglob("*")):
        name = item.relative_to(root).as_posix()
        key = unicodedata.normalize("NFC", name).casefold()
        if (item.is_symlink() or key in seen or "\\" in name or
                any(p.startswith(".") for p in Path(name).parts)):
            raise ValueError(f"Unsafe or ambiguous name: {name}")
        seen.add(key)
        if item.is_dir():
            continue
        if not item.is_file():
            raise ValueError(name)
        with item.open("rb") as src:
            offset = 0
            while True:
                data = src.read(limit - len(buf))
                if not data and offset:
                    break
                records.append(dict(path=name, offset=offset, length=len(data)))
                buf.extend(data)
                offset += len(data)
                if len(buf) == limit:
                    flush()
                if not data:
                    break
    if records:
        flush()
    if not any(n.endswith((".html", ".htm")) for n in seen):
        raise ValueError("Missing HTML entry point")
    if len(parts) > 999:
        raise ValueError("Too many release assets")
    manifest = json.dumps(dict(version=1, parts=parts), separators=(",", ":")).encode()
    if len(manifest) > 16 * 1024**2:
        raise ValueError("Manifest too large")
    (output / "manifest.json").write_bytes(manifest)


if __name__ == "__main__":
    pack(Path(sys.argv[1]), Path(sys.argv[2]))
