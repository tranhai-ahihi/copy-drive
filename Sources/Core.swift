import Foundation

// MARK: - Model

let folderMime = "application/vnd.google-apps.folder"
let shortcutMime = "application/vnd.google-apps.shortcut"

struct DriveItem: Decodable, Sendable {
    struct Shortcut: Decodable, Sendable { var targetId: String? }
    struct Capabilities: Decodable, Sendable { var canCopy: Bool?; var canAddChildren: Bool? }
    var id: String
    var name: String
    var mimeType: String
    var size: String?
    var md5Checksum: String?
    var createdTime: String?
    var shortcutDetails: Shortcut?
    var capabilities: Capabilities?

    var isFolder: Bool { mimeType == folderMime }
    var isGoogleNative: Bool { mimeType.hasPrefix("application/vnd.google-apps.") }
    var bytes: Int64 { isGoogleNative ? 0 : Int64(size ?? "") ?? 0 }
    /// Hai file cùng chữ ký được coi là một file đã copy rồi.
    var signature: String {
        isGoogleNative ? "\(name)|\(mimeType)" : "\(name)|\(md5Checksum ?? size ?? "")"
    }
}

struct DriveLink: Equatable, Sendable {
    var id: String
    var resourceKey: String?

    /// Nhận link folder, link file, link ?id=..., hoặc ID trần.
    static func parse(_ text: String) -> DriveLink? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.range(of: "^[-\\w]{15,}$", options: .regularExpression) != nil { return DriveLink(id: s) }
        guard let url = URLComponents(string: s.contains("://") ? s : "https://" + s),
              let host = url.host, host == "google.com" || host.hasSuffix(".google.com") else { return nil }
        let key = url.queryItems?.first { $0.name.lowercased() == "resourcekey" }?.value
        let parts = url.path.split(separator: "/").map(String.init)
        for marker in ["folders", "d"] {
            if let i = parts.firstIndex(of: marker), i + 1 < parts.count,
               parts[i + 1].range(of: "^[-\\w]{15,}$", options: .regularExpression) != nil {
                return DriveLink(id: parts[i + 1], resourceKey: key)
            }
        }
        if let id = url.queryItems?.first(where: { $0.name == "id" })?.value,
           id.range(of: "^[-\\w]{15,}$", options: .regularExpression) != nil {
            return DriveLink(id: id, resourceKey: key)
        }
        if parts.last == "my-drive" { return DriveLink(id: "root") }
        return nil
    }
}

struct AppError: LocalizedError {
    var text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

struct DriveError: LocalizedError {
    var status: Int
    var reason: String
    var message: String

    var isRateLimit: Bool {
        status == 429 || (status == 403 && ["rateLimitExceeded", "userRateLimitExceeded"].contains(reason))
    }
    /// Lỗi mà copy tiếp file khác cũng sẽ hỏng y vậy.
    var isFatal: Bool {
        isRateLimit || status == 401 || ["storageQuotaExceeded", "dailyLimitExceeded", "accessNotConfigured",
                        "teamDriveFileLimitExceeded", "quotaExceeded"].contains(reason)
    }
    var errorDescription: String? {
        switch reason {
        case "storageQuotaExceeded": return "Drive đích đã hết dung lượng."
        case "notFound": return "Không tìm thấy, hoặc tài khoản này không có quyền xem."
        case "cannotCopyFile": return "Chủ file đã chặn copy."
        case "insufficientFilePermissions": return "Không đủ quyền với file/folder này."
        case "teamDriveFileLimitExceeded": return "Shared Drive đích đã đầy số lượng file."
        case "accessNotConfigured": return "Chưa bật Google Drive API trong project Google Cloud."
        default: break
        }
        if isRateLimit { return "Google đang giới hạn, có thể đã chạm mức 750 GB/ngày. Chờ rồi chạy lại, file đã copy sẽ được bỏ qua." }
        return "Lỗi \(status): \(message)"
    }
}

// MARK: - Tài khoản được dùng app

enum AllowedAccounts {
    /// Thêm người hoặc tên miền ở đây rồi build lại.
    static let domains = ["eventusproduction.com"]

