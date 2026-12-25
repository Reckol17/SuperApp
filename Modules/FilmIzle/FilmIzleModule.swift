import SwiftUI

extension Notification.Name {
    static let filmIzleForceShutdown = Notification.Name("SuperApp.FilmIzle.ForceShutdown")
}

enum FilmIzleModule {
    private static var isBootstrapped = false

    static func bootstrapIfNeeded() {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        LocalProxyServer.shared.ensureRunning()
        RemoteConfigManager.shared.refreshFromRemote()
        if !WatchHistoryStore.shared.getSyncKey().isEmpty {
            DispatchQueue.global(qos: .utility).async {
                _ = WatchHistoryStore.shared.syncPullAndMerge()
            }
        }
    }

    static func shutdown() {
        isBootstrapped = false
        NotificationCenter.default.post(name: .filmIzleForceShutdown, object: nil)
        LocalProxyServer.shared.shutdownAndCleanup()
        CatalogService.shared.cancelAllRequests()
        WatchHistoryStore.shared.cancelSyncRequests()
        RemoteConfigManager.shared.cancelRequests()
        WebViewHTMLFetcher.shared.teardown()
        DoHHTTPClient.shared.clearCache()
        DiziDomainFinder.clearCache()
        DizipalDomainFinder.clearCache()
        DizipalOrjDomainFinder.clearCache()
        DDiziBoxDomainFinder.clearCache()
    }

    static let descriptor = MiniAppDescriptor(
        id: "filmizle",
        title: "FilmIzle",
        subtitle: "Dizi & film izle, kaldığın yerden devam et",
        systemImage: "film.stack.fill",
        assetImage: "FilmIzleIcon",
        gradientColors: [
            Color(red: 0.96, green: 0.24, blue: 0.49),
            Color(red: 0.58, green: 0.16, blue: 0.88)
        ],
        badge: "HD",
        onLaunch: {
            bootstrapIfNeeded()
        },
        onShutdown: {
            shutdown()
        }
    ) { onExit in
        RootTabView(onExit: onExit)
    }
}
