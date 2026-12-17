#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Tests/game_pack.py
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
cp -R Tests/Fixture "$temp/input"
python3 - "$temp" <<'PY'
import sys
from pathlib import Path
from Scripts.game_pack import pack
root = Path(sys.argv[1])
(root / "input" / "test.bin").write_bytes(bytes(range(256))*256)
pack(root / "input", root / "release", 4096)
PY
python3 Scripts/catalog.py "$temp/release" game-v1 "$temp/catalog.json"
cc -pthread -c BLUR/Server.c -o "$temp/server.o"
swiftc -swift-version 6 -import-objc-header BLUR/Server.h BLUR/Library.swift BLUR/GameDownload.swift BLUR/Listener.swift BLUR/Session.swift Tests/InstallerTest.swift "$temp/server.o" -lz -o "$temp/check"
"$temp/check" "$temp"
diff -r "$temp/input" "$temp/staging"
