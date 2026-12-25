import Foundation

private func probeURLWithDoH(
    session: URLSession,
    url: URL,
    headers: [String: String],
    timeout: TimeInterval
) -> (status: Int, body: String, finalURL: URL)? {
    let host = url.host?.lowercased() ?? ""

    func runDoH() -> (Int, String, URL)? {
        guard let resp = DoHHTTPClient.shared.performRequest(url: url, method: "GET", headers: headers, timeout: timeout) else {
            return nil
        }
        let snippet = String(decoding: resp.data.prefix(32000), as: UTF8.self)
        return (resp.statusCode, snippet, resp.finalURL)
    }

    let triedDoHFirst = DoHHTTPClient.shared.shouldUseDoHFirst(for: host)
    if triedDoHFirst, let hit = runDoH() {
        return hit
    }

    var req = URLRequest(url: url)
    req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

    let sem = DispatchSemaphore(value: 0)
    var directResult: (Int, String, URL)?
    var directFailed = false
    let task = session.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        if err != nil {
            directFailed = true
            return
        }
        if let http = resp as? HTTPURLResponse, let d = data {
            let snippet = String(decoding: d.prefix(32000), as: UTF8.self)
            directResult = (http.statusCode, snippet, http.url ?? url)
        } else {
            directFailed = true
        }
    }
    task.resume()
    if sem.wait(timeout: .now() + timeout) == .timedOut {
        task.cancel()
        directFailed = true
    }

    if let ok = directResult, (200...399).contains(ok.0) {
        return ok
    }
    if directFailed && !triedDoHFirst {
        DoHHTTPClient.shared.markNeedsDoH(host)
        return runDoH()
    }
    return directResult
}

private let kDomainMemCacheTTL: TimeInterval = 21600 // 6 hours

final class DiziDomainFinder {
    private let lastNumKey = "FilmIzle.DiziLastDomainNum"
    private let lastURLKey = "FilmIzle.DiziLastDomainURL"
    private static var memCache: (String, TimeInterval)?
    private static var isRefreshing = false
    private static let memLock = NSLock()
    static let cacheTTL: TimeInterval = kDomainMemCacheTTL

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    static func clearCache() {
        memLock.lock()
        memCache = nil
        isRefreshing = false
        memLock.unlock()
    }

    static func seedCacheForTesting(url: String, timestamp: TimeInterval) {
        memLock.lock()
        memCache = (url, timestamp)
        isRefreshing = false
        memLock.unlock()
    }

    private func probe(num: Int) -> (Int, String)? {
        guard let url = URL(string: "https://dizi\(num).life/") else { return nil }
        guard let res = probeURLWithDoH(
            session: session,
            url: url,
            headers: ["User-Agent": kDesktopUserAgent],
            timeout: 4.5
        ), res.status == 200 else { return nil }
        let snippet = res.body.lowercased()
        if snippet.contains("dizi.life") || snippet.contains("diziler ve filmler") {
            let host = res.finalURL.host?.lowercased() ?? "dizi\(num).life"
            let scheme = res.finalURL.scheme ?? "https"
            let realNum = Int(firstRegexMatch("dizi(\\d+)\\.life", in: host) ?? "") ?? num
            return (realNum, "\(scheme)://\(host)/")
        }
        return nil
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache {
            if Date().timeIntervalSince1970 - c.1 < Self.cacheTTL {
                Self.memLock.unlock()
                return c.0
            }
            if !Self.isRefreshing {
                Self.isRefreshing = true
                Self.memLock.unlock()
                DispatchQueue.global(qos: .utility).async {
                    self.refreshInBackground()
                }
            } else {
                Self.memLock.unlock()
            }
            return c.0
        }
        Self.memLock.unlock()

        return discoverAndCacheURL()
    }

    private func refreshInBackground() {
        defer {
            Self.memLock.lock()
            Self.isRefreshing = false
            Self.memLock.unlock()
        }
        _ = discoverAndCacheURL()
    }

