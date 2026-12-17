import SwiftUI
import UniformTypeIdentifiers

@main
struct CopyDriveApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        Window("Copy Drive", id: "main") {
            ContentView().environmentObject(model).frame(minWidth: 620, minHeight: 560)
        }
        .defaultSize(width: 720, height: 680)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Kiểm tra cập nhật…") { model.checkUpdate(manual: true) }.disabled(model.updating)
            }
        }
    }
}

struct LogLine: Identifiable { let id: Int; let kind: LogKind; let text: String }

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
            do {
                let r = try await copier.run(source: src, dest: dst)
                if let why = r.stopReason { final = "Dừng giữa chừng"; failure = why }
                else { final = r.stats.failed > 0 ? "Xong, có \(r.stats.failed) file lỗi" : "Xong" }
            } catch {
                if Task.isCancelled || error is CancellationError { final = "Đã dừng. Chạy lại sẽ copy tiếp phần còn thiếu." }
                else { final = "Không chạy được"; failure = error.localizedDescription }
            }
            sink.finish()
            await reader.value
            took = pace.map { Date().timeIntervalSince($0.start) }
            phase = final
            self.error = failure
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

struct ContentView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        VStack(spacing: 0) {
            if m.update != nil || m.updateNote != nil {
                HStack {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                    Text(m.updateNote ?? "Có bản mới \(m.update?.version ?? "").")
                    Spacer()
                    if m.updating { ProgressView().controlSize(.small); Text("Đang cập nhật…") }
                    else if m.update != nil { Button("Cập nhật") { m.installUpdate() }.disabled(m.running || m.signingIn) }
                    else { Button("Đóng") { m.updateNote = nil } }
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
                Divider()
            }
            if m.signedIn { CopyView().disabled(m.updating) } else { SetupView().disabled(m.updating) }
            if let e = m.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 10)
            }
        }
    }
}

struct SetupView: View {
    @EnvironmentObject var m: Model
    @State private var picking = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if m.creds == nil {
                    Text("Cài một lần").font(.title2.bold())
                    Text("Google bắt mỗi app phải có mã riêng mới được đụng vào Drive. Tạo mã miễn phí trong Google Cloud:")
                    step(1, "Tạo project rồi bật Google Drive API.", "Mở trang bật API", "https://console.cloud.google.com/apis/library/drive.googleapis.com")
                    step(2, "Khai báo app. Mail công ty (Workspace) chọn Internal. Gmail thường chọn External rồi thêm mail của mình vào Test users.", "Mở trang khai báo", "https://console.cloud.google.com/auth/overview")
                    step(3, "Tạo OAuth client, loại Desktop app, rồi bấm Download JSON.", "Mở trang tạo client", "https://console.cloud.google.com/auth/clients")
                    step(4, "Chọn file JSON vừa tải.", nil, nil)
                    Button("Chọn file JSON…") { picking = true }.buttonStyle(.borderedProminent).padding(.leading, 34)
                } else {
                    Text("Đăng nhập Google").font(.title2.bold())
                    Text("Dùng mail công ty, xem được folder nguồn và ghi được vào folder đích. Trình duyệt sẽ mở ra để đăng nhập.")
                    if m.signingIn {
                        HStack { ProgressView().controlSize(.small); Text("Đang chờ đăng nhập trên trình duyệt…"); Button("Huỷ") { m.cancelSignIn() } }
                    } else {
                        HStack {
                            Button("Đăng nhập Google") { m.signIn() }.buttonStyle(.borderedProminent)
                            if Credentials.bundled == nil { Button("Đổi file JSON") { m.removeClient() } }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(24)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json]) { r in
            if case .success(let u) = r { m.importClient(u) }
        }
    }
    private func step(_ n: Int, _ text: String, _ link: String?, _ url: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").bold().frame(width: 22, height: 22).background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                if let link, let url { Link(link, destination: URL(string: url)!) }
            }
        }
    }
}

