import AppKit
import CryptoKit
import Foundation
import Network
import Security

struct Credentials: Codable, Sendable {
    var clientId: String
    var clientSecret: String
    var refreshToken: String?

    /// Mã nhúng sẵn trong app lúc build (nếu có), để người dùng chỉ cần đăng nhập.
    static let bundled: Credentials? = PrivateFiles.read("oauth-client.json").flatMap { try? fromGoogleJSON($0) }

    /// Đọc file JSON tải từ Google Cloud (OAuth client loại "Desktop app").
    static func fromGoogleJSON(_ data: Data) throws -> Credentials {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError("File này không phải JSON.")
        }
        guard let c = root["installed"] as? [String: Any] else {
            throw AppError(root["web"] != nil
                ? "Client này là loại \"Web application\". Tạo lại, chọn loại \"Desktop app\"."
                : "Không phải file OAuth client của Google.")
        }
        guard let id = c["client_id"] as? String, let secret = c["client_secret"] as? String else {
            throw AppError("File JSON thiếu client_id hoặc client_secret.")
        }
        return Credentials(clientId: id, clientSecret: secret)
    }
}

/// Phiên đăng nhập lưu trong Keychain. App không có chữ ký Apple nên macOS coi mỗi bản là một app khác và
/// sẽ hỏi mật khẩu máy nếu bản mới đọc mục của bản cũ. Vì vậy mỗi bản có mục riêng; lúc cập nhật, bản cũ
/// chuyển phiên sang bản mới qua một file chỉ người dùng này đọc được, bản mới đọc xong xoá ngay.
enum Keychain {
    private static let handoffFile = PrivateFiles.dir.appendingPathComponent("handoff.json")

    static func handOff() throws {
        guard let c = load() else { return }
        try PrivateFiles.write(JSONEncoder().encode(c), to: handoffFile)
        clear()
    }
    static func receive() {
        guard let d = try? Data(contentsOf: handoffFile) else { return }
        try? FileManager.default.removeItem(at: handoffFile)
        if let c = try? JSONDecoder().decode(Credentials.self, from: d) { try? save(c) }
    }

    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                              kSecAttrService as String: "Copy Drive",
                                              kSecAttrAccount as String: "google-oauth-\(Updater.current)"]
    static func load() -> Credentials? {
        var q = base
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: d)
    }
    static func save(_ c: Credentials) throws {
        let d = try JSONEncoder().encode(c)
        var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: d] as CFDictionary)
        if status == errSecItemNotFound {
            var q = base
            q[kSecValueData as String] = d
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AppError("Không lưu được vào Keychain (mã \(status)).") }
    }
    static func clear() { SecItemDelete(base as CFDictionary) }
}

actor TokenSource {
    private let creds: Credentials
    private var access: String?
    private var expires = Date.distantPast
    private var refreshing: Task<OAuth.Tokens, Error>?

    init(_ creds: Credentials) { self.creds = creds }

    func token(force: Bool) async throws -> String {
        if !force, let access, expires > Date() { return access }
        let task = refreshing ?? Task { try await OAuth.refresh(creds) }
        refreshing = task
        defer { refreshing = nil }
        let t = try await task.value
        access = t.access_token
        expires = Date().addingTimeInterval(Double(t.expires_in) - 120)
        return t.access_token
    }
}

enum OAuth {
    struct Tokens: Decodable, Sendable { var access_token: String; var expires_in: Int; var refresh_token: String?; var scope: String? }
    static let scope = "https://www.googleapis.com/auth/drive"

    static func refresh(_ c: Credentials) async throws -> Tokens {
        guard let r = c.refreshToken else { throw AppError("Chưa đăng nhập Google.") }
        return try await post(["client_id": c.clientId, "client_secret": c.clientSecret,
                               "refresh_token": r, "grant_type": "refresh_token"])
    }

