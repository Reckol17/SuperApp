import Foundation
import CommonCrypto
import Combine

struct CatalogItem: Identifiable, Hashable {
    var id: String { "\(normalizeCatalogKey(title))|\(kind)|\(url)" }
    var title: String
    var url: String
    var urls: [String]
    var kind: String // "dizi" or "film"
    var poster: String
    var meta: String
    var sources: [String]
    var watchKey: String

    func toDict() -> [String: Any] {
        [
            "title": title,
            "url": url,
            "urls": urls.isEmpty ? [url] : urls,
            "kind": kind,
            "poster": poster,
            "meta": meta,
            "watch_key": watchKey
        ]
    }

    static func fromDict(_ d: [String: Any]) -> CatalogItem {
        let url = (d["url"] as? String) ?? ""
        let urls = (d["urls"] as? [String]) ?? (url.isEmpty ? [] : [url])
        return CatalogItem(
            title: (d["title"] as? String) ?? "İsimsiz",
            url: url,
            urls: urls,
            kind: (d["kind"] as? String) ?? "dizi",
            poster: (d["poster"] as? String) ?? "",
            meta: (d["meta"] as? String) ?? "",
            sources: (d["sources"] as? [String]) ?? [],
            watchKey: (d["watch_key"] as? String) ?? ""
        )
    }
}

struct WatchEntry: Identifiable {
    let id: String // watchKey
    let title: String
    let url: String
    let urls: [String]
    let kind: String
    let poster: String
    let position: Int
    let duration: Int
    let status: String // "in_progress", "completed", "dismissed"
    let updatedAt: Int
}

final class WatchHistoryStore: ObservableObject {
    static let shared = WatchHistoryStore()

    private let defaultsKey = "FilmIzle.WatchHistory.v1"
    private let favsKey = "FilmIzle.Favorites.v1"
    private let syncKeyName = "FilmIzle.SyncKey.v1"
    private let lock = NSLock()
    private var lastSyncPush: TimeInterval = 0
    private var lastSyncPull: TimeInterval = 0

    @Published private(set) var historyMap: [String: [String: Any]] = [:]
    @Published private(set) var favorites: [CatalogItem] = []