    /// `emails`: mail ngoài tên miền công ty, đọc từ private/allowed-emails.txt.
    static func contains(_ email: String, emails: [String] = []) -> Bool {
        let e = email.lowercased()
        return emails.contains(e) || domains.contains { e.hasSuffix("@" + $0) }
    }
}

/// Mã của app và các tài khoản đã đăng nhập. `refreshToken`/`email` là tài khoản đang dùng.
/// Bản 1.2 trở về trước chỉ lưu `refreshToken`, nên `email` và `others` có thể thiếu.
struct Credentials: Codable, Sendable {
    struct Account: Codable, Sendable { var email: String; var refreshToken: String }
    var clientId: String
    var clientSecret: String
    var refreshToken: String?
    var email: String?
    var others: [Account]?

    var emails: [String] { ((email.map { [$0] } ?? []) + (others ?? []).map(\.email)).sorted() }

    /// Thêm (hoặc đăng nhập lại) một tài khoản và chuyển sang nó.
    mutating func use(_ newEmail: String, token: String) {
        var rest = others ?? []
        if let email, let refreshToken { rest.append(Account(email: email, refreshToken: refreshToken)) }
        rest.removeAll { $0.email == newEmail }
        others = rest
        email = newEmail
        refreshToken = token
    }
    mutating func switchTo(_ target: String) {
        guard target != email, let a = others?.first(where: { $0.email == target }) else { return }
        use(a.email, token: a.refreshToken)
    }
    /// Đăng xuất tài khoản đang dùng, chuyển sang tài khoản còn lại nếu có.
    mutating func signOutCurrent() {
        let next = others?.first
        email = next?.email
        refreshToken = next?.refreshToken
        others = others.map { Array($0.dropFirst()) }
    }
}

// MARK: - Drive API

final class DriveClient: Sendable {
    let token: @Sendable (_ forceRefresh: Bool) async throws -> String
    let session: URLSession
    let retryBase: Double
    private static let itemFields = "id,name,mimeType,size,md5Checksum,createdTime,shortcutDetails(targetId),capabilities(canCopy,canAddChildren)"

    init(session: URLSession? = nil, retryBase: Double = 1, token: @escaping @Sendable (Bool) async throws -> String) {
        self.token = token
        self.retryBase = retryBase
        if let session { self.session = session } else {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 600   // file lớn Google copy có thể lâu
            self.session = URLSession(configuration: c)
        }
    }

    /// `safeToRepeat`: gọi lại có tạo thêm file không. Copy/tạo folder thì không tự gọi lại khi
    /// không rõ Google đã làm xong chưa, tránh sinh file trùng.
    private func send(_ method: String, _ path: String, _ query: [String: String], body: [String: Any]? = nil,
                      link: DriveLink? = nil, safeToRepeat: Bool) async throws -> Data {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/" + path)!
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        if let link, let key = link.resourceKey {
            req.setValue("\(link.id)/\(key)", forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        var refreshed = false
        var attempt = 0
        let maxRetry = 6
        while true {
            try Task.checkCancellation()
            req.setValue("Bearer " + (try await token(false)), forHTTPHeaderField: "Authorization")
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: req)
            } catch {
                try Task.checkCancellation()
                guard safeToRepeat, attempt < maxRetry else { throw AppError("Lỗi mạng: \(error.localizedDescription)") }
                try await pause(attempt); attempt += 1
                continue
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return data }
            if status == 401, !refreshed {
                refreshed = true
                _ = try await token(true)
                continue
            }
            let err = Self.decodeError(status, data)
            guard err.isRateLimit || (status >= 500 && safeToRepeat), attempt < maxRetry else { throw err }
            try await pause(attempt); attempt += 1
        }
    }

