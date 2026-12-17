// Chạy engine với một Google Drive giả trong bộ nhớ. Chạy: ./build.sh test
import Foundation

final class FakeDrive: URLProtocol {
    struct F { var id, name, mime, parent: String; var size = 0; var target: String?; var canCopy = true; var order = 0 }
    static let lock = NSLock()
    nonisolated(unsafe) static var files: [String: F] = [:]
    nonisolated(unsafe) static var n = 0
    nonisolated(unsafe) static var failNext: [(match: String, status: Int, reason: String)] = []
    nonisolated(unsafe) static var copies = 0
    static func add(_ id: String, _ name: String, _ parent: String, size: Int = 10, mime: String = "video/mp4", target: String? = nil, canCopy: Bool = true) {
        n += 1; files[id] = F(id: id, name: name, mime: mime, parent: parent, size: size, target: target, canCopy: canCopy, order: n)
    }
    static func dir(_ id: String, _ name: String, _ parent: String) { add(id, name, parent, size: 0, mime: folderMime) }
    static func reset() { files = [:]; n = 0; failNext = []; copies = 0; dir("DEST", "Dest", "x"); dir("SRC", "Job", "x") }
    static func json(_ f: F) -> [String: Any] {
        var d: [String: Any] = ["id": f.id, "name": f.name, "mimeType": f.mime, "createdTime": String(format: "%06d", f.order), "capabilities": ["canCopy": f.canCopy]]
        if !f.mime.hasPrefix("application/vnd.google-apps") { d["size"] = "\(f.size)"; d["md5Checksum"] = "m\(f.size)" }
        if let t = f.target { d["shortcutDetails"] = ["targetId": t] }
        return d
    }
    override class func canInit(with r: URLRequest) -> Bool { true }
    override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func stopLoading() {}
    override func startLoading() {
        var body: [String: Any] = [:]
        if let s = request.httpBodyStream {
            s.open(); var b = [UInt8](repeating: 0, count: 9999); let k = s.read(&b, maxLength: 9999)
            body = (try? JSONSerialization.jsonObject(with: Data(b[0..<max(0, k)]))) as? [String: Any] ?? [:]
        }
        let (st, obj) = Self.lock.withLock { Self.answer(request, body) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: st, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: obj))
        client?.urlProtocolDidFinishLoading(self)
    }
    static func answer(_ r: URLRequest, _ body: [String: Any]) -> (Int, [String: Any]) {
        func err(_ s: Int, _ why: String) -> (Int, [String: Any]) { (s, ["error": ["message": why, "errors": [["reason": why]]]]) }
        let path = r.url!.path, q = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!.queryItems!
        if let i = failNext.firstIndex(where: { path.contains($0.match) }) { let f = failNext.remove(at: i); return err(f.status, f.reason) }
        let parts = path.split(separator: "/").map(String.init)   // drive v3 files [id] [copy]
        if r.httpMethod == "GET", parts.count == 4 { return files[parts[3]].map { (200, json($0)) } ?? err(404, "notFound") }
        if r.httpMethod == "GET" {
            let parent = q.first { $0.name == "q" }!.value!.split(separator: "'")[0]
            let all = files.values.filter { $0.parent == parent }.sorted { $0.order > $1.order }
            let start = Int(q.first { $0.name == "pageToken" }?.value ?? "0")!, end = min(start + 3, all.count)  // trang 3 file
            var out: [String: Any] = ["files": all[start..<end].map(json)]
            if end < all.count { out["nextPageToken"] = "\(end)" }
            return (200, out)
        }
        let parent = (body["parents"] as! [String])[0], name = body["name"] as! String, id = "NEW\(n + 1)"
        if parts.count == 5 { copies += 1; let s = files[parts[3]]!; add(id, name, parent, size: s.size, mime: s.mime) }
        else { dir(id, name, parent) }
        return (200, ["id": id])
    }
    static func tree(_ id: String, _ prefix: String = "") -> [String] {
        files.values.filter { $0.parent == id }.flatMap { [prefix + $0.name] + tree($0.id, prefix + $0.name + "/") }.sorted()
    }
}