    /// Mở trình duyệt để đăng nhập, nhận mã trả về qua 127.0.0.1.
    static func signIn(_ c: Credentials) async throws -> Credentials {
        let verifier = random(), state = random()
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let server = LoopbackServer(state: state)
        let port = try await server.start()
        defer { server.stop() }
        let redirect = "http://127.0.0.1:\(port)"
        var u = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        u.queryItems = ["client_id": c.clientId, "redirect_uri": redirect, "response_type": "code", "scope": scope,
                        "code_challenge": challenge, "code_challenge_method": "S256", "state": state,
                        "access_type": "offline", "prompt": "consent select_account"]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        let url = u.url!
        _ = await MainActor.run { NSWorkspace.shared.open(url) }
        let code = try await server.waitForCode()
        let t = try await post(["client_id": c.clientId, "client_secret": c.clientSecret, "code": code,
                                "code_verifier": verifier, "grant_type": "authorization_code", "redirect_uri": redirect])
        guard (t.scope ?? "").split(separator: " ").contains(Substring(scope)) else {
            throw AppError("Chưa cấp quyền Drive. Đăng nhập lại và tick ô cho phép truy cập Google Drive.")
        }
        guard let refresh = t.refresh_token else { throw AppError("Google không trả về mã đăng nhập dài hạn. Thử lại.") }
        var out = c
        out.refreshToken = refresh
        return out
    }

    private static func post(_ form: [String: String]) async throws -> Tokens {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let ok = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        req.httpBody = Data(form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: ok)!)" }
            .joined(separator: "&").utf8)
        let (d, r) = try await URLSession.shared.data(for: req)
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            let code = j?["error"] as? String ?? ""
            if code == "invalid_grant" { throw AppError("Phiên đăng nhập đã hết hạn. Đăng xuất rồi đăng nhập lại.") }
            throw AppError("Google từ chối đăng nhập: \(j?["error_description"] as? String ?? code)")
        }
        return try JSONDecoder().decode(Tokens.self, from: d)
    }

    private static func random() -> String {
        var b = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, b.count, &b) == errSecSuccess)
        return base64url(Data(b))
    }
    private static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Server nhỏ chỉ nghe trên 127.0.0.1, sống trong lúc đăng nhập. Mọi trạng thái nằm trên `queue`.
final class LoopbackServer: @unchecked Sendable {
    private let state: String
    private let queue = DispatchQueue(label: "oauth-loopback")
    private var listener: NWListener?
    private var result: Result<String, Error>?
    private var waiter: CheckedContinuation<String, Error>?

    init(state: String) { self.state = state }

    func start() async throws -> UInt16 {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: p)
        listener = l
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        return try await withCheckedThrowingContinuation { k in
            nonisolated(unsafe) var done = false   // chỉ đụng tới trên `queue`
            l.stateUpdateHandler = { s in
                guard !done else { return }
                switch s {
                case .ready: done = true; k.resume(returning: l.port!.rawValue)
                case .failed(let e): done = true; k.resume(throwing: e)
                case .cancelled: done = true; k.resume(throwing: CancellationError())
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    func stop() { queue.async { self.listener?.cancel(); self.finish(.failure(CancellationError())) } }

    func waitForCode() async throws -> String {
        queue.asyncAfter(deadline: .now() + 300) { [weak self] in
            self?.finish(.failure(AppError("Quá 5 phút chưa đăng nhập xong. Bấm đăng nhập lại.")))
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                queue.async { if let r = self.result { k.resume(with: r) } else { self.waiter = k } }
            }
        } onCancel: { queue.async { self.finish(.failure(CancellationError())) } }
    }

    private func finish(_ r: Result<String, Error>) {
        guard result == nil else { return }
        result = r
        waiter?.resume(with: r)
        waiter = nil
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] d, _, _, _ in
            guard let self else { c.cancel(); return }
            let line = String(decoding: d ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")[0]
            let parts = line.split(separator: " ")
            let q = parts.count > 1 ? URLComponents(string: "http://127.0.0.1" + parts[1])?.queryItems ?? [] : []
            func value(_ n: String) -> String? { q.first { $0.name == n }?.value }
            var text = "Không có gì ở đây.", status = "404 Not Found"
            var outcome: Result<String, Error>?
            if value("state") == self.state {
                status = "200 OK"
                if let code = value("code") {
                    text = "Xong. Đóng tab này và quay lại app Copy Drive."
                    outcome = .success(code)
                } else {
                    text = "Chưa đăng nhập được. Quay lại app Copy Drive để thử lại."
                    outcome = .failure(AppError("Google báo: \(value("error") ?? "không rõ")."))
                }
            }
            let html = "<!doctype html><meta charset=utf-8><body style='font:18px -apple-system;padding:60px'>\(text)"
            let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
            c.send(content: Data((head + html).utf8), completion: .contentProcessed { _ in
                c.cancel()
                if let outcome { self.queue.async { self.finish(outcome) } }
            })
        }
    }
}
