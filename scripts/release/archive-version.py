"""Print the Mos application version and build from a release archive."""

import json
import plistlib
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    plists = [name for name in archive.namelist()
              if name.endswith(".app/Contents/Info.plist") and not name.startswith("__MACOSX/")]
    if not plists:
        sys.exit("No application Info.plist in " + sys.argv[1])
    info = plistlib.loads(archive.read(min(plists, key=len)))
    print(json.dumps({"short": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"]}))