nonisolated(unsafe) var bad = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   " : "  FAIL ", what); if !ok { bad += 1 } }
let cfg = URLSessionConfiguration.ephemeral
cfg.protocolClasses = [FakeDrive.self]
let client = DriveClient(session: URLSession(configuration: cfg), retryBase: 0.001) { _ in "t" }
func go(_ src: String = "SRC", _ dst: String = "DEST", limit: Int64 = 1 << 40, ex: [String] = []) async throws -> CopyResult {
    try await Copier(drive: client, limitBytes: limit, excludes: ex) { _ in }.run(source: DriveLink(id: src), dest: DriveLink(id: dst))
}
func seed() {
    FakeDrive.reset()
    for i in 1...8 { FakeDrive.add("a\(i)", "clip\(i).mp4", "SRC", size: i) }
    FakeDrive.add("a9", "clip1.mp4.bak", "SRC", size: 99)
    FakeDrive.dir("sub", "Ngày 1's", "SRC"); FakeDrive.add("b1", "x.mov", "sub", size: 50)
    FakeDrive.dir("empty", "Rỗng", "SRC")
}

print("Copy cả cây, phân trang, chạy lại")
seed()
var r = try await go()
let want = FakeDrive.tree("SRC").map { "Job/" + $0 }
check(FakeDrive.tree("DEST").filter { $0 != "Job" } == want, "cây đích giống hệt nguồn")
check(r.stats.copied == 10 && r.stats.failed == 0 && r.stats.copiedBytes == 185, "đếm đúng 10 file")
r = try await go()
check(r.stats.copied == 0 && r.stats.skipped == 10 && FakeDrive.copies == 10, "chạy lại không copy trùng")

print("Tên gần giống, file trùng tên")
FakeDrive.reset()
FakeDrive.add("s1", "clip1.mp4", "SRC", size: 1); FakeDrive.add("s2", "clip1.mp4", "SRC", size: 2); FakeDrive.add("s3", "clip1.mp4", "SRC", size: 2)
FakeDrive.dir("old", "Job", "DEST"); FakeDrive.add("o1", "clip1.mp4.bak", "old", size: 1); FakeDrive.add("o2", "clip1.mp4", "old", size: 2)
r = try await go()
check(r.stats.copied == 2 && r.stats.skipped == 1, "chỉ bỏ qua đúng file đã có")

print("Lỗi từ Google")
seed()
FakeDrive.failNext = [("a1/copy", 403, "userRateLimitExceeded"), ("a2/copy", 500, "backendError"), ("files/SRC", 503, "backendError")]
FakeDrive.files["a3"]!.canCopy = false
r = try await go()
check(r.stats.copied == 8 && r.stats.failed == 2 && r.stopReason == nil, "rate limit thử lại, lỗi lẻ không chặn job")
seed(); FakeDrive.failNext = [("a1/copy", 403, "storageQuotaExceeded")]
r = try await go()
check(r.stopReason != nil && r.stats.copied < 10, "hết dung lượng thì dừng")
seed(); FakeDrive.failNext = Array(repeating: ("a1/copy", 403, "userRateLimitExceeded"), count: 9)
r = try await go()
check(r.stopReason != nil, "giới hạn kéo dài thì dừng")

print("Giới hạn GB, loại trừ")
seed(); r = try await go(limit: 10)
check(r.stopReason != nil && r.stats.copiedBytes <= 10 && r.stats.copied == 1, "dừng trước khi vượt")
r = try await go()
check(r.stats.copied == 9 && r.stats.skipped == 1, "chạy tiếp phần còn lại")
seed(); r = try await go(ex: ["CLIP", " ngày 1", ""])
check(r.stats.copied == 0 && r.stats.totalFiles == 0, "loại theo tên, không phân biệt hoa thường")

