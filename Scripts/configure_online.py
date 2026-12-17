"""Carry over the verified server address from the user's configured 10.1 release."""
import hashlib
from pathlib import Path
import plistlib
import re
import sys
import zipfile

original, dest = map(Path, sys.argv[1:])
assert hashlib.sha256(original.read_bytes()).hexdigest() == "82f4d4597bb97c18394e1ad262f6659f41fbd6e804855e050e958d613ea4880e"
with zipfile.ZipFile(original) as old:
    server = plistlib.loads(old.read("Payload/BLUR.app/Info.plist"))["BLURRaceServer"]
assert re.fullmatch(r"wss://blur-private-online\.kiskavgorod\.workers\.dev/match/[a-zA-Z0-9_-]{32,100}", server)
plist = dest / "Info.plist"
info = plistlib.loads(plist.read_bytes())
info["BLURRaceServer"] = server
plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
(dest / "BLURRaceServer.txt").write_text(server)
