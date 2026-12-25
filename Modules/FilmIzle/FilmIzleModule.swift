import SwiftUI

enum FilmIzleModule {
    private static var isBootstrapped = false

    static func bootstrapIfNeeded() {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        LocalProxyServer.shared.start()
        RemoteConfigManager.shared.refreshFromRemote()
        if !WatchHistoryStore.shared.getSyncKey().isEmpty {
            DispatchQueue.global(qos: .utility).async {
                _ = WatchHistoryStore.shared.syncPullAndMerge()
            }
        }
    }

    static let descriptor = MiniAppDescriptor(
        id: "filmizle",
        title: "FilmIzle",
        subtitle: "Dizi & film izle, kaldığın yerden devam et",
        systemImage: "film.stack.fill",
        gradientColors: [
            Color(red: 0.96, green: 0.24, blue: 0.49),
            Color(red: 0.58, green: 0.16, blue: 0.88)
        ],
        badge: "HD",
        onLaunch: {
            bootstrapIfNeeded()
        }
    ) { onExit in
        RootTabView(onExit: onExit)
    }
}