    private let syncSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    func cancelSyncRequests() {
        syncSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    private init() {
        reloadPublished()
    }

    func reloadPublished() {
        let h = allHistory()
        let f = allFavorites().map { CatalogItem.fromDict($0) }
        DispatchQueue.main.async {
            self.historyMap = h
            self.favorites = f
        }
    }

    var continueWatching: [WatchEntry] {
        historyMap.compactMap { wk, st in
            let status = (st["status"] as? String) ?? ""
            let pos = (st["position"] as? Int) ?? 0
            let url = (st["url"] as? String) ?? ""
            let urls = (st["urls"] as? [String]) ?? (url.isEmpty ? [] : [url])
            guard status == "in_progress", pos >= 3, !urls.isEmpty else { return nil }
            return WatchEntry(
                id: wk,
                title: (st["title"] as? String) ?? "Devam Et",
                url: url.isEmpty ? urls[0] : url,
                urls: urls,
                kind: (st["kind"] as? String) ?? "dizi",
                poster: (st["poster"] as? String) ?? "",
                position: pos,
                duration: (st["duration"] as? Int) ?? 0,
                status: status,
                updatedAt: (st["updated_at"] as? Int) ?? 0
            )
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var allWatchEntries: [WatchEntry] {
        historyMap.compactMap { wk, st in
            let status = (st["status"] as? String) ?? ""
            guard status != "dismissed" else { return nil }
            let url = (st["url"] as? String) ?? ""
            let urls = (st["urls"] as? [String]) ?? (url.isEmpty ? [] : [url])
            guard !urls.isEmpty else { return nil }
            return WatchEntry(
                id: wk,
                title: (st["title"] as? String) ?? "Video",
                url: url.isEmpty ? urls[0] : url,
                urls: urls,
                kind: (st["kind"] as? String) ?? "dizi",
                poster: (st["poster"] as? String) ?? "",
                position: (st["position"] as? Int) ?? 0,
                duration: (st["duration"] as? Int) ?? 0,
                status: status,
                updatedAt: (st["updated_at"] as? Int) ?? 0
            )
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    func makeWatchKey(urls: [String], title: String = "", season: Int? = nil, episode: Int? = nil) -> String {
        let first = urls.first ?? ""
        let path = (URL(string: first)?.path ?? first).lowercased()
        for epPat in [
            "/dizi/([^/]+)/sezon[-/](\\d+)/bolum[-/](\\d+)",
            "/bolum/([^/]+?)-(\\d+)-sezon-(\\d+)-bolum",
            "/bolumler/([^/]+?)-s(\\d+)b(\\d+)"
        ] {
            if let m = allRegexMatches(epPat, in: path).first,
               let r1 = Range(m.range(at: 1), in: path),
               let r2 = Range(m.range(at: 2), in: path),
               let r3 = Range(m.range(at: 3), in: path) {
                let slug = normalizeCatalogKey(String(path[r1]))
                let s = Int(path[r2]) ?? 0
                let e = Int(path[r3]) ?? 0
                return "ep:\(slug):s\(s)e\(e)"
            }
        }
        if let s = season, let e = episode, !title.isEmpty {
            return "ep:\(normalizeCatalogKey(title)):s\(s)e\(e)"
        }
        if let slug = firstRegexMatch("/film/([^/]+)", in: path) {
            return "film:\(normalizeCatalogKey(slug))"
        }
        let norm = normalizeCatalogKey(title.isEmpty ? path : title)
        return "item:\(norm.isEmpty ? "unknown" : norm)"
    }

    func allHistory() -> [String: [String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: Any]]) ?? [:]
    }

    func statusFor(watchKey: String) -> (status: String, position: Int)? {
        guard !watchKey.isEmpty, let st = historyMap[watchKey] else { return nil }
        return ((st["status"] as? String) ?? "", (st["position"] as? Int) ?? 0)
    }

    func saveProgress(key: String, position: Int, duration: Int, meta: [String: Any]? = nil) {
        guard !key.isEmpty, position >= 3 else { return }
        lock.lock()
        var hist = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: Any]]) ?? [:]
        var entry = hist[key] ?? [:]
        let effectiveDuration = duration > 0 ? duration : ((entry["duration"] as? Int) ?? 0)
        if let prev = hist[key], (prev["status"] as? String) == "completed", effectiveDuration > 0, position < max(60, effectiveDuration / 2) {
            lock.unlock()
            return
        }
        let completed = effectiveDuration > 60 && (Double(position) / Double(effectiveDuration) >= 0.90 || (effectiveDuration - position) <= 60)
        entry["position"] = position
        entry["duration"] = effectiveDuration
        entry["status"] = completed ? "completed" : "in_progress"
        entry["updated_at"] = Int(Date().timeIntervalSince1970)
        if let m = meta {
            for k in ["title", "url", "urls", "kind", "poster"] {
                if let val = m[k] { entry[k] = val }
            }
        }
        hist[key] = entry
        UserDefaults.standard.set(hist, forKey: defaultsKey)
        UserDefaults.standard.synchronize()
        lock.unlock()
        reloadPublished()
        syncPushAsync(force: completed)
    }

