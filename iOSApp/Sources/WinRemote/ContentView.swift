import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var client: RemoteClient

    var body: some View {
        if client.isConnected {
            MainControlView()
        } else {
            ConnectView()
        }
    }
}

private struct ConnectView: View {
    @EnvironmentObject private var client: RemoteClient

    var body: some View {
        NavigationStack {
            Form {
                Section("Kết nối Windows PC") {
                    HStack {
                        Image(systemName: "network")
                            .foregroundStyle(.secondary)
                        TextField("IP (ví dụ 192.168.1.10)", text: $client.host)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    HStack {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .foregroundStyle(.secondary)
                        TextField("Cổng (mặc định 8765)", text: $client.port)
                            .keyboardType(.numberPad)
                    }
                    HStack {
                        Image(systemName: "key.fill")
                            .foregroundStyle(.secondary)
                        TextField("Mã PIN 6 số trên PC", text: $client.pin)
                            .keyboardType(.numberPad)
                    }
                }

                Section {
                    Button {
                        client.connect()
                    } label: {
                        HStack {
                            Spacer()
                            if client.state == .connecting || client.state == .authenticating {
                                ProgressView()
                                    .padding(.trailing, 8)
                                Text("Đang kết nối...")
                            } else {
                                Text("Kết nối")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(client.state == .connecting || client.state == .authenticating)
                }

                if case .failed(let message) = client.state {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }

                Section("Hướng dẫn nhanh") {
                    Text("1. Chạy WindowsAgent trên máy tính Windows.\n2. Nhập IP và mã PIN hiển thị trên cửa sổ console.\n3. Đảm bảo iPhone và PC cùng mạng Wi-Fi (hoặc Tailscale).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("WinRemote")
        }
    }
}

private struct MainControlView: View {
    @EnvironmentObject private var client: RemoteClient
    @State private var selectedTab = 0
    @State private var showPowerSheet = false

    private var machineName: String {
        if case .connected(let name) = client.state { return name }
        return "PC"
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $selectedTab) {
                TrackpadTab()
                    .tabItem { Label("Trackpad", systemImage: "hand.point.up.left") }
                    .tag(0)

                ScreenTab()
                    .tabItem { Label("Màn hình", systemImage: "display") }
                    .tag(1)

                KeyboardTab()
                    .tabItem { Label("Bàn phím", systemImage: "keyboard") }
                    .tag(2)
            }
            .navigationTitle(machineName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Ngắt") {
                        client.disconnect()
                    }
                    .foregroundStyle(.red)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPowerSheet = true
                    } label: {
                        Image(systemName: "power")
                    }
                }
            }
            .confirmationDialog("Điều khiển hệ thống", isPresented: $showPowerSheet, titleVisibility: .visible) {
                Button("Khóa màn hình (Lock)") { client.systemAction("lock") }
                Button("Ngủ (Sleep)") { client.systemAction("sleep") }
                Button("Khởi động lại (Restart)", role: .destructive) { client.systemAction("restart") }
                Button("Tắt máy (Shutdown)", role: .destructive) { client.systemAction("shutdown") }
                Button("Hủy", role: .cancel) {}
            }
            .onChange(of: selectedTab) { _, newTab in
                if newTab == 1 {
                    client.startScreenStream(fps: 15, maxWidth: 1600, quality: 65)
                } else {
                    client.stopScreenStream()
                }
            }
        }
    }
}

private struct TrackpadTab: View {
    @EnvironmentObject private var client: RemoteClient
    @State private var lastDrag: CGSize = .zero
    @State private var isDragging = false

    var body: some View {
        VStack(spacing: 12) {
            // Quick shortcuts row
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ShortcutChip("Win") { client.sendKey("win") }
                    ShortcutChip("Esc") { client.sendKey("esc") }
                    ShortcutChip("Tab") { client.sendKey("tab") }
                    ShortcutChip("Alt+Tab") { client.sendKey("tab", mods: ["alt"]) }
                    ShortcutChip("Ctrl+C") { client.sendKey("c", mods: ["ctrl"]) }
                    ShortcutChip("Ctrl+V") { client.sendKey("v", mods: ["ctrl"]) }
                    ShortcutChip("Ctrl+Z") { client.sendKey("z", mods: ["ctrl"]) }
                    ShortcutChip("Vol -") { client.sendKey("voldown") }
                    ShortcutChip("Vol +") { client.sendKey("volup") }
                    ShortcutChip("Mute") { client.sendKey("mute") }
                }
                .padding(.horizontal)
            }

            // Touchpad surface
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(isDragging ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: 2)
                        )
                    VStack(spacing: 6) {
                        Image(systemName: "hand.draw")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(isDragging ? "Đang kéo thả..." : "Di chuột: trượt • Chạm: Click trái")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let dx = value.translation.width - lastDrag.width
                            let dy = value.translation.height - lastDrag.height
                            lastDrag = value.translation
                            client.moveMouse(dx: dx, dy: dy)
                        }
                        .onEnded { value in
                            let moved = hypot(value.translation.width, value.translation.height)
                            if moved < 6 {
                                client.click(button: "left")
                            }
                            lastDrag = .zero
                        }
                )
                .onLongPressGesture(minimumDuration: 0.45) {
                    client.click(button: "right")
                }

