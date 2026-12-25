import SwiftUI
import UIKit
import LocalAuthentication
import WebKit
import AVFoundation

// MARK: - Zero Disk Cache & Resource Cleaner

enum SuperAppResourceCleaner {
    private static let lock = NSLock()
    private static let cleanupQueue = DispatchQueue(label: "com.reckol17.superapp.cleanup", qos: .utility)
    private static var cleanupGeneration: Int = 0

    static func configureZeroDiskCache() {
        URLCache.shared = URLCache(
            memoryCapacity: 8 * 1024 * 1024,
            diskCapacity: 0,
            diskPath: nil
        )
    }

    static func cancelPendingCleanup() {
        lock.lock()
        cleanupGeneration &+= 1
        lock.unlock()
    }

    private static func isGenerationCurrent(_ expectedGen: Int) -> Bool {
        lock.lock()
        let ok = (cleanupGeneration == expectedGen)
        lock.unlock()
        return ok
    }

    static func purgeTemporaryFilesAndCaches() {
        lock.lock()
        cleanupGeneration &+= 1
        let expectedGen = cleanupGeneration
        lock.unlock()

        URLCache.shared.removeAllCachedResponses()
        URLSession.shared.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        cleanupQueue.async {
            guard isGenerationCurrent(expectedGen) else { return }

            let fm = FileManager.default
            clearDirectoryContents(fm.temporaryDirectory, using: fm, expectedGen: expectedGen)
            if let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                clearDirectoryContents(cachesDir, using: fm, expectedGen: expectedGen)
            }
        }

        DispatchQueue.main.async {
            guard isGenerationCurrent(expectedGen) else { return }

            let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
            WKWebsiteDataStore.default().removeData(ofTypes: dataTypes, modifiedSince: .distantPast) {}
        }
    }

    private static func clearDirectoryContents(_ dir: URL, using fm: FileManager, expectedGen: Int) {
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items {
            guard isGenerationCurrent(expectedGen) else { return }
            try? fm.removeItem(at: item)
        }
    }
}

// MARK: - Orientation Manager

final class OrientationManager: ObservableObject {
    static let shared = OrientationManager()

    private(set) var orientationMask: UIInterfaceOrientationMask = .portrait
    @Published private(set) var isLandscape: Bool = false

    private init() {}

    func lockPortrait() {
        apply(mask: .portrait, preferredGeometry: .portrait, landscapeState: false)
    }

    func allowLandscape() {
        apply(mask: .allButUpsideDown, preferredGeometry: nil, landscapeState: currentInterfaceIsLandscape())
    }

    func lockLandscapeRight() {
        apply(mask: .landscapeRight, preferredGeometry: .landscapeRight, landscapeState: true)
    }

    func toggleLandscape() {
        if isLandscape || currentInterfaceIsLandscape() {
            lockPortrait()
        } else {
            lockLandscapeRight()
        }
    }