    private func discoverAndCacheURL() -> String {
        let remoteStr = RemoteConfigManager.shared.currentSites().dizilife
        let remoteNum = Int(firstRegexMatch("dizi(\\d+)\\.life", in: remoteStr) ?? "") ?? 91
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
        for i in 1...10 { candidates.append(base + i) }
        for i in 1...3 where base - i > 0 { candidates.append(base - i) }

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
        _ = group.wait(timeout: .now() + 5.5)
        if let w = winner {
            defaults.set(w.0, forKey: lastNumKey)
            defaults.set(w.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (w.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return w.1
        }
        let fb = defaults.string(forKey: lastURLKey) ?? (remoteStr.hasSuffix("/") ? remoteStr : "\(remoteStr)/")
        Self.memLock.lock(); Self.memCache = (fb, Date().timeIntervalSince1970 - Self.cacheTTL + 45); Self.memLock.unlock()
        return fb
    }
}

final class DizipalDomainFinder {
    private let lastNumKey = "FilmIzle.DizipalLastNum"
    private let lastURLKey = "FilmIzle.DizipalLastURL"
    private static var memCache: (String, TimeInterval)?
    private static var isRefreshing = false
    private static let memLock = NSLock()
    static let cacheTTL: TimeInterval = kDomainMemCacheTTL

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    static func clearCache() {
        memLock.lock()
        memCache = nil
        isRefreshing = false
        memLock.unlock()
    }

    private func probe(num: Int) -> (Int, String)? {
        guard let url = URL(string: "https://dizipal\(num).com/") else { return nil }
        let headers = [
            "User-Agent": kDesktopUserAgent,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Sec-Fetch-Dest": "document",
            "Sec-Fetch-Mode": "navigate",
            "Sec-Fetch-Site": "none"
        ]
        guard let res = probeURLWithDoH(session: session, url: url, headers: headers, timeout: 5.0),
              (200...399).contains(res.status) else { return nil }
        let body = res.body.lowercased()
        if body.contains("dizipal") {
            let hostStr = res.finalURL.host?.lowercased() ?? "dizipal\(num).com"
            var realNum = Int(firstRegexMatch("dizipal(\\d+)\\.com", in: hostStr) ?? "") ?? num
            for m in allRegexMatches("https?://dizipal(\\d+)\\.com", in: body, options: [.caseInsensitive]) {
                if let r = Range(m.range(at: 1), in: body), let n = Int(body[r]), n >= 2100, n > realNum {
                    realNum = n
                }
            }
            return (realNum, "https://dizipal\(realNum).com/")
        }
        return nil
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache {
            if Date().timeIntervalSince1970 - c.1 < Self.cacheTTL {
                Self.memLock.unlock()
                return c.0
            }
            if !Self.isRefreshing {
                Self.isRefreshing = true
                Self.memLock.unlock()
                DispatchQueue.global(qos: .utility).async {
                    self.refreshInBackground()
                }
            } else {
                Self.memLock.unlock()
            }
            return c.0
        }
        Self.memLock.unlock()

        return discoverAndCacheURL()
    }

    private func refreshInBackground() {
        defer {
            Self.memLock.lock()
            Self.isRefreshing = false
            Self.memLock.unlock()
        }
        _ = discoverAndCacheURL()
    }

    private func discoverAndCacheURL() -> String {
        let remoteStr = RemoteConfigManager.shared.currentSites().dizipal
        let remoteNum = Int(firstRegexMatch("dizipal(\\d+)\\.com", in: remoteStr) ?? "") ?? 2169
        let defaults = UserDefaults.standard
        let saved = defaults.integer(forKey: lastNumKey)
        let base = max(saved >= 2100 ? saved : 2169, remoteNum)

        if let hit = probe(num: base) {
            defaults.set(hit.0, forKey: lastNumKey)
            defaults.set(hit.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (hit.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return hit.1
        }
        var candidates: [Int] = []
        for i in 1...10 { candidates.append(base + i) }
        for i in 1...3 where base - i >= 2100 { candidates.append(base - i) }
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
        _ = grp.wait(timeout: .now() + 5.5)
        if let w = winner {
            defaults.set(w.0, forKey: lastNumKey)
            defaults.set(w.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (w.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return w.1
        }
        let fb = defaults.string(forKey: lastURLKey) ?? (remoteStr.hasSuffix("/") ? remoteStr : "\(remoteStr)/")
        Self.memLock.lock(); Self.memCache = (fb, Date().timeIntervalSince1970 - Self.cacheTTL + 45); Self.memLock.unlock()
        return fb
    }
}

final class DizipalOrjDomainFinder {
    private let lastNumKey = "FilmIzle.DizipalOrjLastNum"
    private let lastURLKey = "FilmIzle.DizipalOrjLastURL"
    private static var memCache: (String, TimeInterval)?
    private static var isRefreshing = false
    private static let memLock = NSLock()
    static let cacheTTL: TimeInterval = kDomainMemCacheTTL

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    static func clearCache() {
        memLock.lock()
        memCache = nil
        isRefreshing = false
        memLock.unlock()
    }

    private func probeDomain(_ num: Int) -> (Int, String)? {
        let urlStr = "https://dizipalorjinal\(num).com/"
        guard let url = URL(string: urlStr) else { return nil }
        let headers = [
            "User-Agent": kDesktopUserAgent,
            "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
            "Referer": urlStr
        ]
        guard let res = probeURLWithDoH(session: session, url: url, headers: headers, timeout: 5.0),
              (200...399).contains(res.status) else { return nil }
        let body = res.body.lowercased()
        if body.contains("dizipal") || body.contains("diziler") {
            let hostStr = res.finalURL.host?.lowercased() ?? "dizipalorjinal\(num).com"
            var best = Int(firstRegexMatch("dizipalorjinal(\\d+)\\.com", in: hostStr) ?? "") ?? num
            for m in allRegexMatches("https?://dizipalorjinal(\\d+)\\.com", in: body, options: [.caseInsensitive]) {
                if let r = Range(m.range(at: 1), in: body), let n = Int(body[r]), n > best { best = n }
            }
            return (best, "https://dizipalorjinal\(best).com/")
        }
        return nil
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache {
            if Date().timeIntervalSince1970 - c.1 < Self.cacheTTL {
                Self.memLock.unlock()
                return c.0
            }
            if !Self.isRefreshing {
                Self.isRefreshing = true
                Self.memLock.unlock()
                DispatchQueue.global(qos: .utility).async {
                    self.refreshInBackground()
                }
            } else {
                Self.memLock.unlock()
            }
            return c.0
        }
        Self.memLock.unlock()

        return discoverAndCacheURL()
    }

    private func refreshInBackground() {
        defer {
            Self.memLock.lock()
            Self.isRefreshing = false
            Self.memLock.unlock()
        }
        _ = discoverAndCacheURL()
    }

    private func discoverAndCacheURL() -> String {
        let remoteStr = RemoteConfigManager.shared.currentSites().dizipalorj
        let remoteNum = Int(firstRegexMatch("dizipalorjinal(\\d+)\\.com", in: remoteStr) ?? "") ?? 35
        let defaults = UserDefaults.standard
        let saved = defaults.integer(forKey: lastNumKey)
        let base = max(saved >= 34 ? saved : 35, remoteNum)

        if let hit = probeDomain(base) {
            defaults.set(hit.0, forKey: lastNumKey)
            defaults.set(hit.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (hit.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return hit.1
        }
        var candidates: [Int] = []
        for i in 1...10 { candidates.append(base + i) }
        for i in 1...3 where base - i > 0 { candidates.append(base - i) }
        let grp = DispatchGroup()
        let lock = NSLock()
        var winner: (Int, String)?
        for n in candidates {
            grp.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { grp.leave() }
                lock.lock(); let done = (winner != nil); lock.unlock()
                if done { return }
                if let hit = self.probeDomain(n) {
                    lock.lock(); if winner == nil { winner = hit }; lock.unlock()
                }
            }
        }
        _ = grp.wait(timeout: .now() + 5.5)
        if let w = winner {
            defaults.set(w.0, forKey: lastNumKey)
            defaults.set(w.1, forKey: lastURLKey)
            Self.memLock.lock(); Self.memCache = (w.1, Date().timeIntervalSince1970); Self.memLock.unlock()
            return w.1
        }
        let fb = defaults.string(forKey: lastURLKey) ?? (remoteStr.hasSuffix("/") ? remoteStr : "\(remoteStr)/")
        Self.memLock.lock(); Self.memCache = (fb, Date().timeIntervalSince1970 - Self.cacheTTL + 45); Self.memLock.unlock()
        return fb
    }
}

final class DDiziBoxDomainFinder {
    private static var memCache: (String, TimeInterval)?
    private static var isRefreshing = false
    private static let memLock = NSLock()
    static let cacheTTL: TimeInterval = kDomainMemCacheTTL

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    static func clearCache() {
        memLock.lock()
        memCache = nil
        isRefreshing = false
        memLock.unlock()
    }

    func resolveLatestURL() -> String {
        Self.memLock.lock()
        if let c = Self.memCache {
            if Date().timeIntervalSince1970 - c.1 < Self.cacheTTL {
                Self.memLock.unlock()
                return c.0
            }
            if !Self.isRefreshing {
                Self.isRefreshing = true
                Self.memLock.unlock()
                DispatchQueue.global(qos: .utility).async {
                    self.refreshInBackground()
                }
            } else {
                Self.memLock.unlock()
            }
            return c.0
        }
        Self.memLock.unlock()

        return discoverAndCacheURL()
    }

    private func refreshInBackground() {
        defer {
            Self.memLock.lock()
            Self.isRefreshing = false
            Self.memLock.unlock()
        }
        _ = discoverAndCacheURL()
    }

    private func discoverAndCacheURL() -> String {
        let configured = RemoteConfigManager.shared.ddiziBoxBase
        let candidates = [configured, "https://ddizibox.live", "https://ddizibox.icu"]
        var unique: [String] = []
        for c in candidates {
            let trimmed = c.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !trimmed.isEmpty && !unique.contains(trimmed) { unique.append(trimmed) }
        }

        for cand in unique {
            guard let url = URL(string: cand + "/") else { continue }
            if let res = probeURLWithDoH(session: session, url: url, headers: ["User-Agent": kDesktopUserAgent], timeout: 4.5),
               (200...399).contains(res.status),
               let scheme = res.finalURL.scheme, let host = res.finalURL.host {
                let resolved = "\(scheme)://\(host)/"
                Self.memLock.lock()
                Self.memCache = (resolved, Date().timeIntervalSince1970)
                Self.memLock.unlock()
                return resolved
            }
        }
        let fb = unique.first.map { $0 + "/" } ?? "https://ddizibox.live/"
        Self.memLock.lock()
        Self.memCache = (fb, Date().timeIntervalSince1970 - Self.cacheTTL + 45)
        Self.memLock.unlock()
        return fb
    }
}
