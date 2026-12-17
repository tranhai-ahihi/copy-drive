#!/bin/bash
# ./make-dmg.sh "đường dẫn/Copy Drive.app" file.dmg   DMG có sẵn lối tắt Applications để kéo app vào.
set -euo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ditto "$1" "$T/Copy Drive.app"; ln -s /Applications "$T/Applications"
hdiutil create -quiet -ov -volname "Copy Drive" -srcfolder "$T" -fs HFS+ -format UDZO "$2"
