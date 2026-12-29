#!/usr/bin/env bash
set -euo pipefail

python3 - "$1" "$(git describe --always --dirty)" <<'PY'
from pathlib import Path
import plistlib
import sys

info = Path(sys.argv[1]) / "Products/Applications/PadBridge.app/Info.plist"
with info.open("rb") as source:
    app = plistlib.load(source)
if sorted(app.get("UIDeviceFamily", [])) != [1, 2]:
    sys.exit("Expected one universal build for iPhone and iPad.")
if app.get("PadBridgeCommit") != sys.argv[2]:
    sys.exit("PadBridgeCommit does not match the intended Host revision.")
print(f"Verified iPhone + iPad, Host {sys.argv[2]}")
PY
