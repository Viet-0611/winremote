import Foundation
import SwiftUI
import UIKit

@main
struct WinRemoteApp: App {
    @StateObject private var client = RemoteClient()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(client)
        }
    }
}
