import AppKit
import SwiftUI

@main
struct QwenWhisperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var controller = AppDelegate.controller

    var body: some Scene {
        MenuBarExtra("QwenWhisper", systemImage: controller.status.systemImage) {
            MenuBarContentView(controller: controller)
                .frame(width: 360)
        }
        .menuBarExtraStyle(.window)

        // ponytail: plain Window instead of Settings scene — openSettings() is unreliable from an accessory MenuBarExtra.
        Window("QwenWhisper Settings", id: "settings") {
            SettingsView(controller: controller)
        }

        Window("Diagnostics", id: "diagnostics") {
            DiagnosticsView(controller: controller)
                .frame(minWidth: 540, minHeight: 420)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Started here, not from the menu's onAppear: that only fires once the menu is opened,
    // so the hotkey and model preload would wait for the first click.
    @MainActor static let controller = AppController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Self.controller.start()
    }
}
