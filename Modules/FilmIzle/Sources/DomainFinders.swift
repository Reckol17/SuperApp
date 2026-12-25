import Foundation

final class DiziDomainFinder {
    private let lastNumKey = "FilmIzle.DiziLastDomainNum"
    private let lastURLKey = "FilmIzle.DiziLastDomainURL"
    private static var memCache: (String, TimeInterval)?
    private static let memLock = NSLock()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        return URLSession(configuration: cfg)
    }()

    private func probe(num: Int) -> (Int, String)? {
        guard let url = URL(string: "https://dizi\(num).life/") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var found: (Int, String)?
        let task = session.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let d = data else { return }
            let snippet = String(decoding: d.prefix(25000), as: UTF8.self).lowercased()
            if snippet.contains("dizi.life") || snippet.contains("diziler ve filmler") {
                if let finalURL = http.url, let scheme = finalURL.scheme, let host = finalURL.host {
                    let realNum = Int(firstRegexMatch("dizi(\\d+)\\.life", in: host) ?? "") ?? num
                    found = (realNum, "\(scheme)://\(host)/")
                } else {
                    found = (num, "https://dizi\(num).life/")
                }
            }
        }
        task.resume()
        if sem.wait(timeout: .now() + 5) == .timedOut { task.cancel() }
        return found
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache, Date().timeIntervalSince1970 - c.1 < 600 {
            Self.memLock.unlock(); return c.0
        }
        Self.memLock.unlock()

        let remoteStr = RemoteConfigManager.shared.currentSites().dizilife
        let remoteNum = Int(firstRegexMatch("dizi(\\d+)\\.life", in: remoteStr) ?? "") ?? 90
        let defaults = UserDefaults.standard
        let savedNum = defaults.integer(forKey: lastNumKey)
        let base = max(savedNum, remoteNum)

        if let hit = probe(num: base) {
            defaults.set(hit.0, forKey: lastNumKey)
            defaults.set(hit.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (hit.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return hit.1
        }

        var candidates: [Int] = []
        for i in 1...8 { candidates.append(base + i) }
        for i in 1...2 where base - i > 0 { candidates.append(base - i) }

        let group = DispatchGroup()
        let lock = NSLock()
        var winner: (Int, String)?
        for num in candidates {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                lock.lock(); let done = (winner != nil); lock.unlock()
                if done { return }
                if let hit = self.probe(num: num) {
                    lock.lock(); if winner == nil { winner = hit }; lock.unlock()
                }
            }
        }
        _ = group.wait(timeout: .now() + 8)
        if let w = winner {
            defaults.set(w.0, forKey: lastNumKey)
            defaults.set(w.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (w.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return w.1
        }
        return defaults.string(forKey: lastURLKey) ?? (remoteStr.hasSuffix("/") ? remoteStr : "\(remoteStr)/")
    }
}

final class DizipalDomainFinder {
    private let lastNumKey = "FilmIzle.DizipalLastNum"
    private let lastURLKey = "FilmIzle.DizipalLastURL"
    private static var memCache: (String, TimeInterval)?
    private static let memLock = NSLock()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 4
        return URLSession(configuration: cfg)
    }()

    private func probe(num: Int) -> (Int, String)? {
        guard let url = URL(string: "https://dizipal\(num).com/") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var found: (Int, String)?
        let task = session.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200...399).contains(http.statusCode), let d = data {
                let body = String(decoding: d.prefix(25000), as: UTF8.self).lowercased()
                if body.contains("dizipal") {
                    let finalURL = http.url ?? url
                    let hostStr = finalURL.host?.lowercased() ?? "dizipal\(num).com"
                    let realNum = Int(firstRegexMatch("dizipal(\\d+)\\.com", in: hostStr) ?? "") ?? num
                    found = (realNum, "\(finalURL.scheme ?? "https")://\(hostStr)/")
                }
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 3.5) == .timedOut { task.cancel() }
        return found
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache, Date().timeIntervalSince1970 - c.1 < 600 {
            Self.memLock.unlock(); return c.0
        }
        Self.memLock.unlock()

        let remoteStr = RemoteConfigManager.shared.currentSites().dizipal
        let remoteNum = Int(firstRegexMatch("dizipal(\\d+)\\.com", in: remoteStr) ?? "") ?? 2168
        let defaults = UserDefaults.standard
        let saved = defaults.integer(forKey: lastNumKey)
        let base = max(saved >= 2100 ? saved : 2168, remoteNum)

        if let hit = probe(num: base) {
            defaults.set(hit.0, forKey: lastNumKey)
            defaults.set(hit.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (hit.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return hit.1
        }
        var candidates: [Int] = []
        for i in 1...8 { candidates.append(base + i) }
        for i in 1...2 where base - i > 0 { candidates.append(base - i) }
        let grp = DispatchGroup()
        let lock = NSLock()
        var winner: (Int, String)?
        for num in candidates {
            grp.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { grp.leave() }
                lock.lock(); let done = (winner != nil); lock.unlock()
                if done { return }
                if let hit = self.probe(num: num) {
                    lock.lock(); if winner == nil { winner = hit }; lock.unlock()
                }
            }
        }
        _ = grp.wait(timeout: .now() + 8)
        if let w = winner {
            defaults.set(w.0, forKey: lastNumKey)
            defaults.set(w.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (w.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return w.1
        }
        return defaults.string(forKey: lastURLKey) ?? (remoteStr.hasSuffix("/") ? remoteStr : "\(remoteStr)/")
    }
}

final class DizipalOrjDomainFinder {
    private let lastNumKey = "FilmIzle.DizipalOrjLastNum"
    private let lastURLKey = "FilmIzle.DizipalOrjLastURL"
    private static var memCache: (String, TimeInterval)?
    private static let memLock = NSLock()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 4
        return URLSession(configuration: cfg)
    }()

    private func probeDomain(_ num: Int) -> (Int, String)? {
        guard let url = URL(string: "https://dizipalorjinal\(num).com/") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var out: (Int, String)?
        let task = session.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200...399).contains(http.statusCode), let d = data {
                let body = String(decoding: d.prefix(32000), as: UTF8.self).lowercased()
                if body.contains("dizipal") || body.contains("diziler") {
                    let finalURL = http.url ?? url
                    let hostStr = finalURL.host?.lowercased() ?? "dizipalorjinal\(num).com"
                    let hostNum = Int(firstRegexMatch("dizipalorjinal(\\d+)\\.com", in: hostStr) ?? "") ?? num
                    var best = hostNum
                    for m in allRegexMatches("https?://dizipalorjinal(\\d+)\\.com", in: body, options: [.caseInsensitive]) {
                        if let r = Range(m.range(at: 1), in: body), let n = Int(body[r]), n > best { best = n }
                    }
                    out = (best, "https://dizipalorjinal\(best).com/")
                }
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 3.5) == .timedOut { task.cancel() }
        return out
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache, Date().timeIntervalSince1970 - c.1 < 600 {
            Self.memLock.unlock(); return c.0
        }
        Self.memLock.unlock()

        let remoteStr = RemoteConfigManager.shared.currentSites().dizipalorj
        let remoteNum = Int(firstRegexMatch("dizipalorjinal(\\d+)\\.com", in: remoteStr) ?? "") ?? 34
        let defaults = UserDefaults.standard
        let saved = defaults.integer(forKey: lastNumKey)
        let base = max(saved >= 34 ? saved : 34, remoteNum)

        if let hit = probeDomain(base) {
            defaults.set(hit.0, forKey: lastNumKey)
            defaults.set(hit.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (hit.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return hit.1
        }
        var candidates: [Int] = []
        for i in 1...8 { candidates.append(base + i) }
        for i in 1...2 where base - i > 0 { candidates.append(base - i) }
        let grp = DispatchGroup()
        let lock = NSLock()
        var winner: (Int, String)?
        for n in candidates {
            grp.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { grp.leave() }
                if let hit = self.probeDomain(n) {
                    lock.lock(); if winner == nil { winner = hit }; lock.unlock()
                }
            }
        }
        _ = grp.wait(timeout: .now() + 8)
        if let w = winner {
            defaults.set(w.0, forKey: lastNumKey)
            defaults.set(w.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (w.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return w.1
        }
        return defaults.string(forKey: lastURLKey) ?? (remoteStr.hasSuffix("/") ? remoteStr : "\(remoteStr)/")
    }
}
