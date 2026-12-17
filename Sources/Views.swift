import SwiftUI
import UniformTypeIdentifiers

// MARK: - Màu và khối dùng chung

enum Theme {
    /// Cam của Eventus, dùng một màu phẳng cho nút và điểm nhấn.
    static let accent = Color(red: 1, green: 159 / 255, blue: 67 / 255)
    static let green = Color(red: 0.09, green: 0.73, blue: 0.40)
    static let yellow = Color(red: 1.0, green: 0.76, blue: 0.03)
    static let red = Color(red: 0.94, green: 0.33, blue: 0.31)
}

struct Card: ViewModifier {
    var stroke = Color.primary.opacity(0.09)
    func body(content: Content) -> some View {
        content.background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(stroke))
    }
}

struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 15, weight: .semibold)).foregroundStyle(enabled ? .white : .secondary)
            .padding(.horizontal, 22).frame(height: 42)
            .background(enabled ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 11))
            .opacity(configuration.isPressed ? 0.8 : 1).contentShape(Rectangle())
    }
}

struct SoftButton: ButtonStyle {
    var big = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: big ? 14 : 12, weight: .medium))
            .padding(.horizontal, big ? 18 : 10).frame(height: big ? 42 : 26)
            .background(Color.primary.opacity(configuration.isPressed ? 0.16 : 0.09), in: RoundedRectangle(cornerRadius: big ? 11 : 7))
            .contentShape(Rectangle())
    }
}

// MARK: - Khung chính

struct ContentView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        VStack(spacing: 0) {
            if m.update != nil || m.updateNote != nil { updateBar }
            Group {
                if !m.signedIn { SetupView() }
                else if m.running || m.outcome != nil { ProgressScreen() }
                else { FormScreen() }
            }
            .disabled(m.updating)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var updateBar: some View {
        HStack {
            Image(systemName: "sparkles").foregroundStyle(Theme.accent)
            Text(m.updateNote ?? "Có bản mới \(m.update?.version ?? "").")
            Spacer()
            if m.updating { ProgressView().controlSize(.small); Text("Đang cập nhật…") }
            else if m.update != nil { Button("Cập nhật") { m.installUpdate() }.buttonStyle(SoftButton()).disabled(m.running || m.signingIn) }
            else { Button("Đóng") { m.updateNote = nil }.buttonStyle(SoftButton()) }
        }
        .padding(.horizontal, 24).padding(.vertical, 9).background(Theme.accent.opacity(0.13))
    }
}

