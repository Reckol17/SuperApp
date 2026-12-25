import Foundation
import Combine

struct RemoteSitesConfig: Codable {
    var hdfilmkedisi: String
    var ddizibox: String
    var dizibox: String
    var dizilife: String
    var dizipal: String
    var dizipalorj: String

    static let fallback = RemoteSitesConfig(
        hdfilmkedisi: "https://hdfilmkedisi.com",
        ddizibox: "https://ddizibox.live",
        dizibox: "https://www.dizibox.live",
        dizilife: "https://dizi91.life",
        dizipal: "https://dizipal2169.com",
        dizipalorj: "https://dizipalorjinal35.com"
    )
}

struct RemoteConfigPayload: Codable {
    var version: String
    var min_version: String?
    var release_notes: String?
    var download_url: String?
    var sites: RemoteSitesConfig
}

struct AppUpdateInfo: Identifiable {
    let id = UUID()
    let latestVersion: String
    let releaseNotes: String
    let downloadURL: URL?
}

final class RemoteConfigManager: ObservableObject {
    static let shared = RemoteConfigManager()

    private let configURLKey = "FilmIzle.RemoteConfigURL.v1"
    private let cachedPayloadKey = "FilmIzle.RemoteConfigPayload.v1"
    private let defaultConfigURL = "https://raw.githubusercontent.com/Reckol17/FilmIzle/main/FilmIzleIOS/sites.json"

    @Published private(set) var sites: RemoteSitesConfig = .fallback
    @Published var availableUpdate: AppUpdateInfo?
    @Published var lastRefreshMessage: String = ""
    @Published var isRefreshing: Bool = false

    private let lock = NSLock()
    private var lockedSites: RemoteSitesConfig = .fallback
    private let configSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    func cancelRequests() {
        configSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    var currentAppVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    var configURLString: String {
        get {
            let saved = UserDefaults.standard.string(forKey: configURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return saved.isEmpty ? defaultConfigURL : saved
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: configURLKey)
        }
    }

    private init() {
        loadBundledOrCached()
    }

    var hdFilmKedisiBase: String {
        let s = currentSites().hdfilmkedisi.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return s.isEmpty ? "https://hdfilmkedisi.com" : s
    }

    var ddiziBoxBase: String {
        let s = currentSites().ddizibox.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return s.isEmpty ? "https://ddizibox.icu" : s
    }

    var diziBoxBase: String {
        let s = currentSites().dizibox.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return s.isEmpty ? "https://www.dizibox.live" : s
    }

    func currentSites() -> RemoteSitesConfig {
        lock.lock()
        let copy = lockedSites
        lock.unlock()
        return copy
    }

    private func pickHigherNumberedDomain(_ candidate: String, fallback: String, pattern: String) -> String {
        let candNum = Int(firstRegexMatch(pattern, in: candidate) ?? "") ?? 0
        let fbNum = Int(firstRegexMatch(pattern, in: fallback) ?? "") ?? 0
        return candNum >= fbNum ? candidate : fallback
    }

    private func applyPayload(_ payload: RemoteConfigPayload) {
        var safeSites = payload.sites
        let fb = RemoteSitesConfig.fallback
        safeSites.dizilife = pickHigherNumberedDomain(safeSites.dizilife, fallback: fb.dizilife, pattern: "dizi(\\d+)\\.life")
        safeSites.dizipal = pickHigherNumberedDomain(safeSites.dizipal, fallback: fb.dizipal, pattern: "dizipal(\\d+)\\.com")
        safeSites.dizipalorj = pickHigherNumberedDomain(safeSites.dizipalorj, fallback: fb.dizipalorj, pattern: "dizipalorjinal(\\d+)\\.com")

        lock.lock()
        lockedSites = safeSites
        lock.unlock()

        let hasUpdate = compareVersions(currentAppVersion, payload.version) == .orderedAscending
        let updateObj: AppUpdateInfo? = hasUpdate ? AppUpdateInfo(
            latestVersion: payload.version,
            releaseNotes: payload.release_notes ?? "Yeni sürüm mevcut.",
            downloadURL: payload.download_url.flatMap { URL(string: $0) }
        ) : nil

        DispatchQueue.main.async {
            self.sites = safeSites
            self.availableUpdate = updateObj
        }
    }

    private func loadBundledOrCached() {
        if let data = UserDefaults.standard.data(forKey: cachedPayloadKey),
           let payload = try? JSONDecoder().decode(RemoteConfigPayload.self, from: data) {
            applyPayload(payload)
            return
        }
        if let url = Bundle.main.url(forResource: "sites", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let payload = try? JSONDecoder().decode(RemoteConfigPayload.self, from: data) {
            applyPayload(payload)
        }
    }

    func refreshFromRemote(completion: ((Bool, String) -> Void)? = nil) {
        let urlStr = configURLString
        guard let url = URL(string: urlStr), !urlStr.contains("OWNER/REPO") else {
            DispatchQueue.main.async {
                self.lastRefreshMessage = "Yerel adresler kullanılıyor (Ayarlar'dan JSON URL girilebilir)."
                completion?(false, self.lastRefreshMessage)
            }
            return
        }

        DispatchQueue.main.async { self.isRefreshing = true }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")

        configSession.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async { self.isRefreshing = false }
            if let err = err {
                let msg = "JSON güncellenemedi: \(err.localizedDescription)"
                DispatchQueue.main.async {
                    self.lastRefreshMessage = msg
                    completion?(false, msg)
                }
                return
            }
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let data = data,
                  let payload = try? JSONDecoder().decode(RemoteConfigPayload.self, from: data) else {
                let msg = "JSON geçersiz veya erişilemedi."
                DispatchQueue.main.async {
                    self.lastRefreshMessage = msg
                    completion?(false, msg)
                }
                return
            }

            UserDefaults.standard.set(data, forKey: self.cachedPayloadKey)
            self.applyPayload(payload)
            let msg = "Site adresleri güncellendi (Sürüm: v\(payload.version))."
            DispatchQueue.main.async {
                self.lastRefreshMessage = msg
                completion?(true, msg)
            }
        }.resume()
    }
}
