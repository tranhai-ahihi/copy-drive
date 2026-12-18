#!/bin/bash
# ./release.sh 1.2 "Sửa lỗi ..."   đẩy bản mới lên GitHub; app của mọi người sẽ báo cập nhật.
set -euo pipefail
cd "$(dirname "$0")"
V="${1:?Thiếu số phiên bản, ví dụ: ./release.sh 1.2 \"Sửa lỗi\"}"; NOTES="${2:-Bản $V}"
[[ "$V" =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "Số phiên bản phải dạng 1.2"; exit 1; }
R=$(cat REPO)
./build.sh test
echo "$V" > VERSION
./build.sh public
./build.sh
P="dist/public"
# Bản công khai có mã Google để tải về là đăng nhập được, nhưng không có mail riêng.
# Code đẩy lên GitHub thì không được có mã Google hay file riêng.
[ "$(ls "$P/Copy Drive.app/Contents/Resources" | tr '\n' ' ')" = "AppIcon.icns oauth-client.json " ] || { echo "Bản công khai có file lạ, dừng."; exit 1; }
git add -A
if git ls-files | grep -E '^private/|oauth-client.*\.json|client_secret' || git grep --cached -nE 'GOCSPX-[A-Za-z0-9_-]{10}'; then echo "Có mã bí mật trong code, dừng."; exit 1; fi
rm -f "$P/CopyDrive.zip"
ditto -c -k --keepParent "$P/Copy Drive.app" "$P/CopyDrive.zip"
./make-dmg.sh "$P/Copy Drive.app" "$P/CopyDrive.dmg"
./make-dmg.sh "Copy Drive.app" "dist/Copy Drive - noi bo.dmg"
printf '{"version":"%s","sha256":"%s"}\n' "$V" "$(shasum -a 256 "$P/CopyDrive.zip" | cut -d' ' -f1)" > "$P/update.json"
git diff --cached --quiet || git commit -m "Bản $V" -m "$NOTES"
git push origin HEAD
gh release create "v$V" "$P/CopyDrive.zip" "$P/CopyDrive.dmg" "$P/update.json" --repo "$R" --target "$(git rev-parse HEAD)" --title "Copy Drive $V" --notes "$NOTES"
echo "Đã phát hành $V. Người mới cài thì gửi: dist/Copy Drive - noi bo.dmg"
