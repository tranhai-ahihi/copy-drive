import SwiftUI

/// Bấm X chỉ ẩn cửa sổ, việc copy vẫn chạy. Bấm icon ở Dock để mở lại, Cmd+Q mới thoát hẳn.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct CopyDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model()
    var body: some Scene {
        Window("Copy Drive", id: "main") {
            ContentView().environmentObject(model).frame(minWidth: 640, minHeight: 500)
        }
        .defaultSize(width: 760, height: 540)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Kiểm tra cập nhật…") { model.checkUpdate(manual: true) }.disabled(model.updating)
            }
        }
    }
}

struct LogLine: Identifiable { let id: Int; let kind: LogKind; let text: String }

enum LinkState: Equatable { case empty, checking, ok(name: String, isFolder: Bool), bad(String) }
enum Outcome { case done, partial, stopped, failed }

@MainActor
final class Model: ObservableObject {
    @Published var creds: Credentials?
    var email: String { creds?.email ?? "" }
    @Published var signingIn = false
    @Published var error: String?

    @Published var update: UpdateInfo?
    @Published var updating = false
    @Published var updateNote: String?

    @Published var source = ""
    @AppStorage("dest") var dest = ""
    @AppStorage("limitGB") var limitGB = 700.0
    @AppStorage("excludes") var excludes = ""

    @Published var sourceState = LinkState.empty
    @Published var destState = LinkState.empty
    private var lookups: [Bool: Task<Void, Never>] = [:]

    @Published var outcome: Outcome?
    @Published var running = false
    @Published var phase = ""
    @Published var stats = CopyStats()
    @Published var log: [LogLine] = []
    @Published var pace: Pace?
    @Published var took: Double?
    private var limitBytes: Int64 = 0
    private var nextLine = 0
    private var job: Task<Void, Never>?
    private var signInJob: Task<Void, Never>?
    private var drive: DriveClient?

    var signedIn: Bool { creds?.refreshToken != nil }

    init() {
        Keychain.receive()
        _ = PrivateFiles.read("allowed-emails.txt")   // chép ra ngoài để bản cập nhật sau còn dùng
        let saved = Keychain.load()
        // App có mã nhúng sẵn thì luôn dùng mã đó; phiên đăng nhập của mã khác không xài lại được.
        if let b = Credentials.bundled, saved?.clientId != b.clientId { creds = b } else { creds = saved }
        connect()
        checkUpdate(manual: false)
    }

    func checkUpdate(manual: Bool) {
        updateNote = nil
        Task {
            do {
                update = try await Updater.check()
                if manual, update == nil { updateNote = "Đang là bản mới nhất (\(Updater.current))." }
            } catch { if manual { updateNote = "Không kiểm tra được cập nhật. \(error.localizedDescription)" } }
        }
    }

    func installUpdate() {
        guard let update, !running, !signingIn else { return }
        updating = true
        updateNote = nil
        Task {
            do {
                try await Updater.install(update)
                try? Keychain.handOff()   // hỏng thì chỉ phải đăng nhập lại
                try Updater.relaunch()
                NSApp.terminate(nil)
            } catch { updateNote = error.localizedDescription; updating = false }
        }
    }

    private func connect() {
        guard let creds, creds.refreshToken != nil else { drive = nil; return }
        let source = TokenSource(creds)
        let d = DriveClient { try await source.token(force: $0) }
        drive = d
        Task {
            do {
                let who = try await d.accountEmail()
                guard drive === d, var c = self.creds, c.email != who else { return }
                c.email = who
                try Keychain.save(c)
                self.creds = c
            } catch { if drive === d { self.error = error.localizedDescription } }
        }
    }

