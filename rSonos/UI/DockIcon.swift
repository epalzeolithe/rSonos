import SwiftUI

/// Icône du Dock seulement quand une fenêtre est à l'écran : fenêtre fermée ou réduite, l'app ne vit
/// plus que dans la barre des menus.
enum DockIcon {
    private static var observers: [NSObjectProtocol] = []

    static func install() {
        let center = NotificationCenter.default
        let shown: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification]
        let hidden: [Notification.Name] = [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification]
        for name in shown + hidden {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                // Une fenêtre qui se ferme est encore visible pendant la notification : on l'exclut.
                let closing = name == NSWindow.willCloseNotification ? note.object as? NSWindow : nil
                MainActor.assumeIsolated { update(excluding: closing) }
            })
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            update(excluding: nil)
            if NSApp.activationPolicy() == .regular { NSApp.activate() }
        }
    }

    /// Fenêtres « réelles » (pas le panneau de la barre des menus).
    private static func update(excluding closing: NSWindow?) {
        let visible = NSApp.windows.contains { $0 !== closing && $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    /// Rouvre la fenêtre principale (y compris réduite, devenue invisible sans icône dans le Dock).
    static func showMainWindow(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        if let window = NSApp.windows.first(where: { $0.isMiniaturized && $0.canBecomeMain }) {
            window.deminiaturize(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate()
    }
}
