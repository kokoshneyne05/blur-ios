"""Publish only the non-secret Elena WSS origin; auth takes place on the device."""
from pathlib import Path
import plistlib
import sys

dest = Path(sys.argv[1])
origin = "wss://blur.abdm.dpdns.org"
plist = dest / "Info.plist"
info = plistlib.loads(plist.read_bytes())
info["BLURRaceServer"] = origin
plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
(dest / "BLURRaceServer.txt").write_text(origin, encoding="ascii")
