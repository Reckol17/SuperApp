import Foundation
import WebKit

struct EpisodeItem: Identifiable, Hashable {
    var id: String { "\(season):\(episode)" }
    let season: Int
    let episode: Int
    let name: String
    let date: String
    let title: String
    let url: String
    let urls: [String]
    let watchKey: String
}

struct SeriesDetail {
    let title: String
    let poster: String
    let url: String
    let seasons: [Int: [EpisodeItem]]

    var sortedSeasonNumbers: [Int] { seasons.keys.sorted() }
}

final class WebViewHTMLFetcher: NSObject, WKNavigationDelegate {
    static let shared = WebViewHTMLFetcher()
    private let serialQueue = DispatchQueue(label: "FilmIzleIOS.WebViewHTMLFetcher")
    private var webView: WKWebView?
    private var pendingSem: DispatchSemaphore?

    private func ensureWebView() -> WKWebView {
        if let wv = webView { return wv }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: cfg)
        wv.customUserAgent = kDesktopUserAgent
        wv.navigationDelegate = self
        webView = wv
        return wv
    }

    func teardown() {
        DispatchQueue.main.async {
            self.pendingSem?.signal()
            self.pendingSem = nil
            self.webView?.stopLoading()
            self.webView?.navigationDelegate = nil
            self.webView = nil
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pendingSem?.signal() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { pendingSem?.signal() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { pendingSem?.signal() }

    func fetch(urlString: String, asText: Bool = false) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        return serialQueue.sync {
            let loadSem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                let wv = self.ensureWebView()
                self.pendingSem = loadSem
                var req = URLRequest(url: url)
                req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
                wv.load(req)
            }
            _ = loadSem.wait(timeout: .now() + 8)

            let js = asText ? "document.body ? document.body.innerText : ''" : "document.documentElement ? document.documentElement.outerHTML : ''"
            var resultText: String?
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                let evalSem = DispatchSemaphore(value: 0)
                var snap: String?
                DispatchQueue.main.async {
                    self.webView?.evaluateJavaScript(js) { val, _ in
                        snap = val as? String
                        evalSem.signal()
                    }
                }
                _ = evalSem.wait(timeout: .now() + 2)
                if let s = snap, !s.isEmpty {
                    let isChallenge = s.contains("Doğrulama · DiziPAL") || s.contains("/_bcs?t=") || s.contains("Just a moment")
                    if !isChallenge { resultText = s; break }
                }
                Thread.sleep(forTimeInterval: 0.45)
            }
            DispatchQueue.main.async { self.pendingSem = nil }
            return resultText
        }
    }
}

final class CatalogService {
    static let shared = CatalogService()
    private let diziFinder = DiziDomainFinder()
    private let dizipalFinder = DizipalDomainFinder()
    private let dizipalOrjFinder = DizipalOrjDomainFinder()
    private let ddiziFinder = DDiziBoxDomainFinder()

