import AppKit
import SwiftUI

@main
struct TeleCloudApp: App {
    static let mainWindowID = "TeleCloudMainWindow"
    @NSApplicationDelegateAdaptor(TeleCloudLifecycle.self) private var lifecycle

    private var model: DriveModel { lifecycle.model }

    var body: some Scene {
        Window("TeleCloud", id: Self.mainWindowID) {
            MainWindow(model: model)
                .task { await model.restoreFolderSession() }
        }
        .defaultSize(width: 830, height: 560)

        Settings {
            StorageSettings(model: model)
        }

        MenuBarExtra {
            TeleCloudMenu(model: model)
        } label: {
            Label("TeleCloud", systemImage: model.settings.paused ? "icloud.slash" : "icloud")
        }
        .menuBarExtraStyle(.window)
    }
}


@MainActor
final class TeleCloudLifecycle: NSObject, NSApplicationDelegate {
    let model = DriveModel()
    private var quitting = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        Task {
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