print("Lối tắt, lặp vòng, link")
FakeDrive.reset(); FakeDrive.dir("other", "Khác", "x"); FakeDrive.add("t1", "that.mp4", "other", size: 7)
FakeDrive.add("k1", "tat.mp4", "SRC", mime: shortcutMime, target: "t1"); FakeDrive.add("k2", "FolderTat", "SRC", mime: shortcutMime, target: "other")
FakeDrive.add("k3", "Vong", "SRC", mime: shortcutMime, target: "SRC"); FakeDrive.add("k4", "Hong", "SRC", mime: shortcutMime, target: "mat")
r = try await go()
check(FakeDrive.tree("DEST") == ["Job", "Job/FolderTat", "Job/FolderTat/that.mp4", "Job/tat.mp4"] && r.stats.failed == 1, "lối tắt lấy nội dung thật, vòng lặp bị chặn")
seed(); FakeDrive.files["DEST"]!.parent = "SRC"
_ = try await go(); r = try await go()
check(r.stats.copied == 0, "đích nằm trong nguồn không tự nhân bản")
do { _ = try await go("SRC", "SRC"); check(false, "cùng folder") } catch { check(true, "chặn nguồn = đích") }
seed(); r = try await go("a5"); check(FakeDrive.tree("DEST") == ["clip5.mp4"], "copy một file lẻ")
let id = "1AbC-dEf_GhIjKlMnOpQrStUvWx"
check(DriveLink.parse("https://drive.google.com/drive/u/1/folders/\(id)?resourcekey=0-k&usp=sharing") == DriveLink(id: id, resourceKey: "0-k"), "link folder + resourcekey")
check(DriveLink.parse("https://drive.google.com/file/d/\(id)/view")?.id == id && DriveLink.parse("https://drive.google.com/open?id=\(id)")?.id == id && DriveLink.parse(" \(id) ")?.id == id, "link file, open?id, ID trần")
check(DriveLink.parse("https://drive.google.com/drive/folders/0ABCdefGHIjkLUk9PVA")?.id == "0ABCdefGHIjkLUk9PVA", "link Shared Drive")
check(DriveLink.parse("https://example.com/folders/\(id)") == nil && DriveLink.parse("abc") == nil, "link sai bị từ chối")
check(AllowedAccounts.contains("A@EventusProduction.com") && !AllowedAccounts.contains("a@gmail.com")
    && !AllowedAccounts.contains("a@x-eventusproduction.com") && !AllowedAccounts.contains("a@eventusproduction.com.vn") && !AllowedAccounts.contains("")
    && AllowedAccounts.contains("B@gmail.com", emails: ["b@gmail.com"]), "chỉ nhận mail công ty")
print("Tốc độ, thời gian còn lại")
let t0 = Date(timeIntervalSince1970: 0)
let GB: Int64 = 1 << 30
var pace = Pace(start: t0, limitBytes: 1000 * GB)
var st = CopyStats(totalFiles: 10, totalBytes: 100 * GB)
pace.update(st, at: t0 + 5)
check(pace.finishAt == nil, "chưa xong file nào thì chưa đoán")
st.skipped = 5; st.settledBytes = 50 * GB
st.copied = 1; st.copiedBytes = 10 * GB; st.settledBytes += 10 * GB
pace.update(st, at: t0 + 10)
check(pace.bytesPerSecond == Double(GB) && pace.finishAt == t0 + 50, "10 GB trong 10 giây, còn 40 GB = 40 giây, không tính file bỏ qua")
pace = Pace(start: t0, limitBytes: 15 * GB); pace.update(st, at: t0 + 10)
check(pace.finishAt! <= t0 + 25, "tính theo giới hạn GB")
pace = Pace(start: t0, limitBytes: GB); pace.update(CopyStats(totalFiles: 4, copied: 2), at: t0 + 6)
check(pace.finishAt == t0 + 12, "toàn Google Docs thì tính theo số file")
check(formatDuration(59) == "59 giây" && formatDuration(125) == "2 phút 5 giây" && formatDuration(7500) == "2 giờ 5 phút", "ghi thời gian")
seed(); FakeDrive.files["a3"]!.canCopy = false; _ = try await go(); FakeDrive.files["a3"]!.canCopy = false; r = try await go()
check(r.stats.settledBytes == r.stats.totalBytes, "cộng đủ dung lượng đã xử lý")
print("Nhiều tài khoản")
var cr = try JSONDecoder().decode(Credentials.self, from: Data(#"{"clientId":"i","clientSecret":"s","refreshToken":"t1"}"#.utf8))
check(cr.refreshToken == "t1" && cr.emails.isEmpty, "đọc được phiên của bản 1.2")
cr.email = "a@x"; cr.use("b@x", token: "t2")
check(cr.email == "b@x" && cr.refreshToken == "t2" && cr.emails == ["a@x", "b@x"], "thêm tài khoản thứ hai")
cr.switchTo("a@x"); check(cr.refreshToken == "t1" && cr.emails == ["a@x", "b@x"], "chuyển qua lại đúng phiên")
cr.use("a@x", token: "t3"); check(cr.refreshToken == "t3" && cr.emails.count == 2, "đăng nhập lại không bị nhân đôi")
cr = try JSONDecoder().decode(Credentials.self, from: JSONEncoder().encode(cr))
cr.signOutCurrent(); check(cr.email == "b@x" && cr.refreshToken == "t2" && cr.emails == ["b@x"], "đăng xuất thì sang tài khoản còn lại")
cr.signOutCurrent(); check(cr.refreshToken == nil && cr.emails.isEmpty, "đăng xuất hết")
print(bad == 0 ? "TẤT CẢ OK" : "\(bad) LỖI")
exit(bad == 0 ? 0 : 1)