struct CopyView: View {
    @EnvironmentObject var m: Model
    @State private var onlyErrors = false
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Copy từ", text: $m.source, prompt: Text("Link folder hoặc file được chia sẻ"))
                    TextField("Vào folder", text: $m.dest, prompt: Text("Link folder đích, để trống = Drive của tôi"))
                }
                Section {
                    TextField("Dừng khi đủ (GB)", value: $m.limitGB, format: .number)
                    TextField("Bỏ qua tên có chứa", text: $m.excludes, prompt: Text("ví dụ: proxy, .tmp"))
                }
            }
            .formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
            .disabled(m.running)

            HStack {
                if m.signingIn {
                    ProgressView().controlSize(.small)
                    Text("Đang chờ đăng nhập trên trình duyệt…").foregroundStyle(.secondary)
                    Button("Huỷ") { m.cancelSignIn() }
                } else {
                    accountMenu
                }
                Spacer()
                if m.running { Button("Dừng") { m.stop() }.controlSize(.large) }
                else {
                    Button("Bắt đầu copy") { m.start() }.buttonStyle(.borderedProminent).controlSize(.large)
                        .keyboardShortcut(.defaultAction).disabled(m.source.isEmpty || m.signingIn)
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 14)
            Divider()
            status.padding(.horizontal, 20).padding(.vertical, 12)
            logList
        }
    }

    private var accountMenu: some View {
        Menu {
            ForEach(m.creds?.emails ?? [], id: \.self) { e in
                Toggle(e, isOn: Binding(get: { e == m.email }, set: { _ in m.switchTo(e) }))
            }
            Divider()
            Button("Thêm tài khoản…") { m.signIn() }
            Button("Đăng xuất \(m.email)") { m.signOut() }
        } label: {
            Label(m.email.isEmpty ? "Đã đăng nhập" : m.email, systemImage: "person.crop.circle")
        }
        .fixedSize().disabled(m.running).help("Chuyển hoặc thêm tài khoản Google")
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(m.phase.isEmpty ? "Sẵn sàng" : m.phase).bold()
                Spacer()
                Toggle("Chỉ hiện lỗi", isOn: $onlyErrors)
            }
            if m.stats.totalFiles > 0 {
                ProgressView(value: Double(min(m.stats.finished, m.stats.totalFiles)), total: Double(m.stats.totalFiles))
                Text("\(m.stats.finished)/\(m.stats.totalFiles) file · copy \(m.stats.copied) (\(formatBytes(m.stats.copiedBytes))) · đã có \(m.stats.skipped) · lỗi \(m.stats.failed)")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                if let pace = m.pace {
                    TimelineView(.periodic(from: .now, by: 1)) { t in
                        Text(paceText(pace, now: t.date)).font(.callout).monospacedDigit()
                    }
                }
            }
        }
    }

    private func paceText(_ p: Pace, now: Date) -> String {
        let speed = p.bytesPerSecond.flatMap { $0 > 0 ? "\(formatBytes(Int64($0)))/s" : nil }
        if let took = m.took {
            return (speed.map { "Trung bình \($0) · " } ?? "") + "mất \(formatDuration(took))"
        }
        guard let end = p.finishAt else { return "Đang tính tốc độ, chờ file đầu tiên xong…" }
        let left = end.timeIntervalSince(now)
        return (speed.map { "\($0) · " } ?? "") + (left > 1 ? "còn khoảng \(formatDuration(left))" : "sắp xong")
    }

    private var logList: some View {
        ScrollViewReader { p in
            List(m.log.filter { !onlyErrors || $0.kind == .error }) { l in
                Label { Text(l.text).textSelection(.enabled) } icon: { icon(l.kind) }
                    .font(.callout).listRowSeparator(.hidden)
            }
            .onChange(of: m.log.last?.id) { _, id in if let id, !onlyErrors { p.scrollTo(id, anchor: .bottom) } }
        }
    }
    @ViewBuilder private func icon(_ k: LogKind) -> some View {
        switch k {
        case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skip: Image(systemName: "arrow.right.circle").foregroundStyle(.secondary)
        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }
}