                // Vertical scroll strip
                VStack(spacing: 8) {
                    Button { client.scroll(dy: 180) } label: {
                        Image(systemName: "chevron.up")
                            .frame(width: 44, height: 44)
                            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                    Spacer()
                    Image(systemName: "arrow.up.and.down")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    Spacer()
                    Button { client.scroll(dy: -180) } label: {
                        Image(systemName: "chevron.down")
                            .frame(width: 44, height: 44)
                            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .padding(.horizontal)

            // Left / Drag / Right mouse buttons
            HStack(spacing: 10) {
                Button {
                    client.click(button: "left")
                } label: {
                    Text("Click Trái")
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    isDragging.toggle()
                    client.click(button: "left", action: isDragging ? "down" : "up")
                } label: {
                    Image(systemName: isDragging ? "lock.fill" : "hand.tap")
                        .frame(width: 56, height: 52)
                        .background(isDragging ? Color.accentColor.opacity(0.25) : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    client.click(button: "right")
                } label: {
                    Text("Click Phải")
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .padding(.top, 8)
    }
}

private struct ScreenTab: View {
    enum TouchMode: String, CaseIterable {
        case touch = "Chạm"
        case scroll = "Cuộn"
        case pan = "Di chuyển"
    }

    @EnvironmentObject private var client: RemoteClient
    @State private var zoom: CGFloat = 1.0
    @State private var lastZoom: CGFloat = 1.0
    @State private var pan: CGSize = .zero
    @State private var lastPan: CGSize = .zero
    @State private var touchMode: TouchMode = .touch
    @State private var isDraggingPC = false
    @State private var lastScrollY: CGFloat = 0

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { outer in
                ZStack {
                    Color.black
                    if let image = client.latestFrame {
                        let aspect = max(0.1, image.size.width / max(1, image.size.height))
                        let fitted = fittedSize(for: outer.size, aspect: aspect)

                        Image(uiImage: image)
                            .resizable()
                            .frame(width: fitted.width, height: fitted.height)
                            .contentShape(Rectangle())
                            .gesture(
                                SpatialTapGesture(count: 2)
                                    .onEnded { value in
                                        let (nx, ny) = normalizedPoint(value.location, in: fitted)
                                        client.moveMouseAbsolute(nx: nx, ny: ny)
                                        client.click(button: "left", action: "double")
                                    }
                            )
                            .simultaneousGesture(
                                SpatialTapGesture(count: 1)
                                    .onEnded { value in
                                        let (nx, ny) = normalizedPoint(value.location, in: fitted)
                                        client.moveMouseAbsolute(nx: nx, ny: ny)
                                        client.click(button: "left")
                                    }
                            )
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.45)
                                    .sequenced(before: DragGesture(minimumDistance: 0))
                                    .onEnded { value in
                                        if case .second(true, let drag) = value, let loc = drag?.location {
                                            let (nx, ny) = normalizedPoint(loc, in: fitted)
                                            client.moveMouseAbsolute(nx: nx, ny: ny)
                                        }
                                        client.click(button: "right")
                                    }
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 8)
                                    .onChanged { value in
                                        switch touchMode {
                                        case .touch:
                                            let (nx, ny) = normalizedPoint(value.location, in: fitted)
                                            if !isDraggingPC {
                                                let (sx, sy) = normalizedPoint(value.startLocation, in: fitted)
                                                client.moveMouseAbsolute(nx: sx, ny: sy)
                                                client.click(button: "left", action: "down")
                                                isDraggingPC = true
                                            }
                                            client.moveMouseAbsolute(nx: nx, ny: ny)
                                        case .scroll:
                                            let deltaY = value.translation.height - lastScrollY
                                            lastScrollY = value.translation.height
                                            client.scroll(dy: Int(deltaY * 4))
                                        case .pan:
                                            pan = CGSize(
                                                width: lastPan.width + value.translation.width,
                                                height: lastPan.height + value.translation.height
                                            )
                                        }
                                    }
                                    .onEnded { _ in
                                        if isDraggingPC {
                                            client.click(button: "left", action: "up")
                                            isDraggingPC = false
                                        }
                                        lastScrollY = 0
                                        lastPan = pan
                                    }
                            )
                            .scaleEffect(zoom)
                            .offset(pan)
                    } else {
                        ProgressView("Đang tải màn hình PC...")
                            .tint(.white)
                            .foregroundStyle(.white)
                    }
                }
                .clipped()
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            zoom = min(max(lastZoom * value.magnification, 1.0), 4.0)
                        }
                        .onEnded { _ in
                            lastZoom = zoom
                            if zoom <= 1.01 {
                                pan = .zero
                                lastPan = .zero
                            }
                        }
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding(.horizontal, 6)

            // Touch mode selector
            Picker("Chế độ chạm", selection: $touchMode) {
                ForEach(TouchMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            HStack(spacing: 10) {
                Button("Trái") { client.click(button: "left") }
                    .buttonStyle(.bordered)
                Button("Đúp") { client.click(button: "left", action: "double") }
                    .buttonStyle(.bordered)
                Button("Phải") { client.click(button: "right") }
                    .buttonStyle(.bordered)
                Button("Reset") {
                    zoom = 1.0
                    lastZoom = 1.0
                    pan = .zero
                    lastPan = .zero
                }
                .buttonStyle(.bordered)
            }
            .padding(.bottom, 6)
        }
        .padding(.top, 4)
    }

    private func fittedSize(for container: CGSize, aspect: CGFloat) -> CGSize {
        let w = max(1, container.width)
        let h = max(1, container.height)
        if w / h > aspect {
            return CGSize(width: h * aspect, height: h)
        } else {
            return CGSize(width: w, height: w / aspect)
        }
    }

    private func normalizedPoint(_ point: CGPoint, in size: CGSize) -> (Double, Double) {
        let nx = min(max(Double(point.x / max(1, size.width)), 0), 1)
        let ny = min(max(Double(point.y / max(1, size.height)), 0), 1)
        return (nx, ny)
    }
}

private struct KeyboardTab: View {
    @EnvironmentObject private var client: RemoteClient
    @State private var textInput = ""
    @State private var activeMods: Set<String> = []

    private let modKeys = ["ctrl", "alt", "shift", "win"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Nhập văn bản (hỗ trợ tiếng Việt)")
                    .font(.headline)

                HStack {
                    TextField("Gõ nội dung để gửi sang PC...", text: $textInput)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.send)
                        .onSubmit { sendAndClear() }
                    Button("Gửi") { sendAndClear() }
                        .buttonStyle(.borderedProminent)
                }

                Divider()

                Text("Phím giữ (Modifier)")
                    .font(.headline)
                HStack(spacing: 8) {
                    ForEach(modKeys, id: \.self) { mod in
                        Button(mod.uppercased()) {
                            if activeMods.contains(mod) {
                                activeMods.remove(mod)
                            } else {
                                activeMods.insert(mod)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(activeMods.contains(mod) ? .accentColor : .secondary)
                    }
                }

                Text("Phím đặc biệt")
                    .font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74))], spacing: 8) {
                    ForEach([
                        ("Esc", "esc"), ("Tab", "tab"), ("Enter", "enter"),
                        ("Bksp", "backspace"), ("Del", "delete"), ("Space", "space"),
                        ("Home", "home"), ("End", "end"), ("PgUp", "pageup"),
                        ("PgDn", "pagedown"), ("←", "left"), ("↑", "up"),
                        ("↓", "down"), ("→", "right")
                    ], id: \.1) { label, code in
                        Button(label) {
                            client.sendKey(code, mods: Array(activeMods))
                        }
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding()
        }
    }

    private func sendAndClear() {
        let content = textInput
        guard !content.isEmpty else { return }
        client.sendText(content)
        textInput = ""
    }
}

private struct ShortcutChip: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground), in: Capsule())
    }
}