    private func pause(_ attempt: Int) async throws {
        let seconds = retryBase * (pow(2, Double(attempt)) + Double.random(in: 0...1))
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func decodeError(_ status: Int, _ data: Data) -> DriveError {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let e = root?["error"] as? [String: Any]
        let first = (e?["errors"] as? [[String: Any]])?.first
        return DriveError(status: status, reason: first?["reason"] as? String ?? "",
                          message: e?["message"] as? String ?? "không rõ")
    }

    func get(_ link: DriveLink) async throws -> DriveItem {
        let d = try await send("GET", "files/\(link.id)", ["fields": Self.itemFields, "supportsAllDrives": "true"],
                               link: link, safeToRepeat: true)
        return try JSONDecoder().decode(DriveItem.self, from: d)
    }

    func children(of link: DriveLink) async throws -> [DriveItem] {
        struct Page: Decodable { var files: [DriveItem]; var nextPageToken: String? }
        var all: [DriveItem] = []
        var pageToken: String?
        repeat {
            var q = ["q": "'\(link.id)' in parents and trashed = false", "pageSize": "1000",
                     "fields": "nextPageToken,files(\(Self.itemFields))",
                     "supportsAllDrives": "true", "includeItemsFromAllDrives": "true"]
            if let pageToken { q["pageToken"] = pageToken }
            let page = try JSONDecoder().decode(Page.self, from: try await send("GET", "files", q, link: link, safeToRepeat: true))
            all += page.files
            pageToken = page.nextPageToken
        } while pageToken != nil
        return all
    }

    func createFolder(name: String, parent: String) async throws -> String {
        let d = try await send("POST", "files", ["fields": "id", "supportsAllDrives": "true"],
                               body: ["name": name, "mimeType": folderMime, "parents": [parent]], safeToRepeat: false)
        struct R: Decodable { var id: String }
        return try JSONDecoder().decode(R.self, from: d).id
    }

    func copy(_ id: String, name: String, parent: String) async throws {
        _ = try await send("POST", "files/\(id)/copy", ["fields": "id", "supportsAllDrives": "true"],
                           body: ["name": name, "parents": [parent]], safeToRepeat: false)
    }

    func accountEmail() async throws -> String {
        struct R: Decodable { struct U: Decodable { var emailAddress: String? }; var user: U }
        let d = try await send("GET", "about", ["fields": "user(emailAddress)"], safeToRepeat: true)
        return try JSONDecoder().decode(R.self, from: d).user.emailAddress ?? ""
    }
}

// MARK: - Copy

struct CopyStats: Sendable, Equatable {
    var totalFiles = 0
    var totalBytes: Int64 = 0
    var copied = 0
    var copiedBytes: Int64 = 0
    var skipped = 0
    var failed = 0
    /// Dung lượng đã xử lý xong: copy, bỏ qua hoặc lỗi.
    var settledBytes: Int64 = 0
    var finished: Int { copied + skipped + failed }
}

/// Tốc độ trung bình và thời gian còn lại. Google chỉ báo khi xong từng file, nên số được chốt
/// mỗi lần có file xong rồi đếm lùi tới lần sau. File bỏ qua không tính vào tốc độ.
struct Pace: Sendable {
    let start: Date
    let limitBytes: Int64
    private(set) var bytesPerSecond: Double?
    private(set) var finishAt: Date?
    private var lastCopied = 0
    private var lastFinished = 0

    init(start: Date, limitBytes: Int64) { self.start = start; self.limitBytes = limitBytes }

