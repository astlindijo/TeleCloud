import SwiftUI

@main
struct TeleCloudApp: App {
    static let mainWindowID = "TeleCloudMainWindow"
    @State private var model = DriveModel()

    var body: some Scene {
        Window("TeleCloud", id: Self.mainWindowID) {
            MainWindow(model: model)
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
