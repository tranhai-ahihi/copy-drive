# Copy Drive

App macOS copy folder Google Drive sang Google Drive khác. Việc copy chạy trên máy chủ của Google, không tải file về máy.

Ý tưởng từ notebook Colab [Copy-Folder-Google-Drive-to-Google-Drive](https://github.com/nqthaivl/Copy-Folder-Google-Drive-to-Google-Drive); app này viết lại từ đầu bằng SwiftUI.

Đây là công cụ nội bộ của Eventus Production, chỉ nhận tài khoản `@eventusproduction.com`. Bản tải ở mục Releases (DMG và zip) không kèm mã Google nên chưa đăng nhập được ngay. Người trong công ty cài lần đầu thì xin DMG nội bộ, các lần sau app tự cập nhật.

## Cho người phát triển

Cần macOS 14 trở lên và Xcode.

- `./build.sh test`: chạy test với Google Drive giả.
- `./build.sh`: build app. Đặt OAuth client loại Desktop app vào `private/oauth-client.json` để nhúng sẵn.
- `./release.sh 1.2 "Nội dung thay đổi"`: phát hành bản mới.

Tên miền được phép nằm trong `AllowedAccounts` ở `Sources/Core.swift`. Mail lẻ ghi trong `private/allowed-emails.txt`, mỗi dòng một mail. Thư mục `private/` không đưa lên GitHub.

## Bản quyền

© 2026 Hải Trần. Giữ mọi quyền.