    mutating func update(_ s: CopyStats, at now: Date) {
        guard s.copied > 0, s.copied != lastCopied || s.finished != lastFinished else { return }
        let elapsed = max(now.timeIntervalSince(start), 0.1)
        if s.copied != lastCopied || bytesPerSecond == nil { bytesPerSecond = Double(s.copiedBytes) / elapsed }
        lastCopied = s.copied
        lastFinished = s.finished
        let bytesLeft = max(0, min(s.totalBytes - s.settledBytes, limitBytes - s.copiedBytes))
        let filesLeft = max(0, s.totalFiles - s.finished)
        // Nhiều file nhỏ thì số file quyết định, ít file lớn thì dung lượng quyết định.
        let byFiles = Double(filesLeft) * elapsed / Double(s.copied)
        let byBytes = s.copiedBytes > 0 ? Double(bytesLeft) * elapsed / Double(s.copiedBytes) : 0
        finishAt = now.addingTimeInterval(s.copiedBytes > 0 && bytesLeft > 0 ? max(byBytes, min(byFiles, byBytes * 3)) : byFiles)
    }
}

func formatDuration(_ seconds: Double) -> String {
    let s = Int(max(0, seconds).rounded())
    if s < 60 { return "\(s) giây" }
    if s < 3600 { return "\(s / 60) phút" + (s < 600 && s % 60 > 0 ? " \(s % 60) giây" : "") }
    return "\(s / 3600) giờ" + (s % 3600 >= 60 ? " \(s % 3600 / 60) phút" : "")
}

enum LogKind: Sendable { case info, ok, skip, error }

enum CopyEvent: Sendable {
    case log(LogKind, String)
    case stats(CopyStats)
    case phase(String)
    case copying
}

struct CopyResult: Sendable {
    var stats: CopyStats
    /// nil = chạy hết; có chữ = dừng giữa chừng vì lý do này.
    var stopReason: String?
}

actor Copier {
    struct Node: Sendable { var item: DriveItem; var children: [Node] }

    let drive: DriveClient
    let limitBytes: Int64
    let excludes: [String]
    let emit: @Sendable (CopyEvent) -> Void
    private let parallel = 4
    private var stats = CopyStats()
    private var reserved: Int64 = 0
    private var stopReason: String?

    init(drive: DriveClient, limitBytes: Int64, excludes: [String], emit: @escaping @Sendable (CopyEvent) -> Void) {
        self.drive = drive
        self.limitBytes = limitBytes
        self.excludes = excludes.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        self.emit = emit
    }

    func run(source: DriveLink, dest: DriveLink) async throws -> CopyResult {
        emit(.phase("Đang quét folder nguồn…"))
        let destItem: DriveItem
        do { destItem = try await drive.get(dest) } catch let e as DriveError { throw AppError("Folder đích: \(e.localizedDescription)") }
        guard destItem.isFolder else { throw AppError("Link đích không phải folder.") }
        var root: DriveItem
        do {
            root = try await drive.get(source)
            if root.mimeType == shortcutMime { root = try await resolve(root) }
        } catch let e as DriveError { throw AppError("Folder nguồn: \(e.localizedDescription)") }
        guard root.id != destItem.id else { throw AppError("Nguồn và đích đang là cùng một folder.") }

        let tree = try await scan(root, link: DriveLink(id: root.id, resourceKey: root.id == source.id ? source.resourceKey : nil),
                                  ancestors: [], destId: destItem.id, path: root.name)
        emit(.log(.info, "Nguồn có \(stats.totalFiles) file, \(formatBytes(stats.totalBytes))."))

        emit(.phase("Đang copy…"))
        emit(.copying)
        let existing = try await drive.children(of: DriveLink(id: destItem.id))
        if root.isFolder {
            var pool = FolderPool(existing)
            await copyFolder(tree, parent: destItem.id, pool: &pool, path: root.name)
        } else {
            await copyFiles([tree], into: destItem.id, existing: existing, path: "")
        }
        try Task.checkCancellation()
        return CopyResult(stats: stats, stopReason: stopReason)
    }

    // Quét hết cây nguồn trước khi ghi gì, để có tổng số và không copy lại chính bản copy.
    private func scan(_ item: DriveItem, link: DriveLink, ancestors: Set<String>, destId: String, path: String) async throws -> Node {
        guard item.isFolder else {
            stats.totalFiles += 1
            stats.totalBytes += item.bytes
            emit(.stats(stats))
            return Node(item: item, children: [])
        }
        let chain = ancestors.union([item.id])
        var nodes: [Node] = []
        let kids = try await drive.children(of: link).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        for var kid in kids {
            let kidPath = path + "/" + kid.name
            if let word = excludes.first(where: { kid.name.localizedCaseInsensitiveContains($0) }) {
                emit(.log(.skip, "Loại vì có \"\(word)\": \(kidPath)"))
                continue
            }
            if kid.mimeType == shortcutMime {
                do { kid = try await resolve(kid) } catch is CancellationError { throw CancellationError() } catch {
                    stats.totalFiles += 1
                    fail(kidPath, AppError("Lối tắt không mở được. \(error.localizedDescription)"))
                    continue
                }
            }
            if kid.isFolder && (kid.id == destId || chain.contains(kid.id)) {
                emit(.log(.skip, "Bỏ qua để khỏi lặp vòng: \(kidPath)"))
                continue
            }
            nodes.append(try await scan(kid, link: DriveLink(id: kid.id), ancestors: chain, destId: destId, path: kidPath))
        }
        return Node(item: item, children: nodes)
    }

    /// Lối tắt thì lấy nội dung thật, giữ tên của lối tắt.
    private func resolve(_ item: DriveItem) async throws -> DriveItem {
        guard let target = item.shortcutDetails?.targetId else { throw AppError("Thiếu đích.") }
        var real = try await drive.get(DriveLink(id: target))
        real.name = item.name
        return real
    }

    struct FolderPool {
        var byName: [String: [String]] = [:]
        init(_ items: [DriveItem]) {
            for f in items.filter(\.isFolder).sorted(by: { ($0.createdTime ?? "") < ($1.createdTime ?? "") }) {
                byName[f.name, default: []].append(f.id)
            }
        }
        mutating func take(_ name: String) -> String? {
            guard var ids = byName[name], !ids.isEmpty else { return nil }
            let id = ids.removeFirst()
            byName[name] = ids
            return id
        }
    }

    private var shouldStop: Bool { stopReason != nil || Task.isCancelled }

    private func copyFolder(_ node: Node, parent: String, pool: inout FolderPool, path: String) async {
        if shouldStop { return }
        let destId: String
        var existing: [DriveItem] = []
        do {
            if let found = pool.take(node.item.name) {
                destId = found
                existing = try await drive.children(of: DriveLink(id: found))
            } else {
                destId = try await drive.createFolder(name: node.item.name, parent: parent)
            }
        } catch {
            if Task.isCancelled { return }
            stats.failed += max(0, countFiles(node) - 1)
            fail(path + "/ (cả folder)", error, bytes: sumBytes(node))
            return
        }
        await copyFiles(node.children.filter { !$0.item.isFolder }, into: destId, existing: existing, path: path + "/")
        var sub = FolderPool(existing)
        for child in node.children where child.item.isFolder {
            await copyFolder(child, parent: destId, pool: &sub, path: path + "/" + child.item.name)
        }
    }

    private func countFiles(_ n: Node) -> Int { n.item.isFolder ? n.children.reduce(0) { $0 + countFiles($1) } : 1 }

    private func sumBytes(_ n: Node) -> Int64 { n.children.reduce(n.item.bytes) { $0 + sumBytes($1) } }

    private func copyFiles(_ files: [Node], into dest: String, existing: [DriveItem], path: String) async {
        var have: [String: Int] = [:]
        for e in existing where !e.isFolder { have[e.signature, default: 0] += 1 }
        var todo: [DriveItem] = []
        for f in files {
            if let n = have[f.item.signature], n > 0 {
                have[f.item.signature] = n - 1
                stats.skipped += 1
                stats.settledBytes += f.item.bytes
                emit(.log(.skip, "Đã có: \(path)\(f.item.name)"))
            } else { todo.append(f.item) }
        }
        emit(.stats(stats))
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            for item in todo {
                if running >= parallel { await group.next(); running -= 1 }
                if shouldStop { break }
                if reserved + item.bytes > limitBytes {
                    stopReason = "Dừng trước file \(item.name) (\(formatBytes(item.bytes))) vì sẽ vượt giới hạn \(formatBytes(limitBytes))."
                    break
                }
                reserved += item.bytes
                running += 1
                group.addTask { await self.copyOne(item, dest: dest, path: path) }
            }
        }
    }