    func importClient(_ url: URL) {
        do {
            let c = try Credentials.fromGoogleJSON(Data(contentsOf: url))
            try Keychain.save(c)
            creds = c
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func signIn() {
        guard let creds else { return }
        signingIn = true
        error = nil
        signInJob = Task {
            do {
                let new = try await OAuth.signIn(creds)
                let source = TokenSource(new)
                let who = try await DriveClient { try await source.token(force: $0) }.accountEmail()
                let extra = PrivateFiles.read("allowed-emails.txt").map { String(decoding: $0, as: UTF8.self) } ?? ""
                guard AllowedAccounts.contains(who, emails: extra.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)) else {
                    throw AppError("\(who) không được dùng app này. Đăng nhập bằng mail công ty @\(AllowedAccounts.domains[0]).")
                }
                guard var c = self.creds, let token = new.refreshToken else { return }
                if c.email == nil, c.refreshToken != nil, let drive { c.email = try await drive.accountEmail() }
                c.use(who, token: token)
                try Keychain.save(c)
                self.creds = c
                connect()
                NSApp.activate(ignoringOtherApps: true)
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            signingIn = false
        }
    }
    func cancelSignIn() { signInJob?.cancel() }

    func signOut() {
        change { $0.signOutCurrent() }
    }
    func switchTo(_ email: String) { change { $0.switchTo(email) } }

    private func change(_ edit: (inout Credentials) -> Void) {
        guard !running, !signingIn, var c = creds else { return }
        edit(&c)
        do { try Keychain.save(c) } catch { self.error = error.localizedDescription; return }
        creds = c
        error = nil
        connect()
    }

    func removeClient() { Keychain.clear(); creds = Credentials.bundled; error = nil; drive = nil }

    /// Hỏi Google tên folder ngay khi dán link, để thấy đúng hay sai trước khi copy.
    func lookUp(source isSource: Bool) {
        let text = (isSource ? source : dest).trimmingCharacters(in: .whitespacesAndNewlines)
        func set(_ s: LinkState) { if isSource { sourceState = s } else { destState = s } }
        lookups[isSource]?.cancel()
        guard !text.isEmpty else { set(.empty); return }
        guard let link = DriveLink.parse(text) else { set(.bad("Không phải link Google Drive")); return }
        guard let drive else { return }
        set(.checking)
        lookups[isSource] = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            let state: LinkState
            do {
                let f = try await drive.get(link)
                if !isSource, !f.isFolder { state = .bad("Link này là file, cần link folder") }
                else if !isSource, f.capabilities?.canAddChildren == false { state = .bad("\(f.name): tài khoản này không có quyền ghi") }
                else { state = .ok(name: f.name, isFolder: f.isFolder) }
            } catch { state = .bad(error.localizedDescription) }
            if !Task.isCancelled { set(state) }
        }
    }

    /// Về màn hình nhập link.
    func reset() { outcome = nil; phase = ""; error = nil; stats = CopyStats(); log = []; pace = nil; took = nil; source = "" }

    func openDest() {
        let link = DriveLink.parse(dest)
        let path = link.map { $0.id == "root" ? "my-drive" : "folders/\($0.id)" } ?? "my-drive"
        NSWorkspace.shared.open(URL(string: "https://drive.google.com/drive/\(path)")!)
    }

    func start() {
        error = nil
        guard let drive, !signingIn else { return }
        guard let src = DriveLink.parse(source) else { error = "Link nguồn không đúng. Dán link folder hoặc file Google Drive."; return }
        let blank = dest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let dst = blank ? DriveLink(id: "root") : DriveLink.parse(dest) else {
            error = "Link đích không đúng. Dán link folder, hoặc để trống."; return
        }
        guard limitGB > 0 else { error = "Giới hạn dung lượng phải lớn hơn 0."; return }
        running = true
        outcome = nil
        stats = CopyStats()
        log = []
        pace = nil
        took = nil
        limitBytes = Int64(min(limitGB, 1_000_000) * 1_073_741_824)
        let (stream, sink) = AsyncStream<CopyEvent>.makeStream()
        let copier = Copier(drive: drive, limitBytes: limitBytes,
                            excludes: excludes.components(separatedBy: ",")) { sink.yield($0) }
        let reader = Task { for await e in stream { self.handle(e) } }
        job = Task {
            // Không cho máy tự ngủ giữa chừng.
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Đang copy Google Drive")
            defer { ProcessInfo.processInfo.endActivity(awake) }
            var final: String
            var failure: String?
            let end: Outcome
            do {
                let r = try await copier.run(source: src, dest: dst)
                if let why = r.stopReason { final = "Dừng giữa chừng"; failure = why; end = .stopped }
                else if r.stats.failed > 0 { final = "Xong, có \(r.stats.failed) file lỗi"; end = .partial }
                else { final = "Copy xong"; end = .done }
            } catch {
                if Task.isCancelled || error is CancellationError { final = "Đã dừng"; end = .stopped }
                else { final = "Không chạy được"; failure = error.localizedDescription; end = .failed }
            }
            sink.finish()
            await reader.value
            took = pace.map { Date().timeIntervalSince($0.start) }
            phase = final
            self.error = failure
            outcome = end
            running = false
        }
    }
    func stop() { phase = "Đang dừng…"; job?.cancel() }

    private func handle(_ e: CopyEvent) {
        switch e {
        case .stats(let s): stats = s; pace?.update(s, at: Date())
        case .copying: pace = Pace(start: Date(), limitBytes: limitBytes)
        case .phase(let p): phase = p
        case .log(let k, let t):
            log.append(LogLine(id: nextLine, kind: k, text: t))
            nextLine += 1
            // Giữ mọi dòng lỗi, chỉ bỏ bớt dòng thường cho nhẹ.
            if log.count > 6000 {
                let cut = log.count - 4000
                log = log.prefix(cut).filter { $0.kind == .error } + log.suffix(4000)
            }
        }
    }
}