struct ErrorNote: View {
    var text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.red).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(Theme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct AccountMenu: View {
    @EnvironmentObject var m: Model
    var body: some View {
        if m.signingIn {
            HStack {
                ProgressView().controlSize(.small)
                Text("Chờ đăng nhập trên trình duyệt…").foregroundStyle(.secondary)
                Button("Huỷ") { m.cancelSignIn() }.buttonStyle(SoftButton())
            }
        } else {
            Menu {
                ForEach(m.creds?.emails ?? [], id: \.self) { e in
                    Toggle(e, isOn: Binding(get: { e == m.email }, set: { _ in m.switchTo(e) }))
                }
                Divider()
                Button("Thêm tài khoản…") { m.signIn() }
                Button("Đăng xuất \(m.email)") { m.signOut() }
            } label: {
                HStack(spacing: 8) {
                    Text(m.email.prefix(1).uppercased()).font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 24, height: 24).background(Theme.accent, in: Circle())
                    Text(m.email.isEmpty ? "Đã đăng nhập" : m.email).font(.system(size: 13))
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                }
                .padding(.leading, 5).padding(.trailing, 11).padding(.vertical, 4)
                .background(Color.primary.opacity(0.07), in: Capsule()).contentShape(Capsule())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(m.running)
            .help("Chuyển hoặc thêm tài khoản Google")
        }
    }
}

// MARK: - Màn hình nhập link

struct FormScreen: View {
    @EnvironmentObject var m: Model
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Copy folder Drive").font(.system(size: 22, weight: .bold))
                    Spacer()
                    AccountMenu()
                }
                .padding(.bottom, 4)
                HStack(spacing: 12) {
                    LinkCard(title: "Copy từ", icon: "tray.and.arrow.up.fill", tint: Theme.accent, placeholder: "Dán link folder hoặc file",
                             hint: "Folder người khác chia sẻ cũng được", text: $m.source, state: m.sourceState)
                    Image(systemName: "arrow.right").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34).background(Theme.accent, in: Circle())
                    LinkCard(title: "Vào", icon: "tray.and.arrow.down.fill", tint: Theme.green, placeholder: "Dán link folder đích",
                             hint: "Để trống = Drive của tôi", text: $m.dest, state: m.destState)
                }
                .fixedSize(horizontal: false, vertical: true)
                options
                if let e = m.error { ErrorNote(text: e) }
                Button { m.start() } label: {
                    Label("Bắt đầu copy", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButton()).keyboardShortcut(.defaultAction)
                .disabled(m.source.isEmpty || m.signingIn || blocked)
                Label("Copy ngay trên máy chủ Google, không tốn ổ cứng và mạng. Chạy lại không bị trùng file.", systemImage: "bolt.fill")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
            .padding(24)
        }
        .onAppear { m.lookUp(source: true); m.lookUp(source: false) }
        .onChange(of: m.source) { m.lookUp(source: true) }
        .onChange(of: m.dest) { m.lookUp(source: false) }
        .onChange(of: m.creds?.refreshToken) { m.lookUp(source: true); m.lookUp(source: false) }
    }
    private var blocked: Bool {
        if case .bad = m.sourceState { return true }
        if case .bad = m.destState { return true }
        return false
    }
    private var options: some View {
        HStack(spacing: 0) {
            HStack {
                Image(systemName: "gauge.with.needle").foregroundStyle(.secondary)
                Text("Dừng khi đủ")
                Spacer()
                TextField("", value: $m.limitGB, format: .number).textFieldStyle(.plain).multilineTextAlignment(.trailing).frame(width: 60)
                Text("GB").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).frame(maxWidth: .infinity)
            .help("Google cho mỗi tài khoản copy khoảng 750 GB một ngày")
            Divider().frame(height: 22)
            HStack {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                Text("Bỏ qua tên có")
                TextField("", text: $m.excludes, prompt: Text("ví dụ: proxy, .tmp").foregroundStyle(.tertiary)).textFieldStyle(.plain).multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 16).frame(maxWidth: .infinity)
            .help("Nhiều từ thì cách nhau bằng dấu phẩy")
        }
        .frame(height: 46).modifier(Card())
    }
}

struct LinkCard: View {
    var title: String, icon: String, tint: Color, placeholder: String, hint: String
    @Binding var text: String
    var state: LinkState
    @State private var dropping = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon).foregroundStyle(tint)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer()
                if text.isEmpty {
                    Button { text = NSPasteboard.general.string(forType: .string) ?? "" } label: { Label("Dán", systemImage: "doc.on.clipboard") }
                        .buttonStyle(SoftButton())
                } else {
                    Button { text = "" } label: { Image(systemName: "xmark") }.buttonStyle(SoftButton()).help("Xoá link")
                }
            }
            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(.tertiary)).textFieldStyle(.plain).lineLimit(1)
                .padding(.horizontal, 11).frame(height: 34)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            result.font(.system(size: 13)).frame(height: 34, alignment: .topLeading)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Card(stroke: stroke))
        .dropDestination(for: URL.self) { urls, _ in
            guard let u = urls.first else { return false }
            text = u.absoluteString
            return true
        } isTargeted: { dropping = $0 }
    }
    private var stroke: Color {
        if dropping { return tint }
        switch state {
        case .ok: return tint.opacity(0.6)
        case .bad: return Theme.red.opacity(0.7)
        default: return Color.primary.opacity(0.09)
        }
    }
    @ViewBuilder private var result: some View {
        switch state {
        case .empty: Text(hint).foregroundStyle(.secondary)
        case .checking: HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Đang kiểm tra…").foregroundStyle(.secondary) }
        case .ok(let name, let isFolder):
            HStack(spacing: 7) {
                Image(systemName: isFolder ? "folder.fill" : "doc.fill").foregroundStyle(tint)
                Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green)
            }
        case .bad(let why): Label(why, systemImage: "exclamationmark.circle.fill").foregroundStyle(Theme.red).lineLimit(2)
        }
    }
}

// MARK: - Màn hình đang copy và kết quả

