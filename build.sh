#!/bin/bash
# ./build.sh         bản nội bộ, có sẵn mã Google trong private/ -> "Copy Drive.app"
# ./build.sh public  bản đưa lên GitHub, có mã Google nhưng không có mail riêng -> "dist/public/Copy Drive.app"
# ./build.sh test    chạy test với Google Drive giả
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-internal}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if [ "$MODE" = test ]; then
  swiftc -swift-version 5 Sources/Core.swift Tests/main.swift -o "$T/test" && "$T/test"; exit
fi
VERSION=${VERSION:-$(cat VERSION)}
UPDATE_URL=${UPDATE_URL:-https://github.com/$(cat REPO)/releases/latest/download/}
A="$T/Copy Drive.app"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources" "$T/i.iconset"
for arch in arm64 x86_64; do
  swiftc -swift-version 5 -O -parse-as-library -target $arch-apple-macos14.0 Sources/*.swift -o "$T/$arch"
done
lipo -create "$T/arm64" "$T/x86_64" -output "$A/Contents/MacOS/CopyDrive"
for pt in 16 32 128 256 512; do
  sips -z $pt $pt icon/AppIcon.png --out "$T/i.iconset/icon_${pt}x${pt}.png" >/dev/null
  sips -z $((pt*2)) $((pt*2)) icon/AppIcon.png --out "$T/i.iconset/icon_${pt}x${pt}@2x.png" >/dev/null
done
iconutil -c icns "$T/i.iconset" -o "$A/Contents/Resources/AppIcon.icns"
if [ -f private/oauth-client.json ]; then
  plutil -extract installed.client_id raw private/oauth-client.json >/dev/null || { echo "oauth-client.json không phải loại Desktop app"; exit 1; }
  install -m 644 private/oauth-client.json "$A/Contents/Resources/"; echo "Đã nhúng mã Google"
else echo "Chưa có private/oauth-client.json: app sẽ hỏi file JSON khi mở"; fi
if [ "$MODE" = public ]; then OUT="dist/public"
else
  OUT="${OUT:-.}"
  [ ! -f private/allowed-emails.txt ] || install -m 644 private/allowed-emails.txt "$A/Contents/Resources/"
fi
cat > "$A/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Copy Drive</string>
<key>CFBundleIdentifier</key><string>local.copydrive</string>
<key>CFBundleExecutable</key><string>CopyDrive</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>© 2026 Hải Trần. Giữ mọi quyền.</string>
<key>UpdateURL</key><string>$UPDATE_URL</string>
</dict></plist>
P
codesign --force --sign - "$A"
mkdir -p "$OUT"; rm -rf "$OUT/Copy Drive.app"; ditto "$A" "$OUT/Copy Drive.app"
echo "Xong: $OUT/Copy Drive.app ($VERSION)"