    func dismissProgress(key: String) {
        guard !key.isEmpty else { return }
        lock.lock()
        var hist = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: Any]]) ?? [:]
        var entry = hist[key] ?? [:]
        entry["status"] = "dismissed"
        entry["position"] = 0
        entry["updated_at"] = Int(Date().timeIntervalSince1970)
        hist[key] = entry
        UserDefaults.standard.set(hist, forKey: defaultsKey)
        lock.unlock()
        reloadPublished()
        syncPushAsync(force: true)
    }

    func allFavorites() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return (UserDefaults.standard.array(forKey: favsKey) as? [[String: Any]]) ?? []
    }

    func isFavorite(title: String) -> Bool {
        let target = normalizeCatalogKey(title)
        return favorites.contains { normalizeCatalogKey($0.title) == target }
    }

    func toggleFavorite(item: CatalogItem) {
        guard !item.url.isEmpty else { return }
        lock.lock()
        var favs = (UserDefaults.standard.array(forKey: favsKey) as? [[String: Any]]) ?? []
        let targetKey = normalizeCatalogKey(item.title.isEmpty ? item.url : item.title)
        if let idx = favs.firstIndex(where: { normalizeCatalogKey(($0["title"] as? String) ?? ($0["url"] as? String) ?? "") == targetKey }) {
            favs.remove(at: idx)
        } else {
            favs.insert([
                "title": item.title,
                "url": item.url,
                "urls": item.urls.isEmpty ? [item.url] : item.urls,
                "kind": item.kind,
                "poster": item.poster,
                "meta": "Favori",
                "watch_key": item.watchKey
            ], at: 0)
        }
        UserDefaults.standard.set(favs, forKey: favsKey)
        lock.unlock()
        reloadPublished()
        syncPushAsync(force: true)
    }

    func getSyncKey() -> String {
        (UserDefaults.standard.string(forKey: syncKeyName) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setSyncKey(_ key: String) -> String {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(clean, forKey: syncKeyName)
        return clean
    }

    private func syncTopic(for key: String) -> String {
        let data = Data(key.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { raw in
            _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
        }
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "fz_sync_\(String(hex.prefix(24)))"
    }

    private func mergeHistoryDicts(_ local: [String: [String: Any]], _ remote: [String: [String: Any]]) -> [String: [String: Any]] {
        var merged = local
        for (k, rVal) in remote {
            guard let lVal = merged[k] else { merged[k] = rVal; continue }
            let lStatus = (lVal["status"] as? String) ?? ""
            let rStatus = (rVal["status"] as? String) ?? ""
            let lPos = (lVal["position"] as? Int) ?? 0
            let rPos = (rVal["position"] as? Int) ?? 0
            let lUpd = (lVal["updated_at"] as? Int) ?? 0
            let rUpd = (rVal["updated_at"] as? Int) ?? 0

            var takeRemote = false
            if rStatus == "dismissed" || lStatus == "dismissed" {
                takeRemote = (rUpd != lUpd) ? (rUpd > lUpd) : (rStatus == "dismissed")
            } else if rStatus == "completed" && lStatus != "completed" {
                takeRemote = true
            } else if lStatus == "completed" && rStatus != "completed" {
                takeRemote = false
            } else if rPos > lPos || (rPos == lPos && rUpd > lUpd) {
                takeRemote = true
            }

            if takeRemote {
                var combined = lVal
                for (rk, rv) in rVal { combined[rk] = rv }
                for mk in ["title", "url", "urls", "kind", "poster"] {
                    if combined[mk] == nil, let lv = lVal[mk] { combined[mk] = lv }
                }
                merged[k] = combined
            }
        }
        return merged
    }

    private func mergeFavoritesLists(_ local: [[String: Any]], _ remote: [[String: Any]]) -> [[String: Any]] {
        var out = local
        var seen = Set(out.map { normalizeCatalogKey(($0["title"] as? String) ?? ($0["url"] as? String) ?? "") })
        for f in remote {
            let k = normalizeCatalogKey((f["title"] as? String) ?? (f["url"] as? String) ?? "")
            if !k.isEmpty && !seen.contains(k) {
                seen.insert(k)
                out.append(f)
            }
        }
        return out
    }

    private func buildCompactPayload(hist: [String: [String: Any]], favs: [[String: Any]]) -> Data? {
        let sortedItems = hist.sorted {
            (($0.value["updated_at"] as? Int) ?? 0) > (($1.value["updated_at"] as? Int) ?? 0)
        }
        let compactFavs: [[String: Any]] = favs.prefix(15).map { f in
            [
                "title": (f["title"] as? String) ?? "",
                "url": (f["url"] as? String) ?? "",
                "kind": (f["kind"] as? String) ?? "dizi",
                "poster": (f["poster"] as? String) ?? "",
                "watch_key": (f["watch_key"] as? String) ?? ""
            ]
        }
        for limit in [25, 15, 8, 4] {
            var subHist: [String: [String: Any]] = [:]
            for (k, v) in sortedItems.prefix(limit) {
                subHist[k] = [
                    "position": (v["position"] as? Int) ?? 0,
                    "duration": (v["duration"] as? Int) ?? 0,
                    "status": (v["status"] as? String) ?? "in_progress",
                    "updated_at": (v["updated_at"] as? Int) ?? 0,
                    "title": (v["title"] as? String) ?? "",
                    "url": (v["url"] as? String) ?? "",
                    "kind": (v["kind"] as? String) ?? "dizi",
                    "poster": (v["poster"] as? String) ?? ""
                ]
            }
            if let data = try? JSONSerialization.data(withJSONObject: ["h": subHist, "f": compactFavs]),
               data.count <= 3800 {
                return data
            }
        }
        return try? JSONSerialization.data(withJSONObject: ["h": [:], "f": []])
    }

    @discardableResult
    func syncPullAndMerge() -> (Bool, String) {
        let key = getSyncKey()
        guard !key.isEmpty else { return (false, "Sync kodu ayarlı değil.") }
        let topic = syncTopic(for: key)
        guard let url = URL(string: "https://ntfy.sh/\(topic)/json?since=12h&poll=1") else {
            return (false, "Geçersiz sync adresi.")
        }
        var req = URLRequest(url: url)
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var rawData: Data?
        var reqErr: Error?
        syncSession.dataTask(with: req) { data, _, err in
            rawData = data
            reqErr = err
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 9)
        if let err = reqErr { return (false, "Bağlantı hatası: \(err.localizedDescription)") }

        var remoteHist: [String: [String: Any]] = [:]
        var remoteFavs: [[String: Any]] = []
        if let d = rawData, let text = String(data: d, encoding: .utf8) {
            for ln in text.components(separatedBy: CharacterSet.newlines) {
                let t = ln.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { continue }
                guard let ld = t.data(using: .utf8),
                      let ev = try? JSONSerialization.jsonObject(with: ld) as? [String: Any],
                      (ev["event"] as? String) == "message",
                      let msgStr = ev["message"] as? String,
                      let md = msgStr.data(using: .utf8),
                      let msg = try? JSONSerialization.jsonObject(with: md) as? [String: Any] else { continue }
                if let rh = msg["h"] as? [String: [String: Any]] {
                    remoteHist = mergeHistoryDicts(remoteHist, rh)
                }
                if let rf = msg["f"] as? [[String: Any]] {
                    remoteFavs = mergeFavoritesLists(remoteFavs, rf)
                }
            }
        }

        lock.lock()
        let localHist = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: Any]]) ?? [:]
        let localFavs = (UserDefaults.standard.array(forKey: favsKey) as? [[String: Any]]) ?? []
        let mergedHist = mergeHistoryDicts(localHist, remoteHist)
        let mergedFavs = mergeFavoritesLists(localFavs, remoteFavs)
        UserDefaults.standard.set(mergedHist, forKey: defaultsKey)
        UserDefaults.standard.set(mergedFavs, forKey: favsKey)
        lock.unlock()
        reloadPublished()
        return (true, "Eşitlendi.")
    }

    func syncPushAsync(force: Bool = false) {
        let key = getSyncKey()
        guard !key.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        lock.lock()
        if !force && (now - lastSyncPush) < 15.0 { lock.unlock(); return }
        lastSyncPush = now
        let hist = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: Any]]) ?? [:]
        let favs = (UserDefaults.standard.array(forKey: favsKey) as? [[String: Any]]) ?? []
        lock.unlock()

        DispatchQueue.global(qos: .utility).async {
            guard let payload = self.buildCompactPayload(hist: hist, favs: favs),
                  let url = URL(string: "https://ntfy.sh/\(self.syncTopic(for: key))") else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = payload
            req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("yes", forHTTPHeaderField: "X-Cache")
            let sem = DispatchSemaphore(value: 0)
            self.syncSession.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 9)
        }
    }

    func getResumeSeconds(key: String) -> Int {
        guard !key.isEmpty else { return 0 }
        let hist = allHistory()
        guard let entry = hist[key],
              (entry["status"] as? String) == "in_progress",
              let pos = entry["position"] as? Int,
              pos >= 3 else { return 0 }
        return max(0, pos - 2)
    }
}
