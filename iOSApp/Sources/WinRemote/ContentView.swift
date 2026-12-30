import LocalAuthentication
import SwiftUI
import UIKit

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
                        TextField("IP (ví dụ 192.168.101.111)", text: $client.host)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if !client.recentHosts.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(client.recentHosts, id: \.self) { ip in
                                    Button(ip) {
                                        client.host = ip
                                    }
                                    .font(.caption.monospaced())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        client.host == ip ? Color.accentColor.opacity(0.2) : Color(.tertiarySystemBackground),
                                        in: Capsule()
                                    )
                                }
                            }
                            .padding(.vertical, 2)
                        }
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
                    if client.isBusyConnecting {
                        HStack {
                            ProgressView()
                                .padding(.trailing, 8)
                            Text("Đang kết nối...")
                            Spacer()
                            Button("Hủy", role: .destructive) {
                                client.cancelConnecting()
                            }
                        }
                    } else {
                        Button {
                            client.connect()
                        } label: {
                            HStack {
                                Spacer()
                                Text("Kết nối")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                    }
                }

                if case .failed(let message) = client.state {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }

                Section("Hướng dẫn nhanh") {
                    Text("1. Chạy WindowsAgent trên máy tính Windows.\n2. Dùng Tailscale (100.90.190.92) để bảo mật tối đa — Wi-Fi LAN bị khóa mặc định chống hacker Wi-Fi.\n3. PIN được lưu trong iOS Keychain và xác thực bằng HMAC-SHA256 (không gửi PIN thô).")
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
    @State private var showPowerSheet = false
    @State private var showFullscreenScreen = false
    @State private var dataSaverMode = false

    private var machineName: String {
        if case .connected(let name) = client.state { return name }
        return "PC"
    }

    private func runProtectedAction(_ action: @escaping @MainActor () -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            action()
            return
        }
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "Xác nhận trước khi thực hiện thao tác nguồn trên PC"
        ) { success, _ in
            if success {
                Task { @MainActor in action() }
            }
        }
    }

    private func applyStreamProfile() {
        if dataSaverMode {
            // H.264 30 FPS, 1280px, ~1200 kbps (~85% less 5G data than JPEG!)
            client.startScreenStream(fps: 30, maxWidth: 1280, quality: 65, codec: "h264", bitrateKbps: 1200)
        } else {
            // H.264 60 FPS Full HD for Wi-Fi LAN (hardware QSV + VideoToolbox)
            client.startScreenStream(fps: 60, maxWidth: 1920, quality: 75, codec: "h264", bitrateKbps: 3500)
        }
    }

    var body: some View {
        ZStack {
            NavigationStack {
                TabView(selection: $selectedTab) {
                    TrackpadTab()
                        .tabItem { Label("Trackpad", systemImage: "hand.point.up.left") }
                        .tag(0)

                    Color.black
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
                    Button("Ngủ (Sleep)") { runProtectedAction { client.systemAction("sleep") } }
                    Button("Khởi động lại (Restart)", role: .destructive) { runProtectedAction { client.systemAction("restart") } }
                    Button("Tắt máy (Shutdown)", role: .destructive) { runProtectedAction { client.systemAction("shutdown") } }
                    Button("Hủy", role: .cancel) {}
                }
                .onChange(of: selectedTab) { _, newTab in
                    if newTab == 1 {
                        dataSaverMode = client.isLikelyRemoteNetwork
                        showFullscreenScreen = true
                        applyStreamProfile()
                    }
                }
            }

            if showFullscreenScreen {
                FullscreenScreenView(
                    dataSaverMode: $dataSaverMode,
                    onToggleQuality: {
                        dataSaverMode.toggle()
                        applyStreamProfile()
                    },
                    onClose: {
                        showFullscreenScreen = false
                        selectedTab = 0
                        client.stopScreenStream()
                    }
                )
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showFullscreenScreen)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && showFullscreenScreen && client.isConnected {
                applyStreamProfile()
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

private struct FullscreenScreenView: View {
    @EnvironmentObject private var client: RemoteClient
    @Binding var dataSaverMode: Bool
    let onToggleQuality: () -> Void
    let onClose: () -> Void

    @State private var showControls = false
    @State private var showKeyboard = false
    @State private var fillScreen = false
    @State private var dragLock = false
    @State private var resetTrigger = 0

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                TouchScreenCanvas(
                    image: client.latestFrame,
                    fillScreen: fillScreen,
                    dragLock: dragLock,
                    resetTrigger: resetTrigger,
                    onMoveAbs: { nx, ny in
                        client.moveMouseAbsolute(nx: nx, ny: ny)
                    },
                    onClick: { button, action in
                        client.click(button: button, action: action)
                    },
                    onScroll: { dx, dy in
                        client.scroll(dx: dx, dy: dy)
                    }
                )
                .ignoresSafeArea()

                if client.latestFrame == nil {
                    ProgressView("Đang tải màn hình PC...")
                        .tint(.white)
                        .foregroundStyle(.white)
                }

                // Minimal floating controls (top-right)
                VStack {
                    HStack(spacing: 8) {
                        Spacer()

                        if showControls {
                            HStack(spacing: 6) {
                                FloatingIconButton(icon: "xmark", tint: .red) {
                                    requestOrientation(.portrait)
                                    onClose()
                                }

                                FloatingIconButton(
                                    icon: isLandscape ? "iphone" : "iphone.landscape",
                                    tint: .white
                                ) {
                                    requestOrientation(isLandscape ? .portrait : .landscapeRight)
                                }

                                FloatingIconButton(icon: "keyboard", tint: .white) {
                                    showKeyboard = true
                                }

                                FloatingIconButton(
                                    icon: dragLock ? "hand.draw.fill" : "hand.draw",
                                    tint: dragLock ? .blue : .white
                                ) {
                                    dragLock.toggle()
                                }

                                Button(action: onToggleQuality) {
                                    Text(dataSaverMode ? "5G" : "HD")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(dataSaverMode ? .green : .yellow)
                                        .frame(width: 34, height: 34)
                                        .background(Color.white.opacity(0.12), in: Circle())
                                }

                                FloatingIconButton(
                                    icon: fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                    tint: fillScreen ? .blue : .white
                                ) {
                                    fillScreen.toggle()
                                    resetTrigger &+= 1
                                }

                                FloatingIconButton(icon: "contextualmenu.and.cursorarrow", tint: .white) {
                                    client.click(button: "right")
                                }

                                FloatingIconButton(icon: "arrow.counterclockwise", tint: .white) {
                                    resetTrigger &+= 1
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .environment(\.colorScheme, .dark)
                        }

                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showControls.toggle()
                            }
                        } label: {
                            Image(systemName: showControls ? "chevron.right.circle.fill" : "ellipsis.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(.white.opacity(showControls ? 0.95 : 0.45))
                                .padding(6)
                        }
                    }
                    .padding(.top, isLandscape ? 8 : 10)
                    .padding(.trailing, isLandscape ? 12 : 10)

                    Spacer()

                    // Compact hint in portrait mode only (bottom black area, never covers screen)
                    if !isLandscape {
                        HStack(spacing: 14) {
                            Label("Chạm: Click", systemImage: "hand.tap")
                            Label("Vuốt: Cuộn", systemImage: "arrow.up.and.down")
                            Label("2 ngón: Zoom", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.bottom, 16)
                    }
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showKeyboard) {
            NavigationStack {
                KeyboardTab()
                    .navigationTitle("Bàn phím")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Xong") { showKeyboard = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}

private struct FloatingIconButton: View {
    let icon: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.12), in: Circle())
        }
    }
}

private struct TouchScreenCanvas: UIViewRepresentable {
    let image: UIImage?
    let fillScreen: Bool
    let dragLock: Bool
    let resetTrigger: Int
    let onMoveAbs: @MainActor (Double, Double) -> Void
    let onClick: @MainActor (String, String) -> Void
    let onScroll: @MainActor (Int, Int) -> Void

    func makeUIView(context: Context) -> TouchScreenUIView {
        let view = TouchScreenUIView()
        view.onMoveAbs = onMoveAbs
        view.onClick = onClick
        view.onScroll = onScroll
        view.fillScreen = fillScreen
        view.dragLock = dragLock
        view.image = image
        return view
    }

    func updateUIView(_ uiView: TouchScreenUIView, context: Context) {
        uiView.onMoveAbs = onMoveAbs
        uiView.onClick = onClick
        uiView.onScroll = onScroll
        uiView.fillScreen = fillScreen
        uiView.dragLock = dragLock
        uiView.image = image
        if uiView.lastResetTrigger != resetTrigger {
            uiView.lastResetTrigger = resetTrigger
            uiView.resetZoom()
        }
    }
}

@MainActor
private final class TouchScreenUIView: UIView {
    var onMoveAbs: ((Double, Double) -> Void)?
    var onClick: ((String, String) -> Void)?
    var onScroll: ((Int, Int) -> Void)?

    var fillScreen: Bool = false {
        didSet {
            if oldValue != fillScreen { setNeedsLayout() }
        }
    }
    var dragLock: Bool = false
    var lastResetTrigger: Int = 0

    var image: UIImage? {
        didSet {
            imageView.image = image
            if oldValue?.size != image?.size {
                setNeedsLayout()
            }
        }
    }

    private let imageView = UIImageView()
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    private var zoomScale: CGFloat = 1.0
    private var panOffset: CGSize = .zero
    private var baseFittedSize: CGSize = .zero

    // Active touch tracking
    private var singleTouch: UITouch?
    private var singleStartPoint: CGPoint = .zero
    private var singleLastPoint: CGPoint = .zero
    private var singleMoved = false
    private var singleIsScrolling = false
    private var singleIsDraggingPC = false
    private var singleLongPressFired = false
    private var longPressWorkItem: DispatchWorkItem?

    // Double tap / double-tap-and-drag detection
    private var lastTapTime: CFTimeInterval = 0
    private var lastTapPoint: CGPoint = .zero
    private var pendingSingleTapWorkItem: DispatchWorkItem?
    private var isSecondTapDown = false

    // Two-finger zoom/pan/right-click tracking
    private var isTwoFingerActive = false
    private var twoFingerStartDistance: CGFloat = 0
    private var twoFingerStartZoom: CGFloat = 1.0
    private var twoFingerStartMid: CGPoint = .zero
    private var twoFingerStartPan: CGSize = .zero
    private var twoFingerMoved = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        clipsToBounds = true

        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateImageFrame()
    }

    func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
        UIView.animate(withDuration: 0.18) {
            self.updateImageFrame()
        }
    }

    private func computeBaseFittedSize() -> CGSize {
        let w = max(1, bounds.width)
        let h = max(1, bounds.height)
        guard let img = image, img.size.width > 0, img.size.height > 0 else {
            return CGSize(width: w, height: h)
        }
        let aspect = img.size.width / img.size.height
        if fillScreen {
            if w / h > aspect {
                return CGSize(width: w, height: w / aspect)
            } else {
                return CGSize(width: h * aspect, height: h)
            }
        } else {
            if w / h > aspect {
                return CGSize(width: h * aspect, height: h)
            } else {
                return CGSize(width: w, height: w / aspect)
            }
        }
    }

    private func clampPan(_ offset: CGSize, zoom: CGFloat, base: CGSize) -> CGSize {
        let scaledW = base.width * zoom
        let scaledH = base.height * zoom
        let maxX = max(0, (scaledW - bounds.width) / 2)
        let maxY = max(0, (scaledH - bounds.height) / 2)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }

    private func updateImageFrame() {
        baseFittedSize = computeBaseFittedSize()
        panOffset = clampPan(panOffset, zoom: zoomScale, base: baseFittedSize)
        let scaledW = baseFittedSize.width * zoomScale
        let scaledH = baseFittedSize.height * zoomScale
        imageView.frame = CGRect(
            x: (bounds.width - scaledW) / 2 + panOffset.width,
            y: (bounds.height - scaledH) / 2 + panOffset.height,
            width: scaledW,
            height: scaledH
        )
    }

    private func normalizedPoint(for viewPoint: CGPoint) -> (Double, Double) {
        let f = imageView.frame
        let nx = min(max(Double((viewPoint.x - f.minX) / max(1, f.width)), 0), 1)
        let ny = min(max(Double((viewPoint.y - f.minY) / max(1, f.height)), 0), 1)
        return (nx, ny)
    }

    private func showRipple(at point: CGPoint, color: UIColor = .white) {
        let size: CGFloat = 34
        let ring = UIView(frame: CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size))
        ring.layer.cornerRadius = size / 2
        ring.layer.borderColor = color.withAlphaComponent(0.75).cgColor
        ring.layer.borderWidth = 2
        ring.isUserInteractionEnabled = false
        ring.transform = CGAffineTransform(scaleX: 0.45, y: 0.45)
        addSubview(ring)
        UIView.animate(withDuration: 0.24, animations: {
            ring.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
            ring.alpha = 0
        }, completion: { _ in
            ring.removeFromSuperview()
        })
    }

    private func cancelLongPress() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
    }

    private func endPCDragIfNeeded() {
        if singleIsDraggingPC {
            onClick?("left", "up")
            singleIsDraggingPC = false
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let allTouches = event?.allTouches else { return }
        let active = Array(allTouches.filter { $0.phase != .ended && $0.phase != .cancelled })

        if active.count >= 2 {
            // Transition immediately into 2-finger zoom / pan / right-click
            cancelLongPress()
            pendingSingleTapWorkItem?.cancel()
            pendingSingleTapWorkItem = nil
            endPCDragIfNeeded()
            singleTouch = nil
            isSecondTapDown = false

            let p1 = active[0].location(in: self)
            let p2 = active[1].location(in: self)
            isTwoFingerActive = true
            twoFingerStartDistance = max(10, hypot(p2.x - p1.x, p2.y - p1.y))
            twoFingerStartZoom = zoomScale
            twoFingerStartMid = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)
            twoFingerStartPan = panOffset
            twoFingerMoved = false
            return
        }

        if active.count == 1, let touch = active.first {
            let loc = touch.location(in: self)
            singleTouch = touch
            singleStartPoint = loc
            singleLastPoint = loc
            singleMoved = false
            singleIsScrolling = false
            singleLongPressFired = false

            let now = CACurrentMediaTime()
            let distToLastTap = hypot(loc.x - lastTapPoint.x, loc.y - lastTapPoint.y)
            if now - lastTapTime < 0.28 && distToLastTap < 36 {
                isSecondTapDown = true
                pendingSingleTapWorkItem?.cancel()
                pendingSingleTapWorkItem = nil
            } else {
                isSecondTapDown = false
            }

            // Start long-press timer for right click (when not in dragLock)
            cancelLongPress()
            if !dragLock && !isSecondTapDown {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.singleTouch === touch, !self.singleMoved, !self.isTwoFingerActive else { return }
                    self.singleLongPressFired = true
                    self.haptic.impactOccurred()
                    let (nx, ny) = self.normalizedPoint(for: loc)
                    self.onMoveAbs?(nx, ny)
                    self.onClick?("right", "click")
                    self.showRipple(at: loc, color: .systemOrange)
                }
                longPressWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let allTouches = event?.allTouches else { return }
        let active = Array(allTouches.filter { $0.phase != .ended && $0.phase != .cancelled })

        if isTwoFingerActive && active.count >= 2 {
            let p1 = active[0].location(in: self)
            let p2 = active[1].location(in: self)
            let dist = max(10, hypot(p2.x - p1.x, p2.y - p1.y))
            let mid = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)

            if abs(dist - twoFingerStartDistance) > 8 || hypot(mid.x - twoFingerStartMid.x, mid.y - twoFingerStartMid.y) > 8 {
                twoFingerMoved = true
            }

            let newZoom = min(max(twoFingerStartZoom * (dist / twoFingerStartDistance), 1.0), 4.0)
            let zoomRatio = newZoom / max(0.01, twoFingerStartZoom)
            let anchorX = twoFingerStartMid.x - bounds.midX
            let anchorY = twoFingerStartMid.y - bounds.midY

            let adjustedPanX = twoFingerStartPan.width * zoomRatio + anchorX * (1 - zoomRatio) + (mid.x - twoFingerStartMid.x)
            let adjustedPanY = twoFingerStartPan.height * zoomRatio + anchorY * (1 - zoomRatio) + (mid.y - twoFingerStartMid.y)

            zoomScale = newZoom
            panOffset = CGSize(width: adjustedPanX, height: adjustedPanY)
            updateImageFrame()
            return
        }

        if active.count == 1, let touch = singleTouch, active[0] === touch, !singleLongPressFired {
            let loc = touch.location(in: self)
            let totalMove = hypot(loc.x - singleStartPoint.x, loc.y - singleStartPoint.y)

            if !singleMoved && totalMove > 7 {
                singleMoved = true
                cancelLongPress()

                if dragLock || isSecondTapDown {
                    let (sx, sy) = normalizedPoint(for: singleStartPoint)
                    onMoveAbs?(sx, sy)
                    onClick?("left", "down")
                    singleIsDraggingPC = true
                } else {
                    // Natural 1-finger scrolling right under the finger
                    let (sx, sy) = normalizedPoint(for: singleStartPoint)
                    onMoveAbs?(sx, sy)
                    singleIsScrolling = true
                }
            }

            if singleIsDraggingPC {
                let (nx, ny) = normalizedPoint(for: loc)
                onMoveAbs?(nx, ny)
            } else if singleIsScrolling {
                let dx = loc.x - singleLastPoint.x
                let dy = loc.y - singleLastPoint.y
                let scrollY = Int((dy * 4.2).rounded())
                let scrollX = Int((-dx * 3.0).rounded())
                if scrollX != 0 || scrollY != 0 {
                    onScroll?(scrollX, scrollY)
                }
            }

            singleLastPoint = loc
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let allTouches = event?.allTouches else { return }
        let remaining = allTouches.filter { $0.phase != .ended && $0.phase != .cancelled }

        if isTwoFingerActive {
            if remaining.isEmpty {
                if !twoFingerMoved {
                    haptic.impactOccurred()
                    let (nx, ny) = normalizedPoint(for: twoFingerStartMid)
                    onMoveAbs?(nx, ny)
                    onClick?("right", "click")
                    showRipple(at: twoFingerStartMid, color: .systemOrange)
                } else if zoomScale <= 1.02 {
                    resetZoom()
                }
                isTwoFingerActive = false
            }
            return
        }

        cancelLongPress()

        if let touch = singleTouch, touches.contains(touch) {
            let loc = touch.location(in: self)

            if singleIsDraggingPC {
                endPCDragIfNeeded()
            } else if !singleMoved && !singleLongPressFired {
                if isSecondTapDown {
                    let (nx, ny) = normalizedPoint(for: loc)
                    onMoveAbs?(nx, ny)
                    onClick?("left", "double")
                    showRipple(at: loc, color: .systemBlue)
                    lastTapTime = 0
                } else {
                    lastTapTime = CACurrentMediaTime()
                    lastTapPoint = loc
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        let (nx, ny) = self.normalizedPoint(for: loc)
                        self.onMoveAbs?(nx, ny)
                        self.onClick?("left", "click")
                        self.showRipple(at: loc, color: .white)
                    }
                    pendingSingleTapWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
                }
            }

            singleTouch = nil
            singleIsScrolling = false
            isSecondTapDown = false
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelLongPress()
        pendingSingleTapWorkItem?.cancel()
        pendingSingleTapWorkItem = nil
        endPCDragIfNeeded()
        singleTouch = nil
        singleIsScrolling = false
        isSecondTapDown = false
        isTwoFingerActive = false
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
