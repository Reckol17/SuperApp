import SwiftUI

extension Notification.Name {
    static let kickIzleForceShutdown = Notification.Name("SuperApp.KickIzle.ForceShutdown")
}

enum KickIzleModule {
    private static var isBootstrapped = false

    static func bootstrapIfNeeded() {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        KickLocalProxyServer.shared.ensureRunning()
        KickCloudSyncService.shared.start()
    }

    static func shutdown() {
        isBootstrapped = false
        NotificationCenter.default.post(name: .kickIzleForceShutdown, object: nil)
        KickCloudSyncService.shared.stop()
        KickService.shared.cancelAllRequests()
        KickLocalProxyServer.shared.shutdownAndCleanup()
    }

    static let descriptor = MiniAppDescriptor(
        id: "kickizle",
        title: "KickIzle",
        subtitle: "Hype VOD, canlı yayın & sohbet",
        systemImage: "play.tv.fill",
        assetImage: "KickIzleIcon",
        gradientColors: [
            Color(red: 0.33, green: 0.99, blue: 0.09),
            Color(red: 0.07, green: 0.45, blue: 0.14)
        ],
        badge: "KICK",
        onLaunch: {
            bootstrapIfNeeded()
        },
        onShutdown: {
            shutdown()
        }
    ) { onExit in
        KickRootView(onExit: onExit)
    }
}
