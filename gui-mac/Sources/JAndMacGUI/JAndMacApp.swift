import AppKit
import SwiftUI

@main
struct JAndMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("JAndMac", id: "main") {
            MainView()
                .environmentObject(state)
                .preferredColorScheme(.light) // 亮色显示：不随系统深色模式
                .frame(minWidth: 1060, minHeight: 700)
                .onAppear { appDelegate.state = state }
        }
        .defaultSize(width: 1220, height: 800)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var state: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        state?.cleanupForTermination()
        return .terminateNow
    }
}