    private func copyOne(_ item: DriveItem, dest: String, path: String) async {
        do {
            if item.capabilities?.canCopy == false {
                throw DriveError(status: 403, reason: "cannotCopyFile", message: "")
            }
            try await drive.copy(item.id, name: item.name, parent: dest)
            stats.copied += 1
            stats.copiedBytes += item.bytes
            stats.settledBytes += item.bytes
            emit(.log(.ok, "\(path)\(item.name)" + (item.bytes > 0 ? "  (\(formatBytes(item.bytes)))" : "")))
            emit(.stats(stats))
        } catch {
            reserved -= item.bytes
            if Task.isCancelled { return }
            if let e = error as? DriveError, e.isFatal { stopReason = stopReason ?? e.localizedDescription }
            fail(path + item.name, error, bytes: item.bytes)
        }
    }

    private func fail(_ path: String, _ error: Error, bytes: Int64 = 0) {
        stats.settledBytes += bytes
        stats.failed += 1
        emit(.log(.error, "\(path): \(error.localizedDescription)"))
        emit(.stats(stats))
    }
}

func formatBytes(_ n: Int64) -> String {
    let units: [(Double, String)] = [(1_099_511_627_776, "TB"), (1_073_741_824, "GB"), (1_048_576, "MB"), (1024, "KB")]
    for (size, name) in units where Double(n) >= size { return String(format: "%.1f %@", Double(n) / size, name) }
    return "\(n) B"
}