    private var hfkBase: String { RemoteConfigManager.shared.hdFilmKedisiBase }
    private var hfkHome: String { hfkBase + "/" }
    private var ddiziHome: String { ddiziFinder.resolveLatestURL() }
    private var ddiziBase: String {
        let h = ddiziHome
        return h.hasSuffix("/") ? String(h.dropLast()) : h
    }

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        cfg.httpShouldSetCookies = true
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    func cancelAllRequests() {
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    private func absURL(_ uri: String, baseURL: String) -> String {
        guard let base = URL(string: baseURL),
              let resolved = URL(string: uri, relativeTo: base)?.absoluteURL else { return uri }
        return resolved.absoluteString
    }

    private func fetchHTML(_ urlString: String, referer: String, extraHeaders: [String: String] = [:]) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let host = url.host?.lowercased() ?? ""
        var headers: [String: String] = [
            "User-Agent": kDesktopUserAgent,
            "Referer": referer,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "tr-TR,tr;q=0.9,en-US;q=0.8,en;q=0.7"
        ]
        for (k, v) in extraHeaders { headers[k] = v }

        let triedDoHFirst = (url.scheme?.lowercased() == "https" && DoHHTTPClient.shared.shouldUseDoHFirst(for: host))
        if triedDoHFirst {
            if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "GET", headers: headers, timeout: 12),
               (200...299).contains(resp.statusCode) {
                return String(decoding: resp.data, as: UTF8.self)
            }
        }

        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let sem = DispatchSemaphore(value: 0)
        var out: String?
        var directFailed = false
        let task = session.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if err != nil { directFailed = true; return }
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), let d = data {
                out = String(decoding: d, as: UTF8.self)
            }
        }
        task.resume()
        if sem.wait(timeout: .now() + 12) == .timedOut {
            task.cancel()
            directFailed = true
        }
        if let result = out { return result }
        if directFailed && !triedDoHFirst && url.scheme?.lowercased() == "https" {
            DoHHTTPClient.shared.markNeedsDoH(host)
            if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "GET", headers: headers, timeout: 12),
               (200...299).contains(resp.statusCode) {
                return String(decoding: resp.data, as: UTF8.self)
            }
        }
        return nil
    }

    private func isChallengeHTML(_ html: String?) -> Bool {
        guard let h = html, !h.isEmpty else { return false }
        return h.contains("Doğrulama · DiziPAL") || h.contains("/_bcs?t=") || h.contains("Just a moment")
    }

    private func fetchDizipalOrjContent(_ urlString: String, referer: String, asText: Bool = false) -> String? {
        let extra: [String: String] = asText
            ? ["Accept": "application/json, text/plain, */*"]
            : [
                "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
            ]
        return fetchHTML(urlString, referer: referer, extraHeaders: extra)
    }

    private func fetchDizipalContent(_ urlString: String, referer: String, asText: Bool = false) -> String? {
        let extra: [String: String] = asText
            ? ["Accept": "application/json, text/plain, */*"]
            : [
                "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8",
                "Sec-Fetch-Dest": "document",
                "Sec-Fetch-Mode": "navigate",
                "Sec-Fetch-Site": "same-origin"
            ]
        let direct = fetchHTML(urlString, referer: referer, extraHeaders: extra)
        if let d = direct, !isChallengeHTML(d) { return d }
        return WebViewHTMLFetcher.shared.fetch(urlString: urlString, asText: asText) ?? direct
    }

    private func interleave(_ lists: [[[String: Any]]]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let maxCount = lists.map { $0.count }.max() ?? 0
        for idx in 0..<maxCount {
            for list in lists where idx < list.count { out.append(list[idx]) }
        }
        return out
    }

    func parseCards(_ html: String, domainURL: String, searchOnly: Bool) -> [[String: Any]] {
        var items: [[String: Any]] = []
        var seen = Set<String>()
        let pattern = "<a\\b[^>]*href=[\"']((?:https?://[^\"']+)?/(dizi|film)/([^/\"'\\?#]+))[\"'][^>]*>(.*?)</a>"
        for m in allRegexMatches(pattern, in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            guard let rHref = Range(m.range(at: 1), in: html),
                  let rKind = Range(m.range(at: 2), in: html),
                  let rSlug = Range(m.range(at: 3), in: html),
                  let rInner = Range(m.range(at: 4), in: html) else { continue }
            let rawHref = String(html[rHref])
            let kind = String(html[rKind]).lowercased()
            let slug = String(html[rSlug])
            let inner = String(html[rInner])
            if searchOnly && !inner.contains("chevron_right") { continue }

            let fullURL: String
            if rawHref.hasPrefix("http://") || rawHref.hasPrefix("https://") { fullURL = rawHref }
            else if let base = URL(string: domainURL), let res = URL(string: rawHref, relativeTo: base)?.absoluteString { fullURL = res }
            else { continue }
            guard !seen.contains(fullURL) else { continue }
            seen.insert(fullURL)

            var poster = ""
            if let imgSrc = firstRegexMatch("<img[^>]+(?:data-src|src)=[\"']([^\"']+)[\"']", in: inner, options: [.caseInsensitive]),
               let base = URL(string: domainURL),
               let pURL = URL(string: htmlUnescapeBasic(imgSrc), relativeTo: base)?.absoluteString {
                poster = pURL
            }
            var altTitle = htmlUnescapeBasic(firstRegexMatch("<img[^>]+alt=[\"']([^\"']+)[\"']", in: inner, options: [.caseInsensitive]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let rx = try? NSRegularExpression(pattern: "\\s+(?:Dizi|Film)\\s+izle\\s*$", options: [.caseInsensitive]) {
                altTitle = rx.stringByReplacingMatches(in: altTitle, range: NSRange(altTitle.startIndex..., in: altTitle), withTemplate: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            var cleaned = inner
            if let spanRx = try? NSRegularExpression(pattern: "<span[^>]*material[^>]*>.*?</span>", options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                cleaned = spanRx.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned), withTemplate: " ")
            }
            if let tagRx = try? NSRegularExpression(pattern: "<[^>]+>") {
                cleaned = tagRx.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned), withTemplate: " ")
            }
            cleaned = htmlUnescapeBasic(cleaned)
                .replacingOccurrences(of: "chevron_right", with: " ")
                .replacingOccurrences(of: "star", with: " ")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            for prefix in ["DİZİ ", "FİLM "] where cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }

            let normC = normalizeTurkishLower(cleaned).trimmingCharacters(in: .whitespaces)
            if ["izle", "hemen izle", "devam et", "detay", "tumunu gor"].contains(normC) {
                if poster.isEmpty && altTitle.isEmpty { continue }
                cleaned = !altTitle.isEmpty ? altTitle : slug.replacingOccurrences(of: "-", with: " ").capitalized
            }

            var title = cleaned.isEmpty ? slug.replacingOccurrences(of: "-", with: " ").capitalized : cleaned
            var meta = ""
            let numericCheck = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "0123456789. "))
            if !altTitle.isEmpty {
                title = altTitle
                if numericCheck.isEmpty && !cleaned.isEmpty {
                    meta = "IMDb \(cleaned)"
                } else if let mMeta = firstRegexMatch("\\b((?:Dizi|Film)\\s+\\d{4}(?:\\s*·\\s*[\\d.]+)?|\\d+\\.\\d+\\s+\\d{4}|(?:19|20)\\d{2})\\b", in: cleaned) {
                    meta = mMeta
                }
            } else if let mMeta = firstRegexMatch("\\b((?:Dizi|Film)\\s+\\d{4}(?:\\s*·\\s*[\\d.]+)?|\\d+\\.\\d+\\s+\\d{4}|\\d{4})$", in: title) {
                meta = mMeta
                title = title.replacingOccurrences(of: mMeta, with: "").trimmingCharacters(in: .whitespaces)
                if title.isEmpty { title = altTitle.isEmpty ? slug : altTitle }
            }
            items.append(["title": title, "url": fullURL, "kind": kind, "poster": poster, "meta": meta])
        }
        return items
    }

    func parseHFKCards(_ html: String) -> [[String: Any]] {
        var items: [[String: Any]] = []
        var seen = Set<String>()
        let pat = "<a\\b[^>]*href=[\"'](/film/([^/\"'\\?#]+))[\"'][^>]*>(.*?)</a>"
        for m in allRegexMatches(pat, in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            guard let rHref = Range(m.range(at: 1), in: html),
                  let rSlug = Range(m.range(at: 2), in: html),
                  let rInner = Range(m.range(at: 3), in: html) else { continue }
            let fullURL = hfkBase + String(html[rHref])
            let slug = String(html[rSlug])
            let inner = String(html[rInner])
            guard !seen.contains(fullURL) else { continue }
            seen.insert(fullURL)
            let alt = htmlUnescapeBasic(firstRegexMatch("<img[^>]+alt=[\"']([^\"']+)[\"']", in: inner, options: [.caseInsensitive]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var poster = ""
            if let imgSrc = firstRegexMatch("<img[^>]+(?:data-src|src)=[\"']([^\"']+)[\"']", in: inner, options: [.caseInsensitive]),
               let base = URL(string: hfkHome),
               let pURL = URL(string: htmlUnescapeBasic(imgSrc), relativeTo: base)?.absoluteString {
                poster = pURL
            }
            if poster.isEmpty && alt.isEmpty { continue }
            var cleanedTxt = inner
            if let tagRx = try? NSRegularExpression(pattern: "<[^>]+>") {
                cleanedTxt = tagRx.stringByReplacingMatches(in: cleanedTxt, range: NSRange(cleanedTxt.startIndex..., in: cleanedTxt), withTemplate: " ")
            }
            let yr = firstRegexMatch("\\b(19\\d{2}|20\\d{2})\\b", in: htmlUnescapeBasic(cleanedTxt))
            items.append([
                "title": alt.isEmpty ? slug.replacingOccurrences(of: "-", with: " ").capitalized : alt,
                "url": fullURL, "kind": "film", "poster": poster,
                "meta": yr != nil ? "\(yr!) · HDFilmKedisi" : "HDFilmKedisi"
            ])
        }
        return items
    }

    private func canonicalSlugKey(url: String, kind: String) -> String? {
        guard let parsed = URL(string: url) else { return nil }
        let comps = parsed.pathComponents.filter { $0 != "/" }
        guard comps.count >= 2 else { return nil }
        let prefix = comps[0].lowercased()
        guard ["dizi", "diziler", "film", "filmler"].contains(prefix) else { return nil }
        var slug = comps[1].lowercased()
        if let rx = try? NSRegularExpression(pattern: "-(?:izle|(?:19|20)\\d{2})$") {
            slug = rx.stringByReplacingMatches(in: slug, range: NSRange(slug.startIndex..., in: slug), withTemplate: "")
        }
        let normSlug = normalizeCatalogKey(slug.replacingOccurrences(of: "-", with: " "))
        return normSlug.isEmpty ? nil : "\(normSlug)|\(kind)"
    }

    func mergeCatalogItems(_ items: [[String: Any]]) -> [CatalogItem] {
        var merged: [String: [String: Any]] = [:]
        var slugAlias: [String: String] = [:]
        var order: [String] = []
        for it in items {
            let title = (it["title"] as? String) ?? ""
            let kind = (it["kind"] as? String) ?? "dizi"
            let url = (it["url"] as? String) ?? ""
            let norm = normalizeCatalogKey(title)
            let primaryKey = "\(norm.isEmpty ? url : norm)|\(kind)"
            let sKey = canonicalSlugKey(url: url, kind: kind)
            let key: String
            if merged[primaryKey] != nil {
                key = primaryKey
            } else if let sk = sKey, let existingKey = slugAlias[sk], merged[existingKey] != nil {
                key = existingKey
            } else {
                key = primaryKey
            }
            if let sk = sKey, slugAlias[sk] == nil {
                slugAlias[sk] = key
            }

            let srcName = url.contains("hdfilmkedisi") ? "HDFilmKedisi"
                : (url.contains("dizipalorjinal") ? "DiziPAL Orj"
                : (url.contains("dizipal") ? "DiziPAL"
                : (url.contains("ddizibox.") ? "DDiziBOX"
                : (url.contains("dizibox.") ? "DiziBOX" : "Dizi.life"))))

            if merged[key] == nil {
                var entry = it
                entry["urls"] = [url]
                entry["sources"] = [srcName]
                var cleanT = title
                if let rx = try? NSRegularExpression(pattern: "\\s+(?:Dizi|Film)\\s+izle\\s*$", options: [.caseInsensitive]) {
                    cleanT = rx.stringByReplacingMatches(in: cleanT, range: NSRange(cleanT.startIndex..., in: cleanT), withTemplate: "").trimmingCharacters(in: .whitespaces)
                }
                entry["title"] = cleanT.isEmpty ? title : cleanT
                merged[key] = entry
                order.append(key)
            } else if var existing = merged[key] {
                var urls = (existing["urls"] as? [String]) ?? []
                if !urls.contains(url) { urls.append(url) }
                existing["urls"] = urls
                var srcs = (existing["sources"] as? [String]) ?? []
                if !srcs.contains(srcName) { srcs.append(srcName) }
                existing["sources"] = srcs
                if ((existing["poster"] as? String) ?? "").isEmpty, let p = it["poster"] as? String, !p.isEmpty {
                    existing["poster"] = p
                }
                merged[key] = existing
            }
        }
        return order.compactMap { k in
            guard var e = merged[k] else { return nil }
            let srcs = (e["sources"] as? [String]) ?? []
            if srcs.count > 1 {
                let yr = firstRegexMatch("\\b(19\\d{2}|20\\d{2})\\b", in: (e["meta"] as? String) ?? "")
                e["meta"] = "\(yr != nil ? "\(yr!) · " : "")\(srcs.count) Kaynak"
            }
            if (e["kind"] as? String) == "film" {
                let urls = (e["urls"] as? [String]) ?? []
                e["watch_key"] = WatchHistoryStore.shared.makeWatchKey(urls: urls, title: (e["title"] as? String) ?? "")
            }
            return CatalogItem.fromDict(e)
        }
    }

    func getHomeCatalog() -> [CatalogItem] {
        let grp = DispatchGroup()
        var hfkItems: [[String: Any]] = []
        var dbItems: [[String: Any]] = []
        var dlItems: [[String: Any]] = []
        var dpItems: [[String: Any]] = []
        var dpoItems: [[String: Any]] = []

        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { grp.leave() }
            if let html = self.fetchHTML(self.hfkHome, referer: self.hfkHome) {
                hfkItems = Array(self.parseHFKCards(html).prefix(12))
            }
        }
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { grp.leave() }
            if let html = self.fetchHTML(self.ddiziHome, referer: self.ddiziHome) {
                var parsed = Array(self.parseCards(html, domainURL: self.ddiziHome, searchOnly: false).prefix(16))
                for i in parsed.indices {
                    let m = (parsed[i]["meta"] as? String) ?? ""
                    parsed[i]["meta"] = m.isEmpty ? "DDiziBOX" : "\(m) · DDiziBOX"
                }
                dbItems = parsed
            }
        }
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { grp.leave() }
            let dURL = self.diziFinder.resolveLatestURL()
            if let html = self.fetchHTML(dURL, referer: dURL) {
                var parsed = Array(self.parseCards(html, domainURL: dURL, searchOnly: false).prefix(16))
                for i in parsed.indices {
                    let m = (parsed[i]["meta"] as? String) ?? ""
                    parsed[i]["meta"] = m.isEmpty ? "Dizi.life" : "\(m) · Dizi.life"
                }
                dlItems = parsed
            }
        }
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { grp.leave() }
            let dpURL = self.dizipalFinder.resolveLatestURL()
            if let html = self.fetchDizipalContent(dpURL, referer: dpURL) {
                var parsed = Array(self.parseCards(html, domainURL: dpURL, searchOnly: false).prefix(12))
                for i in parsed.indices {
                    let m = (parsed[i]["meta"] as? String) ?? ""
                    parsed[i]["meta"] = m.isEmpty ? "DiziPAL" : "\(m) · DiziPAL"
                }
                dpItems = parsed
            }
        }
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { grp.leave() }
            let dpoURL = self.dizipalOrjFinder.resolveLatestURL()
            let base = dpoURL.hasSuffix("/") ? String(dpoURL.dropLast()) : dpoURL
            if let dpoHTML = self.fetchDizipalOrjContent("\(base)/diziler", referer: dpoURL) {
                var parsed: [[String: Any]] = []
                var seen = Set<String>()
                for m in allRegexMatches("<a[^>]+href=[\"'](/(?:diziler|filmler)/[^\"'?#]+)[\"'][^>]*>(.*?)</a>", in: dpoHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                    guard let rHref = Range(m.range(at: 1), in: dpoHTML), let rInner = Range(m.range(at: 2), in: dpoHTML) else { continue }
                    let href = String(dpoHTML[rHref]), inner = String(dpoHTML[rInner])
                    let fullU = self.absURL(href, baseURL: dpoURL)
                    if seen.contains(fullU) { continue }
                    guard let titleRaw = firstRegexMatch("<img[^>]+alt=[\"']([^\"']+)[\"']", in: inner, options: [.caseInsensitive]),
                          !titleRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    seen.insert(fullU)
                    let posterRaw = firstRegexMatch("<img[^>]+(?:src|data-src)=[\"']([^\"']+)[\"']", in: inner, options: [.caseInsensitive]) ?? ""
                    parsed.append([
                        "title": htmlUnescapeBasic(titleRaw).trimmingCharacters(in: .whitespacesAndNewlines),
                        "url": fullU,
                        "poster": posterRaw.isEmpty ? "" : self.absURL(htmlUnescapeBasic(posterRaw), baseURL: dpoURL),
                        "kind": href.hasPrefix("/filmler/") ? "film" : "dizi",
                        "meta": "DiziPAL Orj"
                    ])
                    if parsed.count >= 12 { break }
                }
                dpoItems = parsed
            }
        }
        _ = grp.wait(timeout: .now() + 18)
        return Array(mergeCatalogItems(interleave([hfkItems, dlItems, dbItems, dpItems, dpoItems])).prefix(40))
    }

    func searchCatalog(query: String) -> [CatalogItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return getHomeCatalog() }
        let encQ = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q

        let group = DispatchGroup()
        var hfkItems: [[String: Any]] = []
        var dbItems: [[String: Any]] = []
        var dlItems: [[String: Any]] = []
        var dpItems: [[String: Any]] = []
        var dpoItems: [[String: Any]] = []

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            if let html = self.fetchHTML("\(self.hfkBase)/aranan?q=\(encQ)", referer: self.hfkHome) {
                hfkItems = Array(self.parseHFKCards(html).prefix(20))
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            if let html = self.fetchHTML("\(self.ddiziBase)/ara?q=\(encQ)", referer: self.ddiziHome) {
                var parsed = Array(self.parseCards(html, domainURL: self.ddiziHome, searchOnly: false).prefix(25))
                for i in parsed.indices {
                    let m = (parsed[i]["meta"] as? String) ?? ""
                    parsed[i]["meta"] = m.isEmpty ? "DDiziBOX" : "\(m) · DDiziBOX"
                }
                dbItems = parsed
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let dURL = self.diziFinder.resolveLatestURL()
            let base = dURL.hasSuffix("/") ? String(dURL.dropLast()) : dURL
            if let html = self.fetchHTML("\(base)/ara?q=\(encQ)", referer: dURL) {
                var parsed = self.parseCards(html, domainURL: dURL, searchOnly: true)
                if parsed.isEmpty { parsed = self.parseCards(html, domainURL: dURL, searchOnly: false) }
                parsed = Array(parsed.prefix(25))
                for i in parsed.indices {
                    let m = (parsed[i]["meta"] as? String) ?? ""
                    parsed[i]["meta"] = m.isEmpty ? "Dizi.life" : "\(m) · Dizi.life"
                }
                dlItems = parsed
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let dpURL = self.dizipalFinder.resolveLatestURL()
            let base = dpURL.hasSuffix("/") ? String(dpURL.dropLast()) : dpURL
            if let html = self.fetchDizipalContent("\(base)/arama?q=\(encQ)", referer: dpURL) {
                var parsed = Array(self.parseCards(html, domainURL: dpURL, searchOnly: false).prefix(25))
                for i in parsed.indices {
                    let m = (parsed[i]["meta"] as? String) ?? ""
                    parsed[i]["meta"] = m.isEmpty ? "DiziPAL" : "\(m) · DiziPAL"
                }
                dpItems = parsed
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let dpoURL = self.dizipalOrjFinder.resolveLatestURL()
            let base = dpoURL.hasSuffix("/") ? String(dpoURL.dropLast()) : dpoURL
            if let jsonText = self.fetchDizipalOrjContent("\(base)/api/v1/search?q=\(encQ)&per_page=15", referer: dpoURL, asText: true),
               let jsonData = jsonText.data(using: .utf8),
               let payload = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
               let rows = payload["data"] as? [[String: Any]] {
                var parsed: [[String: Any]] = []
                for row in rows {
                    let slug = ((row["slug"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = htmlUnescapeBasic((row["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if slug.isEmpty || title.isEmpty { continue }
                    let kind = ((row["type"] as? String) ?? "").lowercased() == "movie" ? "film" : "dizi"
                    let prefix = kind == "film" ? "filmler" : "diziler"
                    var poster = (row["poster_url"] as? String) ?? ""
                    if !poster.isEmpty && !poster.hasPrefix("http") { poster = self.absURL(poster, baseURL: dpoURL) }
                    let year = row["year"] != nil ? "\(row["year"]!)" : ""
                    parsed.append([
                        "title": title, "url": "\(base)/\(prefix)/\(slug)", "poster": poster,
                        "kind": kind, "meta": year.isEmpty ? "DiziPAL Orj" : "\(year) · DiziPAL Orj"
                    ])
                }
                dpoItems = Array(parsed.prefix(25))
            }
        }
        _ = group.wait(timeout: .now() + 18)
        return Array(mergeCatalogItems(interleave([hfkItems, dlItems, dbItems, dpItems, dpoItems])).prefix(40))
    }

    private func extractDDiziBOXEpisodeNames(_ html: String, slug: String) -> [String: (String, String)] {
        var names: [String: (String, String)] = [:]
        let escSlug = NSRegularExpression.escapedPattern(for: slug)
        let pat = "<a\\b[^>]*href=[\"'][^\"']*/dizi/\(escSlug)/sezon-(\\d+)/bolum-(\\d+)[\"'][^>]*>(.*?)</a>"
        for m in allRegexMatches(pat, in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            guard let rS = Range(m.range(at: 1), in: html), let rE = Range(m.range(at: 2), in: html), let rIn = Range(m.range(at: 3), in: html) else { continue }
            let sNum = Int(html[rS]) ?? 0, eNum = Int(html[rE]) ?? 0
            var txt = String(html[rIn])
            if let tagRx = try? NSRegularExpression(pattern: "<[^>]+>") {
                txt = tagRx.stringByReplacingMatches(in: txt, range: NSRange(txt.startIndex..., in: txt), withTemplate: " ")
            }
            txt = htmlUnescapeBasic(txt).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty || txt.lowercased().contains("ilk bölüm") { continue }
            var epDate = ""
            if let dMatch = firstRegexMatch("\\b(\\d{1,2}\\s+(?:Oca|Şub|Mar|Nis|May|Haz|Tem|Ağu|Eyl|Eki|Kas|Ara)\\s+\\d{4})\\s*$", in: txt, options: [.caseInsensitive]) {
                epDate = dMatch
                if let r = txt.range(of: dMatch) { txt = String(txt[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
            }
            if let rx1 = try? NSRegularExpression(pattern: "\\b\(sNum)\\.\\s*Sezon\\s*\(eNum)\\.\\s*Bölüm\\b.*$", options: [.caseInsensitive]) {
                txt = rx1.stringByReplacingMatches(in: txt, range: NSRange(txt.startIndex..., in: txt), withTemplate: "").trimmingCharacters(in: .whitespaces)
            }
            let k = "\(sNum):\(eNum)"
            if (!txt.isEmpty || !epDate.isEmpty) && names[k] == nil { names[k] = (txt, epDate) }
        }
        return names
    }

    private func fetchSingleSeries(_ seriesURL: String) -> SeriesDetail? {
        guard let parsed = URL(string: seriesURL), let host = parsed.host?.lowercased() else { return nil }
        let base = "\(parsed.scheme ?? "https")://\(parsed.host ?? "")"
        let htmlOpt: String? = host.contains("dizipalorjinal")
            ? fetchDizipalOrjContent(seriesURL, referer: base + "/")
            : (host.contains("dizipal")
                ? fetchDizipalContent(seriesURL, referer: base + "/")
                : fetchHTML(seriesURL, referer: base + "/"))
        guard let html = htmlOpt else { return nil }
        return parseSeriesHTML(html, seriesURL: seriesURL, fetchExtraSeasons: true)
    }

    func parseSeriesHTML(_ html: String, seriesURL: String, fetchExtraSeasons: Bool = false) -> SeriesDetail? {
        guard let parsed = URL(string: seriesURL), let host = parsed.host?.lowercased() else { return nil }
        let base = "\(parsed.scheme ?? "https")://\(parsed.host ?? "")"

        var title = "Dizi"
        if var rawH1 = firstRegexMatch("<h1[^>]*>(.*?)</h1>", in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            if let tagRx = try? NSRegularExpression(pattern: "<[^>]+>") {
                rawH1 = tagRx.stringByReplacingMatches(in: rawH1, range: NSRange(rawH1.startIndex..., in: rawH1), withTemplate: "")
            }
            let t = htmlUnescapeBasic(rawH1).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { title = t }
        }
        var poster = ""
        if let og = firstRegexMatch("<meta[^>]+property=[\"']og:image[\"'][^>]+content=[\"']([^\"']+)[\"']", in: html, options: [.caseInsensitive]),
           let pURL = URL(string: htmlUnescapeBasic(og), relativeTo: URL(string: base + "/"))?.absoluteString {
            poster = pURL
        }

        let slug = parsed.pathComponents.last ?? "dizi"
        let escSlug = NSRegularExpression.escapedPattern(for: slug)
        let isDD = host.contains("ddizibox.")
        let isDPO = host.contains("dizipalorjinal")
        let isDP = !isDPO && host.contains("dizipal")

        var pairSet = Set<String>()
        var pairURLs: [String: String] = [:]
        var epNames: [String: (String, String)] = isDD ? extractDDiziBOXEpisodeNames(html, slug: slug) : [:]
        let epPat = isDP
            ? "/bolum/\(escSlug)-(\\d+)-sezon-(\\d+)-bolum"
            : (isDD ? "/dizi/\(escSlug)/sezon-(\\d+)/bolum-(\\d+)" : "/dizi/\(escSlug)/sezon/(\\d+)/bolum/(\\d+)")

        if isDPO {
            for m in allRegexMatches("href=[\"']([^\"']*?/bolumler/[^\"']*?-s(\\d+)b(\\d+)[^\"']*)[\"']", in: html, options: [.caseInsensitive]) {
                if let rU = Range(m.range(at: 1), in: html), let rs = Range(m.range(at: 2), in: html), let re = Range(m.range(at: 3), in: html) {
                    let key = "\(html[rs]):\(html[re])"
                    pairSet.insert(key)
                    if pairURLs[key] == nil { pairURLs[key] = absURL(htmlUnescapeBasic(String(html[rU])), baseURL: base) }
                }
            }
        } else {
            for m in allRegexMatches(epPat, in: html) {
                if let rs = Range(m.range(at: 1), in: html), let re = Range(m.range(at: 2), in: html) {
                    pairSet.insert("\(html[rs]):\(html[re])")
                }
            }
            if isDP && pairSet.isEmpty {
                for m in allRegexMatches("/bolum/[^/\"']+-(\\d+)-sezon-(\\d+)-bolum", in: html) {
                    if let rs = Range(m.range(at: 1), in: html), let re = Range(m.range(at: 2), in: html) {
                        pairSet.insert("\(html[rs]):\(html[re])")
                    }
                }
            }
        }

        if isDD && fetchExtraSeasons {
            var seasonNums = Set<Int>()
            for m in allRegexMatches("sezon[-=](\\d+)", in: html, options: [.caseInsensitive]) {
                if let r = Range(m.range(at: 1), in: html), let n = Int(html[r]) { seasonNums.insert(n) }
            }
            let present = Set(pairSet.compactMap { Int($0.split(separator: ":")[0]) })
            let missing = seasonNums.subtracting(present).sorted()
            if !missing.isEmpty {
                let grp = DispatchGroup()
                let lck = NSLock()
                for sn in missing {
                    grp.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { grp.leave() }
                        if let sHTML = self.fetchHTML("\(base)/dizi/\(slug)?sezon=\(sn)", referer: seriesURL) {
                            var localPairs: [String] = []
                            for m in allRegexMatches(epPat, in: sHTML) {
                                if let rs = Range(m.range(at: 1), in: sHTML), let re = Range(m.range(at: 2), in: sHTML) {
                                    localPairs.append("\(sHTML[rs]):\(sHTML[re])")
                                }
                            }
                            let localNames = self.extractDDiziBOXEpisodeNames(sHTML, slug: slug)
                            lck.lock()
                            for p in localPairs { pairSet.insert(p) }
                            for (k, v) in localNames { epNames[k] = v }
                            lck.unlock()
                        }
                    }
                }
                _ = grp.wait(timeout: .now() + 12)
            }
        }

        let sortedPairs: [(Int, Int)] = pairSet.compactMap { k in
            let parts = k.split(separator: ":")
            guard parts.count == 2, let s = Int(parts[0]), let e = Int(parts[1]) else { return nil }
            return (s, e)
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }

        var seasons: [Int: [EpisodeItem]] = [:]
        for (s, e) in sortedPairs {
            let epURL = isDPO
                ? (pairURLs["\(s):\(e)"] ?? "\(base)/bolumler/\(slug)-s\(s)b\(e)")
                : (isDP ? "\(base)/bolum/\(slug)-\(s)-sezon-\(e)-bolum"
                   : (isDD ? "\(base)/dizi/\(slug)/sezon-\(s)/bolum-\(e)" : "\(base)/dizi/\(slug)/sezon/\(s)/bolum/\(e)"))
            let info = epNames["\(s):\(e)"] ?? ("", "")
            let epTitle = info.0.isEmpty ? "\(e). Bölüm" : "\(e). Bölüm — \(info.0)"
            let wk = WatchHistoryStore.shared.makeWatchKey(urls: [epURL], title: title, season: s, episode: e)
            seasons[s, default: []].append(EpisodeItem(
                season: s, episode: e, name: info.0, date: info.1, title: epTitle,
                url: epURL, urls: [epURL], watchKey: wk
            ))
        }
        return SeriesDetail(title: title, poster: poster, url: seriesURL, seasons: seasons)
    }

    func mergeSeriesDetails(_ details: [SeriesDetail], primaryURL: String) -> SeriesDetail? {
        guard let first = details.first else { return nil }
        var mergedSeasons: [Int: [Int: EpisodeItem]] = [:]
        let poster = details.first(where: { !$0.poster.isEmpty })?.poster ?? ""

        for r in details {
            for (sKey, eps) in r.seasons {
                var epMap = mergedSeasons[sKey] ?? [:]
                for ep in eps {
                    if let ex = epMap[ep.episode] {
                        var uList = ex.urls
                        for u in ep.urls where !uList.contains(u) { uList.append(u) }
                        let name = ex.name.isEmpty ? ep.name : ex.name
                        let date = ex.date.isEmpty ? ep.date : ex.date
                        let title = ex.name.isEmpty ? ep.title : ex.title
                        epMap[ep.episode] = EpisodeItem(
                            season: ex.season, episode: ex.episode, name: name, date: date,
                            title: title, url: ex.url, urls: uList, watchKey: ex.watchKey
                        )
                    } else {
                        epMap[ep.episode] = ep
                    }
                }
                mergedSeasons[sKey] = epMap
            }
        }
        var finalSeasons: [Int: [EpisodeItem]] = [:]
        for sKey in mergedSeasons.keys.sorted() {
            if let m = mergedSeasons[sKey] { finalSeasons[sKey] = m.keys.sorted().compactMap { m[$0] } }
        }
        return SeriesDetail(title: first.title, poster: poster, url: primaryURL, seasons: finalSeasons)
    }

    func getSeriesEpisodes(urls: [String]) -> SeriesDetail? {
        guard !urls.isEmpty else { return nil }
        if urls.count == 1 { return fetchSingleSeries(urls[0]) }

        let grp = DispatchGroup()
        let lck = NSLock()
        var results: [SeriesDetail] = []
        for u in urls {
            grp.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { grp.leave() }
                if let r = self.fetchSingleSeries(u) { lck.lock(); results.append(r); lck.unlock() }
            }
        }
        _ = grp.wait(timeout: .now() + 18)
        lck.lock()
        let snapshot = results
        lck.unlock()
        return mergeSeriesDetails(snapshot, primaryURL: urls[0])
    }
}