struct ProgressScreen: View {
    @EnvironmentObject var m: Model
    @State private var onlyErrors = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            route
            headline
            bar
            tiles
            if let e = m.error { ErrorNote(text: e) }
            list
            buttons
        }
        .padding(24)
    }

    private func name(_ s: LinkState, _ fallback: String) -> String { if case .ok(let n, _) = s { return n }; return fallback }

    private var route: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill").foregroundStyle(Theme.accent)
            Text(name(m.sourceState, "Nguồn")).lineLimit(1).truncationMode(.middle)
            Image(systemName: "arrow.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
            Image(systemName: "folder.fill").foregroundStyle(Theme.green)
            Text(name(m.destState, "Drive của tôi")).lineLimit(1).truncationMode(.middle)
            Spacer()
            AccountMenu()
        }
        .font(.system(size: 13, weight: .medium))
    }

    private var fraction: Double {
        let s = m.stats
        if m.outcome == .done || m.outcome == .partial { return 1 }
        if m.pace == nil { return 0 }
        if s.totalBytes > 0 { return min(1, Double(s.settledBytes) / Double(s.totalBytes)) }
        return s.totalFiles > 0 ? min(1, Double(s.finished) / Double(s.totalFiles)) : 0
    }
    private var tint: Color {
        switch m.outcome {
        case .done: return Theme.green
        case .partial, .stopped: return Theme.yellow
        case .failed: return Theme.red
        case nil: return Theme.accent
        }
    }

    private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            switch m.outcome {
            case nil where m.pace == nil: ProgressView().controlSize(.small)
            case nil: Text("\(Int(fraction * 100))%").font(.system(size: 44, weight: .bold, design: .rounded)).monospacedDigit()
            case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 32)).foregroundStyle(tint)
            default: Image(systemName: "exclamationmark.circle.fill").font(.system(size: 32)).foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(m.phase).font(.system(size: m.outcome == nil ? 15 : 22, weight: m.outcome == nil ? .medium : .bold))
                if m.outcome == .stopped { Text("Bấm Copy tiếp để chạy phần còn thiếu, file đã copy không bị trùng.").foregroundStyle(.secondary) }
            }
            Spacer()
            if m.stats.totalFiles > 0 {
                Text(m.pace == nil ? "Tìm thấy \(m.stats.totalFiles) file" : "\(m.stats.finished) / \(m.stats.totalFiles) file")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var bar: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                Capsule().fill(tint)
                    .frame(width: fraction > 0 ? max(10, g.size.width * fraction) : 0)
            }
        }
        .frame(height: 10).animation(.easeOut(duration: 0.4), value: fraction)
        .accessibilityElement().accessibilityLabel("Tiến độ").accessibilityValue("\(Int(fraction * 100)) phần trăm")
    }

    private var tiles: some View {
        TimelineView(.periodic(from: .now, by: 1)) { t in
            HStack(spacing: 12) {
                tile(m.outcome == nil ? "Tốc độ" : "Tốc độ trung bình", "speedometer", speed, Theme.accent)
                if let took = m.took { tile("Thời gian", "clock.fill", formatDuration(took), Theme.accent) }
                else { tile("Còn khoảng", "clock.fill", left(t.date), Theme.accent) }
                tile("Đã copy", "checkmark.circle.fill", formatBytes(m.stats.copiedBytes), Theme.green)
            }
        }
    }
    private var speed: String { m.pace?.bytesPerSecond.flatMap { $0 > 0 ? formatBytes(Int64($0)) + "/s" : nil } ?? "–" }
    private func left(_ now: Date) -> String {
        guard m.outcome == nil, let end = m.pace?.finishAt else { return m.outcome == nil && m.pace != nil ? "Đang tính…" : "–" }
        let s = end.timeIntervalSince(now)
        return s > 1 ? formatDuration(s) : "Sắp xong"
    }
    private func tile(_ label: String, _ icon: String, _ value: String, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label { Text(label).foregroundStyle(.secondary) } icon: { Image(systemName: icon).foregroundStyle(c) }.font(.system(size: 12))
            Text(value).font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(13).frame(maxWidth: .infinity, alignment: .leading).modifier(Card())
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                filter("Tất cả", false)
                filter("Lỗi \(m.stats.failed)", true)
                Spacer()
                if m.stats.skipped > 0 { Text("\(m.stats.skipped) file đã có, bỏ qua").font(.callout).foregroundStyle(.secondary) }
            }
            .padding(10)
            Divider()
            ScrollViewReader { p in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let rows = m.log.filter { !onlyErrors || $0.kind == .error }
                        if rows.isEmpty { Text(onlyErrors ? "Không có file nào lỗi" : "Chưa có gì").foregroundStyle(.secondary).padding(14) }
                        ForEach(rows) { l in
                            HStack(alignment: .firstTextBaseline, spacing: 9) {
                                icon(l.kind)
                                Text(l.text).textSelection(.enabled).foregroundStyle(l.kind == .skip ? .secondary : .primary)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 12.5)).padding(.horizontal, 14).padding(.vertical, 5)
                        }
                    }
                    .padding(.vertical, 5)
                }
                .onChange(of: m.log.last?.id) { _, id in if let id, !onlyErrors { p.scrollTo(id, anchor: .bottom) } }
            }
        }
        .frame(maxHeight: .infinity).modifier(Card())
    }
    private func filter(_ t: String, _ errors: Bool) -> some View {
        Button { onlyErrors = errors } label: {
            Text(t).font(.system(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(errors && m.stats.failed > 0 ? Theme.red : Color.primary)
                .padding(.horizontal, 11).frame(height: 25)
                .background(Color.primary.opacity(onlyErrors == errors ? 0.13 : 0), in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
    @ViewBuilder private func icon(_ k: LogKind) -> some View {
        switch k {
        case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green)
        case .skip: Image(systemName: "arrow.right.circle").foregroundStyle(.secondary)
        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.red)
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            if m.running {
                Spacer()
                Button { m.stop() } label: { Label("Dừng", systemImage: "stop.fill") }.buttonStyle(SoftButton(big: true))
            } else {
                Button { m.reset() } label: { Label("Copy folder khác", systemImage: "plus") }.buttonStyle(SoftButton(big: true))
                Spacer()
                if m.outcome == .done {
                    Button { m.openDest() } label: { Label("Mở trên Drive", systemImage: "arrow.up.right.square") }.buttonStyle(PrimaryButton())
                } else {
                    if m.outcome == .partial { Button("Mở trên Drive") { m.openDest() }.buttonStyle(SoftButton(big: true)) }
                    Button { m.start() } label: { Label(m.outcome == .stopped ? "Copy tiếp" : "Thử lại", systemImage: "arrow.clockwise") }
                        .buttonStyle(PrimaryButton())
                }
            }
        }
    }
}

// MARK: - Đăng nhập

struct SetupView: View {
    @EnvironmentObject var m: Model
    @State private var picking = false
    var body: some View {
        Group {
            if m.creds == nil { ScrollView { steps.padding(28) } } else { signIn }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json]) { r in
            if case .success(let u) = r { m.importClient(u) }
        }
    }

    private var signIn: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 112, height: 112)
            Text("Copy Drive").font(.system(size: 28, weight: .bold))
            Text("Copy folder Google Drive sang Drive của bạn.\nĐăng nhập bằng mail công ty để bắt đầu.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            if m.signingIn {
                HStack { ProgressView().controlSize(.small); Text("Đang chờ đăng nhập trên trình duyệt…") }.frame(height: 42)
                Button("Huỷ") { m.cancelSignIn() }.buttonStyle(SoftButton())
            } else {
                Button { m.signIn() } label: { Label("Đăng nhập Google", systemImage: "person.crop.circle") }.buttonStyle(PrimaryButton())
                if Credentials.bundled == nil { Button("Đổi file JSON") { m.removeClient() }.buttonStyle(SoftButton()) }
            }
            if let e = m.error { ErrorNote(text: e).frame(maxWidth: 460) }
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Cài một lần").font(.system(size: 22, weight: .bold))
            Text("Bản này chưa có mã Google. Người trong công ty thì xin bản cài nội bộ. Muốn tự tạo mã (miễn phí):").foregroundStyle(.secondary)
            step(1, "Tạo project rồi bật Google Drive API.", "Mở trang bật API", "https://console.cloud.google.com/apis/library/drive.googleapis.com")
            step(2, "Khai báo app. Mail công ty (Workspace) chọn Internal. Gmail thường chọn External rồi thêm mail của mình vào Test users.", "Mở trang khai báo", "https://console.cloud.google.com/auth/overview")
            step(3, "Tạo OAuth client, loại Desktop app, rồi bấm Download JSON.", "Mở trang tạo client", "https://console.cloud.google.com/auth/clients")
            step(4, "Chọn file JSON vừa tải.", nil, nil)
            Button("Chọn file JSON…") { picking = true }.buttonStyle(PrimaryButton()).padding(.leading, 34)
            if let e = m.error { ErrorNote(text: e) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func step(_ n: Int, _ text: String, _ link: String?, _ url: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").bold().foregroundStyle(.white).frame(width: 22, height: 22).background(Theme.accent, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                if let link, let url { Link(link, destination: URL(string: url)!) }
            }
        }
    }
}