    private func currentInterfaceIsLandscape() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                return windowScene.interfaceOrientation.isLandscape
            }
        }
        return false
    }

    private func notifyOrientationUpdate(from vc: UIViewController?) {
        var current = vc
        while let controller = current {
            controller.setNeedsUpdateOfSupportedInterfaceOrientations()
            current = controller.presentedViewController
        }
    }

    private func apply(
        mask: UIInterfaceOrientationMask,
        preferredGeometry: UIInterfaceOrientationMask?,
        landscapeState: Bool
    ) {
        let work = {
            self.orientationMask = mask
            if self.isLandscape != landscapeState {
                self.isLandscape = landscapeState
            }
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows {
                    self.notifyOrientationUpdate(from: window.rootViewController)
                }
                if let geom = preferredGeometry {
                    let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: geom)
                    windowScene.requestGeometryUpdate(prefs) { _ in }
                }
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

// MARK: - Quick Actions Router

final class SuperAppRouter: ObservableObject {
    static let shared = SuperAppRouter()
    static let shortcutPrefix = "com.reckol17.superapp.module."

    @Published var pendingModuleID: String?

    private init() {}

    func registerQuickActions() {
        let items = AppRegistry.modules.prefix(4).map { module in
            UIApplicationShortcutItem(
                type: Self.shortcutPrefix + module.id,
                localizedTitle: module.title,
                localizedSubtitle: module.subtitle,
                icon: UIApplicationShortcutIcon(systemImageName: module.systemImage)
            )
        }
        DispatchQueue.main.async {
            UIApplication.shared.shortcutItems = items
        }
    }

    @discardableResult
    func handleShortcutItem(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type.hasPrefix(Self.shortcutPrefix) else { return false }
        let moduleID = String(item.type.dropFirst(Self.shortcutPrefix.count))
        guard AppRegistry.modules.contains(where: { $0.id == moduleID }) else { return false }
        DispatchQueue.main.async {
            self.pendingModuleID = moduleID
        }
        return true
    }
}

// MARK: - 7-Day Signing / Sideload Countdown

struct SideloadCountdownInfo {
    let signedAt: Date
    let expiresAt: Date
    let remainingSeconds: TimeInterval
    let isFromProvisioningProfile: Bool

    var isExpired: Bool { remainingSeconds <= 0 }

    var remainingDays: Int {
        max(0, Int(remainingSeconds / 86400))
    }

    var remainingHours: Int {
        max(0, Int((remainingSeconds.truncatingRemainder(dividingBy: 86400)) / 3600))
    }

    var badgeText: String {
        if isExpired { return "Süre doldu" }
        if remainingDays >= 1 {
            return "\(remainingDays)g \(remainingHours)s"
        }
        let mins = max(1, Int((remainingSeconds.truncatingRemainder(dividingBy: 3600)) / 60))
        return remainingHours > 0 ? "\(remainingHours)s \(mins)dk" : "\(mins)dk"
    }

    var accentColor: Color {
        if isExpired || remainingDays < 1 { return .red }
        if remainingDays <= 2 { return .orange }
        return .green
    }

    var detailMessage: String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "tr_TR")
        df.dateStyle = .medium
        df.timeStyle = .short
        let source = isFromProvisioningProfile ? "İmza profili (embedded.mobileprovision)" : "Uygulama kurulum tarihi"
        if isExpired {
            return "7 günlük imza süresi doldu.\nKaynak: \(source)\nİmza: \(df.string(from: signedAt))\nBitiş: \(df.string(from: expiresAt))"
        }
        return "Yeniden imzalamaya \(remainingDays) gün \(remainingHours) saat kaldı.\nKaynak: \(source)\nİmza: \(df.string(from: signedAt))\nBitiş: \(df.string(from: expiresAt))"
    }
}

enum SideloadCountdownProvider {
    private static let lastExecMTimeKey = "SuperApp.LastExecMTime.v1"
    private static let installAnchorKey = "SuperApp.InstallAnchorDate.v1"
    private static let sevenDays: TimeInterval = 7 * 24 * 60 * 60

    static func current(now: Date = Date()) -> SideloadCountdownInfo {
        if let profileDates = parseEmbeddedMobileProvision() {
            let signed = profileDates.creation
            let expires = profileDates.expiration
            return SideloadCountdownInfo(
                signedAt: signed,
                expiresAt: expires,
                remainingSeconds: expires.timeIntervalSince(now),
                isFromProvisioningProfile: true
            )
        }

        let signedDate = resolveInstallOrResignDate(now: now)
        let expiresDate = signedDate.addingTimeInterval(sevenDays)
        return SideloadCountdownInfo(
            signedAt: signedDate,
            expiresAt: expiresDate,
            remainingSeconds: expiresDate.timeIntervalSince(now),
            isFromProvisioningProfile: false
        )
    }

