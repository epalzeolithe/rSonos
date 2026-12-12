import SwiftUI

@main
struct rSonosApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        Window("rSonos", id: "main") {
            MainWindow()
                .environment(appDelegate.model)
                .frame(minWidth: 700, minHeight: 380)
        }
        .defaultSize(width: 760, height: 560)
        .defaultLaunchBehavior(.presented)

        MenuBarExtra {
            MenuPanel()
                .environment(appDelegate.model)
        } label: {
            MenuBarIcon().environment(appDelegate.model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(appDelegate.model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        model.launch()
        DockIcon.install()
    }

    /// Avant de quitter, on arrête les enceintes qui jouent encore nos flux.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        Task {
            await model.stopForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct MenuBarIcon: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Image(nsImage: model.playingCount > 0 ? MenuBarImage.playing : MenuBarImage.idle)
            .accessibilityLabel("rSonos")
    }
}
