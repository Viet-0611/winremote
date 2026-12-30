import CryptoKit
import Foundation
import SwiftUI
import UIKit

@MainActor
final class RemoteClient: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case authenticating
        case connected(machine: String)
        case failed(String)
    }

    @Published var state: ConnectionState = .disconnected
    @Published var latestFrame: UIImage?
    @Published var screenWidth: Int = 1920
    @Published var screenHeight: Int = 1080
    @Published var sensitivity: Double = 1.6

    @Published var host: String {
        didSet { UserDefaults.standard.set(host, forKey: "winremote.host") }
    }
    @Published var port: String {
        didSet { UserDefaults.standard.set(port, forKey: "winremote.port") }
    }
    @Published var pin: String {
        didSet { KeychainHelper.save(pin, for: "winremote.pin") }
    }
    @Published var recentHosts: [String]

    private let session: URLSession
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var connectionGeneration: Int = 0
    private var lastActivityTime: ContinuousClock.Instant = .now
    private var isDecodingFrame = false
    private var pendingFrameData: Data?
    private var h264Decoder: H264Decoder?

    var isLikelyRemoteNetwork: Bool {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return h.hasPrefix("100.")
    }

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    var isBusyConnecting: Bool {
        state == .connecting || state == .authenticating
    }

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let savedHost = UserDefaults.standard.string(forKey: "winremote.host") ?? "100.90.190.92"
        self.host = savedHost
        self.port = UserDefaults.standard.string(forKey: "winremote.port") ?? "8765"

        // Load PIN from iOS Keychain (migrate once from legacy UserDefaults if present)
        if let keychainPin = KeychainHelper.load(for: "winremote.pin") {
            self.pin = keychainPin
        } else if let legacyPin = UserDefaults.standard.string(forKey: "winremote.pin"), !legacyPin.isEmpty {
            self.pin = legacyPin
            KeychainHelper.save(legacyPin, for: "winremote.pin")
            UserDefaults.standard.removeObject(forKey: "winremote.pin")
        } else {
            self.pin = ""
        }

        let savedRecent = UserDefaults.standard.stringArray(forKey: "winremote.recentHosts") ?? []
        if savedRecent.isEmpty {
            self.recentHosts = ["100.90.190.92", "192.168.101.111"]
        } else {
            self.recentHosts = savedRecent
        }
    }

    func connect() {
        cancelConnectionInternal(resetState: false)

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPin = pin.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedHost.isEmpty,
              let portNum = Int(trimmedPort), portNum > 0, portNum <= 65535,
              let url = URL(string: "ws://\(trimmedHost):\(trimmedPort)/ws") else {
            state = .failed("Địa chỉ IP hoặc cổng không hợp lệ")
            return
        }

        connectionGeneration &+= 1
        let gen = connectionGeneration

        state = .connecting
        lastActivityTime = .now

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        state = .authenticating
        // Wait for server's auth_challenge nonce before sending HMAC-SHA256 proof (never sends raw PIN!)
        listen(task: task, generation: gen)

        // Hard timeout so UI never hangs forever on "Đang kết nối..."
        connectTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(6))
            } catch {
                return
            }
            guard let self, self.connectionGeneration == gen, !self.isConnected else { return }
            self.failConnection(
                generation: gen,
                message: "Hết thời gian chờ kết nối tới \(trimmedHost):\(trimmedPort). Kiểm tra WindowsAgent, Wi-Fi hoặc Tailscale."
            )
        }
    }

    func cancelConnecting() {
        disconnect()
    }

    func disconnect() {
        cancelConnectionInternal(resetState: true)
    }

    private func cancelConnectionInternal(resetState: Bool) {
        connectionGeneration &+= 1
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        isDecodingFrame = false
        pendingFrameData = nil
        h264Decoder?.reset()
        latestFrame = nil
        if resetState {
            state = .disconnected
        }
    }

    private func failConnection(generation: Int, message: String) {
        guard connectionGeneration == generation else { return }
        cancelConnectionInternal(resetState: false)
        state = .failed(message)
    }

    private func recordRecentHost(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = recentHosts.filter { $0 != trimmed }
        list.insert(trimmed, at: 0)
        if list.count > 4 {
            list = Array(list.prefix(4))
        }
        recentHosts = list
        UserDefaults.standard.set(list, forKey: "winremote.recentHosts")
    }

    private func startHeartbeat(generation: Int) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(8))
                } catch {
                    break
                }
                guard let self, self.connectionGeneration == generation, self.isConnected else { break }

                let elapsed = self.lastActivityTime.duration(to: .now)
                if elapsed > .seconds(24) {
                    self.failConnection(
                        generation: generation,
                        message: "Mất phản hồi từ máy tính Windows. Hãy kết nối lại."
                    )
                    break
                }
                self.sendJSON(["type": "ping"])
            }
        }
    }

    private func listen(task: URLSessionWebSocketTask, generation: Int) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self, self.connectionGeneration == generation else { return }
                    self.lastActivityTime = .now

                    switch message {
                    case .string(let text):
                        await self.handleTextMessage(text, generation: generation)
                    case .data(let data):
                        if data.first == 0x02, data.count > 1 {
                            // Hardware H.264 Annex-B chunk via VideoToolbox
                            self.feedH264(data.subdata(in: 1..<data.count), generation: generation)
                        } else {
                            // JPEG fallback: keep only the newest frame to minimize latency
                            self.enqueueLatestFrame(data, generation: generation)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    guard let self else { return }
                    if !Task.isCancelled && self.connectionGeneration == generation {
                        self.failConnection(
                            generation: generation,
                            message: "Mất kết nối: \(error.localizedDescription)"
                        )
                    }
                    break
                }
            }
        }
    }

    private func feedH264(_ annexBData: Data, generation: Int) {
        if h264Decoder == nil {
            h264Decoder = H264Decoder { [weak self] image in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionGeneration == generation else { return }
                    self.latestFrame = image
                }
            }
        }
        h264Decoder?.feed(annexBData)
    }

    private func enqueueLatestFrame(_ data: Data, generation: Int) {
        if isDecodingFrame {
            // Overwrite older queued frame so latency never builds up
            pendingFrameData = data
            return
        }
        isDecodingFrame = true
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                UIImage(data: data)
            }.value
            guard let self else { return }
            if let image, self.connectionGeneration == generation {
                self.latestFrame = image
            }
            self.isDecodingFrame = false
            if let next = self.pendingFrameData, self.connectionGeneration == generation {
                self.pendingFrameData = nil
                self.enqueueLatestFrame(next, generation: generation)
            }
        }
    }

    private func handleTextMessage(_ text: String, generation: Int) async {
        guard connectionGeneration == generation,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "auth_challenge":
            guard let nonce = json["nonce"] as? String, !nonce.isEmpty else {
                failConnection(generation: generation, message: "Thiếu mã xác thực từ PC")
                return
            }
            let trimmedPin = pin.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = SymmetricKey(data: Data(trimmedPin.utf8))
            let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
            let proofHex = mac.map { String(format: "%02x", $0) }.joined()
            sendJSON(["type": "auth", "proof": proofHex])
        case "auth_ok":
            connectTimeoutTask?.cancel()
            connectTimeoutTask = nil
            let machine = (json["machine"] as? String) ?? "Windows PC"
            screenWidth = (json["width"] as? Int) ?? 1920
            screenHeight = (json["height"] as? Int) ?? 1080
            recordRecentHost(host)
            state = .connected(machine: machine)
            startHeartbeat(generation: generation)
        case "auth_error":
            let msg = (json["message"] as? String) ?? "Sai mã PIN"
            failConnection(generation: generation, message: msg)
        case "pong":
            lastActivityTime = .now
        default:
            break
        }
    }

    func moveMouse(dx: Double, dy: Double) {
        let sx = Int((dx * sensitivity).rounded())
        let sy = Int((dy * sensitivity).rounded())
        if sx == 0 && sy == 0 { return }
        sendJSON(["type": "mouse_move", "dx": sx, "dy": sy])
    }

    func moveMouseAbsolute(nx: Double, ny: Double) {
        sendJSON(["type": "mouse_abs", "x": nx, "y": ny])
    }

    func click(button: String = "left", action: String = "click") {
        sendJSON(["type": "mouse_click", "button": button, "action": action])
    }

    func scroll(dx: Int = 0, dy: Int) {
        if dx == 0 && dy == 0 { return }
        sendJSON(["type": "mouse_scroll", "dx": dx, "dy": dy])
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        sendJSON(["type": "text", "text": text])
    }

    func sendKey(_ key: String, mods: [String] = []) {
        var payload: [String: Any] = ["type": "key", "key": key]
        if !mods.isEmpty {
            payload["mods"] = mods
        }
        sendJSON(payload)
    }

    func startScreenStream(
        fps: Int = 30,
        maxWidth: Int = 1280,
        quality: Int = 70,
        codec: String = "h264",
        bitrateKbps: Int = 1200
    ) {
        h264Decoder?.reset()
        sendJSON([
            "type": "screen_start",
            "fps": fps,
            "maxWidth": maxWidth,
            "quality": quality,
            "codec": codec,
            "bitrate": bitrateKbps
        ])
    }

    func stopScreenStream() {
        h264Decoder?.reset()
        sendJSON(["type": "screen_stop"])
    }

    func systemAction(_ action: String) {
        sendJSON(["type": "system", "action": action])
    }

    private func sendJSON(_ object: [String: Any]) {
        guard let task = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        task.send(.string(text)) { _ in }
    }
}
