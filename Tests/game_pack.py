import hashlib
import json
from pathlib import Path
import runpy
import tempfile
import zlib

pack = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Scripts/game_pack.py"))["pack"]

with tempfile.TemporaryDirectory() as work:
    root = Path(work) / "game"
    root.mkdir()
    content = {"index.html": b"<html>test</html>", "assets/тест.bin": bytes(range(256))*100,
               "assets/end": b"", "test": b"x"*2048}
    for path, body in content.items():
        dest = root / path
        dest.parent.mkdir(exist_ok=True)
        dest.write_bytes(body)
    out = root.parent / "release"
    pack(root, out, 1024)
    manifest = json.loads((out / "manifest.json").read_bytes())
    assert manifest["version"] == 1 and len(manifest["parts"]) > 2
    files = {}
    for i, part in enumerate(manifest["parts"]):
        raw = (out / f"part-{i:04d}.z").read_bytes()
        assert len(raw) == part["size"]
        assert hashlib.sha256(raw).hexdigest() == part["sha256"]
        data = zlib.decompress(raw)
        assert len(data) <= 1024
        for record in part["records"]:
            path, start, length = record["path"], record["offset"], record["length"]
            assert start == len(files.get(path, b""))
            files[path] = files.get(path, b"") + data[:length]
            data = data[length:]
        assert not data
    assert files == content
    (root / "link").symlink_to(root / "test")
    try:
        pack(root, root.parent / "bad")
    except ValueError:
        pass
    else:
        raise AssertionError("Symlink accepted")
print("Game pack round trip and symlink rejection passed")