    private static func parseEmbeddedMobileProvision() -> (creation: Date, expiration: Date)? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .isoLatin1),
              let startRange = content.range(of: "<plist"),
              let endRange = content.range(of: "</plist>") else {
            return nil
        }
        let plistString = String(content[startRange.lowerBound..<endRange.upperBound])
        guard let plistData = plistString.data(using: .utf8),
              let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let expiration = dict["ExpirationDate"] as? Date else {
            return nil
        }
        let creation = (dict["CreationDate"] as? Date) ?? expiration.addingTimeInterval(-sevenDays)
        return (creation, expiration)
    }

    private static func resolveInstallOrResignDate(now: Date) -> Date {
        let fm = FileManager.default
        let targetURL = Bundle.main.executableURL ?? Bundle.main.bundleURL
        let attrs = try? fm.attributesOfItem(atPath: targetURL.path)
        let fileDate = (attrs?[.modificationDate] as? Date) ?? (attrs?[.creationDate] as? Date) ?? now
        let fileStamp = fileDate.timeIntervalSince1970

        let defaults = UserDefaults.standard
        let savedMTime = defaults.double(forKey: lastExecMTimeKey)
        let savedAnchor = defaults.double(forKey: installAnchorKey)

        if savedAnchor <= 0 || abs(savedMTime - fileStamp) > 2.0 {
            let anchor = now
            defaults.set(fileStamp, forKey: lastExecMTimeKey)
            defaults.set(anchor.timeIntervalSince1970, forKey: installAnchorKey)
            return anchor
        }
        return Date(timeIntervalSince1970: savedAnchor)
    }
}

// MARK: - Per-Module Face ID Lock Manager

final class ModuleLockManager: ObservableObject {
    static let shared = ModuleLockManager()

    private let defaultsKey = "SuperApp.LockedModules.v1"
    @Published private(set) var lockedModuleIDs: Set<String> = []

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        self.lockedModuleIDs = Set(saved)
    }

    func isLocked(_ moduleID: String) -> Bool {
        lockedModuleIDs.contains(moduleID)
    }

    func authenticate(reason: String, completion: @escaping (Bool, String?) -> Void) {
        let context = LAContext()
        context.localizedCancelTitle = "Vazgeç"
        var error: NSError?

        let policy: LAPolicy
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            policy = .deviceOwnerAuthenticationWithBiometrics
        } else if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            policy = .deviceOwnerAuthentication
        } else {
            DispatchQueue.main.async {
                completion(false, error?.localizedDescription ?? "Bu cihazda Face ID veya parola kilidi kullanılamıyor.")
            }
            return
        }

        context.evaluatePolicy(policy, localizedReason: reason) { success, evalError in
            DispatchQueue.main.async {
                if success {
                    completion(true, nil)
                } else {
                    let laErr = evalError as? LAError
                    let isCancelled = laErr?.code == .userCancel || laErr?.code == .systemCancel || laErr?.code == .appCancel
                    completion(false, isCancelled ? nil : (evalError?.localizedDescription ?? "Doğrulama başarısız."))
                }
            }
        }
    }

    func toggleLock(for app: MiniAppDescriptor, completion: @escaping (String?) -> Void) {
        let currentlyLocked = isLocked(app.id)
        let reason = currentlyLocked
            ? "\(app.title) Face ID kilidini kaldırmak için doğrulayın."
            : "\(app.title) için Face ID kilidini açmak üzere doğrulayın."

        authenticate(reason: reason) { [weak self] success, errMsg in
            guard let self = self else { return }
            guard success else {
                completion(errMsg)
                return
            }
            if currentlyLocked {
                self.lockedModuleIDs.remove(app.id)
            } else {
                self.lockedModuleIDs.insert(app.id)
            }
            UserDefaults.standard.set(Array(self.lockedModuleIDs), forKey: self.defaultsKey)
            completion(nil)
        }
    }
}

// MARK: - AppDelegate & SceneDelegate

final class SuperAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        SuperAppResourceCleaner.configureZeroDiskCache()
        OrientationManager.shared.lockPortrait()
        SuperAppRouter.shared.registerQuickActions()
        if let shortcutItem = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem {
            SuperAppRouter.shared.handleShortcutItem(shortcutItem)
        }
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationManager.shared.orientationMask
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcutItem = options.shortcutItem {
            SuperAppRouter.shared.handleShortcutItem(shortcutItem)
        }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SuperAppSceneDelegate.self
        return config
    }
}

final class SuperAppSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        if let shortcutItem = connectionOptions.shortcutItem {
            SuperAppRouter.shared.handleShortcutItem(shortcutItem)
        }
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let handled = SuperAppRouter.shared.handleShortcutItem(shortcutItem)
        completionHandler(handled)
    }

    func sceneWillResignActive(_ scene: UIScene) {
        SuperAppRouter.shared.registerQuickActions()
    }
}
