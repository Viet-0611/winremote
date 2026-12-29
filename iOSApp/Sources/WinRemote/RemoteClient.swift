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
    @Published var pin: String = ""

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    init() {
        self.host = UserDefaults.standard.string(forKey: "winremote.host") ?? "192.168.1.10"
        self.port = UserDefaults.standard.string(forKey: "winremote.port") ?? "8765"
    }

    func connect() {
        disconnect()

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPin = pin.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedHost.isEmpty,
              let url = URL(string: "ws://\(trimmedHost):\(trimmedPort)/ws") else {
            state = .failed("Địa chỉ IP hoặc cổng không hợp lệ")
            return
        }

        state = .connecting
        let task = URLSession.shared.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        state = .authenticating
        sendJSON(["type": "auth", "pin": trimmedPin])
        listen(task: task)
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        latestFrame = nil
        state = .disconnected
    }

    private func listen(task: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    switch message {
                    case .string(let text):
                        await self.handleTextMessage(text)
                    case .data(let data):
                        if let image = UIImage(data: data) {
                            await MainActor.run {
                                self.latestFrame = image
                            }
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    guard let self else { return }
                    if !Task.isCancelled {
                        await MainActor.run {
                            self.state = .failed("Mất kết nối: \(error.localizedDescription)")
                            self.webSocketTask = nil
                        }
                    }
                    break
                }
            }
        }
    }

    private func handleTextMessage(_ text: String) async {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "auth_ok":
            let machine = (json["machine"] as? String) ?? "Windows PC"
            screenWidth = (json["width"] as? Int) ?? 1920
            screenHeight = (json["height"] as? Int) ?? 1080
            state = .connected(machine: machine)
        case "auth_error":
            let msg = (json["message"] as? String) ?? "Sai mã PIN"
            disconnect()
            state = .failed(msg)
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

    func startScreenStream(fps: Int = 10, maxWidth: Int = 1280, quality: Int = 55) {
        sendJSON([
            "type": "screen_start",
            "fps": fps,
            "maxWidth": maxWidth,
            "quality": quality
        ])
    }

    func stopScreenStream() {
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
