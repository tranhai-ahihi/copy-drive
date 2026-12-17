import AppKit
import CryptoKit
import Foundation
import Security

/// File riêng (mã Google, mail được phép) nằm trong bản cài gửi nội bộ, không có trong bản tải từ GitHub.
/// Lần đầu mở, app chép ra Application Support để các bản cập nhật sau vẫn dùng được.
enum PrivateFiles {
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Copy Drive", isDirectory: true)

    static func read(_ name: String) -> Data? {
        let saved = dir.appendingPathComponent(name)
        if let bundled = Bundle.main.resourceURL.flatMap({ try? Data(contentsOf: $0.appendingPathComponent(name)) }) {
            if (try? Data(contentsOf: saved)) != bundled { try? write(bundled, to: saved) }
            return bundled
        }
        return try? Data(contentsOf: saved)
    }

    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw AppError("Không ghi được \(url.lastPathComponent).")
        }
    }
}

struct UpdateInfo: Decodable, Sendable, Equatable {
    var version: String
    var sha256: String
}

enum Updater {
    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    private static var base: URL? { (Bundle.main.infoDictionary?["UpdateURL"] as? String).flatMap(URL.init(string:)) }

    static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    /// nil = đang là bản mới nhất.
    static func check() async throws -> UpdateInfo? {
        guard let base else { return nil }
        var req = URLRequest(url: base.appendingPathComponent("update.json"))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (d, r) = try await URLSession.shared.data(for: req)
        try ok(r)
        let info = try JSONDecoder().decode(UpdateInfo.self, from: d)
        return isNewer(info.version, than: current) ? info : nil
    }

    /// Tải, kiểm tra, thay app tại chỗ. Xong thì gọi `relaunch()`.
    static func install(_ info: UpdateInfo) async throws {
        let app = Bundle.main.bundleURL
        let fm = FileManager.default
        guard let base else { return }
        guard !app.path.contains("/AppTranslocation/"), fm.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            throw AppError("Kéo Copy Drive vào thư mục Applications, mở lại từ đó rồi cập nhật.")
        }
        let (zip, r) = try await URLSession.shared.download(from: base.appendingPathComponent("CopyDrive.zip"))
        defer { try? fm.removeItem(at: zip) }
        try ok(r)
        let hash = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        guard hash == info.sha256 else { throw AppError("File cập nhật tải về bị hỏng. Thử lại.") }

        let tmp = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, tmp.path]
        try p.run()
        p.waitUntilExit()
        let new = tmp.appendingPathComponent("Copy Drive.app")
        guard p.terminationStatus == 0, let b = Bundle(url: new), b.bundleIdentifier == Bundle.main.bundleIdentifier,
              b.infoDictionary?["CFBundleShortVersionString"] as? String == info.version, intact(new) else {
            throw AppError("Bản cập nhật không hợp lệ, giữ nguyên bản cũ.")
        }
        _ = try fm.replaceItemAt(app, withItemAt: new)
    }

    static func relaunch() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"", "sh",
                       "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundleURL.path]
        try p.run()
    }

    private static func ok(_ r: URLResponse) throws {
        let code = (r as? HTTPURLResponse)?.statusCode ?? 200
        guard code == 200 else { throw AppError("GitHub trả về lỗi \(code).") }
    }
    private static func intact(_ url: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), nil) == errSecSuccess
    }
}
