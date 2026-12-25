import Foundation

struct MovieStreamResult: Identifiable {
    let id = UUID()
    let sessionID: String
    let title: String
    let resolutionLabel: String
    let sourceLabel: String
    let masterURL: URL
    let audioCount: Int
    let subtitleCount: Int
    let watchKey: String
    let resumeSeconds: Int
    let comparedCount: Int
    var declaredBitrateKbps: Int = 0
}

struct ProbedSource: Identifiable {
    let id = UUID()
    let url: String
    let source: String
    let resolution: String
    let width: Int
    let height: Int
    let bitrateKbps: Int
    let subtitles: Int
    let healthy: Bool
    let error: String
    let streamResult: MovieStreamResult?
}

final class ExtractionError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class StreamExtractor {
    private let session: URLSession
    private let cookieStorage: HTTPCookieStorage

    private var hfkBaseURL: String { RemoteConfigManager.shared.hdFilmKedisiBase }
    private var hfkHomeURL: String { hfkBaseURL + "/" }

    init(cookies: [HTTPCookie] = []) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.httpShouldSetCookies = true
        let storage = cfg.httpCookieStorage ?? HTTPCookieStorage.shared
        for cookie in cookies { storage.setCookie(cookie) }
        cfg.httpCookieStorage = storage
        self.cookieStorage = storage
        self.session = URLSession(configuration: cfg)
    }

    private func cookieHeaderForHDFilmKedisi() -> String {
        let list = cookieStorage.cookies ?? []
        return list.filter { $0.domain.contains("hdfilmkedisi") }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    private func absURL(_ uri: String, baseURL: String? = nil) -> URL? {
        let b = baseURL ?? hfkBaseURL
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") { return URL(string: uri) }
        if let base = URL(string: b), let resolved = URL(string: uri, relativeTo: base)?.absoluteURL {
            return resolved
        }
        if uri.hasPrefix("/") { return URL(string: hfkBaseURL + uri) }
        return URL(string: hfkBaseURL + "/" + uri)
    }

    private func storeDoHCookies(from resp: DoHHTTPClient.Response) {
        guard let sc = resp.headers["set-cookie"], !sc.isEmpty else { return }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": sc], for: resp.finalURL)
        for c in cookies { cookieStorage.setCookie(c) }
    }

    private func syncGet(url: URL, referer: String, retries: Int = 1, extraHeaders: [String: String] = [:]) throws -> (Data, String) {
        let host = url.host?.lowercased() ?? ""
        var headers: [String: String] = [
            "User-Agent": kDesktopUserAgent,
            "Referer": referer,
            "Accept-Language": "tr-TR,tr;q=0.9,en-US;q=0.8,en;q=0.7"
        ]
        if host.contains("hdfilmkedisi") {
            let ck = cookieHeaderForHDFilmKedisi()
            if !ck.isEmpty { headers["Cookie"] = ck }
        }
        for (k, v) in extraHeaders { headers[k] = v }

        let useDoHFirst = (url.scheme?.lowercased() == "https" && DoHHTTPClient.shared.shouldUseDoHFirst(for: host))
        var lastError: Error?

        for attempt in 0...retries {
            if useDoHFirst {
                if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "GET", headers: headers, timeout: 12) {
                    storeDoHCookies(from: resp)
                    if resp.statusCode >= 500 && attempt < retries {
                        Thread.sleep(forTimeInterval: 0.35); continue
                    }
                    guard (200...299).contains(resp.statusCode) else {
                        throw ExtractionError("HTTP \(resp.statusCode) hatası (\(host)).")
                    }
                    return (resp.data, resp.headers["content-type"] ?? "")
                }
            }

            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

            let sem = DispatchSemaphore(value: 0)
            var outData: Data?
            var outResp: HTTPURLResponse?
            var outErr: Error?

            let task = session.dataTask(with: req) { data, resp, err in
                outData = data; outResp = resp as? HTTPURLResponse; outErr = err
                sem.signal()
            }
            task.resume()
            var directNetErr = false
            if sem.wait(timeout: .now() + 12) == .timedOut {
                task.cancel()
                directNetErr = true
                lastError = ExtractionError("Bağlantı zaman aşımına uğradı (\(host)).")
            } else if let err = outErr {
                directNetErr = true
                lastError = ExtractionError("Bağlantı hatası (\(host)): \(err.localizedDescription)")
            }

            if directNetErr && !useDoHFirst && url.scheme?.lowercased() == "https" {
                DoHHTTPClient.shared.markNeedsDoH(host)
                if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "GET", headers: headers, timeout: 12) {
                    storeDoHCookies(from: resp)
                    if (200...299).contains(resp.statusCode) {
                        return (resp.data, resp.headers["content-type"] ?? "")
                    }
                    lastError = ExtractionError("HTTP \(resp.statusCode) hatası (\(host)).")
                }
                if attempt < retries { Thread.sleep(forTimeInterval: 0.35); continue }
                throw lastError!
            }

            if directNetErr {
                if attempt < retries { Thread.sleep(forTimeInterval: 0.35); continue }
                throw lastError ?? ExtractionError("Bağlantı zaman aşımına uğradı (\(host)).")
            }

            guard let http = outResp, let data = outData else {
                lastError = ExtractionError("Sunucudan yanıt alınamadı (\(host)).")
                if attempt < retries { Thread.sleep(forTimeInterval: 0.35); continue }
                throw lastError!
            }
            if http.statusCode >= 500 && attempt < retries {
                Thread.sleep(forTimeInterval: 0.35); continue
            }
            guard (200...299).contains(http.statusCode) else {
                throw ExtractionError("HTTP \(http.statusCode) hatası (\(host)).")
            }
            return (data, http.value(forHTTPHeaderField: "Content-Type") ?? "")
        }
        throw lastError ?? ExtractionError("Bilinmeyen bağlantı hatası.")
    }

    private func syncPostJSON(url: URL, payload: [String: Any], referer: String) throws -> [String: Any] {
        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        let host = url.host?.lowercased() ?? ""
        var headers: [String: String] = [
            "User-Agent": kDesktopUserAgent,
            "Content-Type": "application/json",
            "Referer": referer,
            "Origin": hfkBaseURL
        ]
        let ck = cookieHeaderForHDFilmKedisi()
        if !ck.isEmpty { headers["Cookie"] = ck }

        let triedDoHFirst = (url.scheme?.lowercased() == "https" && DoHHTTPClient.shared.shouldUseDoHFirst(for: host))
        if triedDoHFirst {
            if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "POST", headers: headers, body: bodyData, timeout: 15) {
                storeDoHCookies(from: resp)
                if (200...299).contains(resp.statusCode),
                   let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] {
                    return obj
                }
            }
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = bodyData

        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        var outResp: HTTPURLResponse?
        var outErr: Error?
        let task = session.dataTask(with: req) { data, resp, err in
            outData = data; outResp = resp as? HTTPURLResponse; outErr = err
            sem.signal()
        }
        task.resume()
        let timedOut = (sem.wait(timeout: .now() + 15) == .timedOut)
        if timedOut { task.cancel() }
        if (timedOut || outErr != nil) && !triedDoHFirst && url.scheme?.lowercased() == "https" {
            DoHHTTPClient.shared.markNeedsDoH(host)
            if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "POST", headers: headers, body: bodyData, timeout: 15) {
                storeDoHCookies(from: resp)
                if (200...299).contains(resp.statusCode),
                   let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] {
                    return obj
                }
            }
        }
        if timedOut { throw ExtractionError("Oynatma API zaman aşımına uğradı.") }
        if let err = outErr { throw ExtractionError("Oynatma API hatası: \(err.localizedDescription)") }
        guard let http = outResp, (200...299).contains(http.statusCode), let data = outData,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExtractionError("Oynatma API yanıtı okunamadı.")
        }
        return obj
    }

    private func syncPostForm(url: URL, params: [String: String], referer: String, extraHeaders: [String: String] = [:]) throws -> [String: Any] {
        let host = url.host?.lowercased() ?? ""
        var headers: [String: String] = [
            "User-Agent": kDesktopUserAgent,
            "Referer": referer,
            "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
            "Accept": "application/json, text/javascript, */*; q=0.01",
            "X-Requested-With": "XMLHttpRequest"
        ]
        for (k, v) in extraHeaders { headers[k] = v }
        let bodyStr = params.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v)"
        }.joined(separator: "&")
        let bodyData = bodyStr.data(using: .utf8)

        let triedDoHFirst = (url.scheme?.lowercased() == "https" && DoHHTTPClient.shared.shouldUseDoHFirst(for: host))
        if triedDoHFirst {
            if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "POST", headers: headers, body: bodyData, timeout: 15) {
                storeDoHCookies(from: resp)
                if (200...299).contains(resp.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] {
                    return json
                }
            }
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = bodyData

        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        var outResp: HTTPURLResponse?
        var outErr: Error?
        let task = session.dataTask(with: req) { data, resp, err in
            outData = data; outResp = resp as? HTTPURLResponse; outErr = err
            sem.signal()
        }
        task.resume()
        let timedOut = (sem.wait(timeout: .now() + 15) == .timedOut)
        if timedOut { task.cancel() }
        if (timedOut || outErr != nil) && !triedDoHFirst && url.scheme?.lowercased() == "https" {
            DoHHTTPClient.shared.markNeedsDoH(host)
            if let resp = DoHHTTPClient.shared.performRequest(url: url, method: "POST", headers: headers, body: bodyData, timeout: 15) {
                storeDoHCookies(from: resp)
                if (200...299).contains(resp.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] {
                    return json
                }
            }
        }
        if timedOut { throw ExtractionError("POST zaman aşımına uğradı.") }
        if let err = outErr { throw ExtractionError("Bağlantı hatası: \(err.localizedDescription)") }
        guard let http = outResp, (200...299).contains(http.statusCode), let data = outData,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExtractionError("Form yanıtı okunamadı.")
        }
        return json
    }

    private func rewritePlaylistSegments(_ text: String, proxy: LocalProxyServer, baseURL: String, forceProxy: Bool, sessionID: String) -> (String, Bool) {
        let usesFMP4 = text.contains("#EXT-X-MAP:")
        let route = usesFMP4 ? "seg.mp4" : "seg.ts"
        let lines = text.components(separatedBy: CharacterSet.newlines)
        var out: [String] = []

        for rawLine in lines {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-KEY:") {
                if let uri = firstRegexMatch("URI=\"([^\"]+)\"", in: line), let abs = absURL(uri, baseURL: baseURL) {
                    line = line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(proxy.proxySegmentURL(for: abs.absoluteString, route: "seg.key", sessionID: sessionID))\"")
                }
                out.append(line)
            } else if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = firstRegexMatch("URI=\"([^\"]+)\"", in: line), let abs = absURL(uri, baseURL: baseURL) {
                    line = line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(proxy.proxySegmentURL(for: abs.absoluteString, route: "seg.mp4", sessionID: sessionID))\"")
                }
                out.append(line)
            } else if !line.hasPrefix("#") {
                let isRel = !line.hasPrefix("http://") && !line.hasPrefix("https://")
                if let abs = absURL(line, baseURL: baseURL) {
                    out.append((forceProxy || isRel) ? proxy.proxySegmentURL(for: abs.absoluteString, route: route, sessionID: sessionID) : abs.absoluteString)
                } else {
                    out.append(line)
                }
            } else {
                out.append(line)
            }
        }
        return (out.joined(separator: "\n") + "\n", usesFMP4)
    }

    private func decryptDiziPlayerHTML(_ embedHTML: String) -> String {
        guard let fnName = firstRegexMatch(
            "var\\s+([A-Za-z0-9_$]+)\\s*=\\s*function\\s*\\(\\w+\\)\\s*\\{\\s*return\\s+atob\\(\\w+\\.split\\(['\"]{2}\\)\\.reverse\\(\\)\\.join\\(['\"]{2}\\)",
            in: embedHTML
        ) else { return embedHTML }
        let escapedFn = NSRegularExpression.escapedPattern(for: fnName)
        var decoded: [String] = []
        for match in allRegexMatches("\(escapedFn)\\(\\s*[\"']([^\"']*)[\"']\\s*\\)", in: embedHTML) {
            if let r = Range(match.range(at: 1), in: embedHTML) {
                let rev = String(String(embedHTML[r]).reversed())
                if let d = Data(base64Encoded: rev), let s = String(data: d, encoding: .utf8) { decoded.append(s) }
                else { decoded.append("") }
            }
        }
        guard decoded.count >= 2, decoded[0].hasPrefix("U2FsdGVkX1"),
              var plain = cryptojsAESDecrypt(b64Cipher: decoded[0], passphrase: decoded[1]) else { return embedHTML }
        if let arrBody = firstRegexMatch("=\\s*\\[((?:\\s*[\"'][^\"']*[\"']\\s*,?)+)\\]\\.join\\(['\"]{2}\\)", in: embedHTML) {
            var token = ""
            for pm in allRegexMatches("[\"']([^\"']*)[\"']", in: arrBody) {
                if let r = Range(pm.range(at: 1), in: arrBody) { token += String(arrBody[r]) }
            }
            let repl = decoded.count > 2 ? decoded[2] : ""
            if !token.isEmpty { plain = plain.replacingOccurrences(of: token, with: repl) }
        }
        return plain
    }

    private func unpackDeanEdwards(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "eval\\(function\\(p,a,c,k,e,[dr]\\)\\{.*?\\}\\('(.*?)',(\\d+),(\\d+),'(.*?)'\\.split\\('\\|'\\)",
            options: [.dotMatchesLineSeparators]
        ),
        let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
        let rP = Range(match.range(at: 1), in: html),
        let rA = Range(match.range(at: 2), in: html),
        let rC = Range(match.range(at: 3), in: html),
        let rK = Range(match.range(at: 4), in: html),
        let a = Int(html[rA]), let c = Int(html[rC]), a > 1 else { return html }

        let payload = String(html[rP])
        let k = String(html[rK]).components(separatedBy: "|")
        let chars = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        func baseN(_ num: Int) -> String {
            if num == 0 { return "0" }
            var n = num, out = ""
            while n > 0 { out.insert(chars[n % a], at: out.startIndex); n /= a }
            return out
        }
        var lookup: [String: String] = [:]
        for i in 0..<c {
            let key = baseN(i)
            lookup[key] = (i < k.count && !k[i].isEmpty) ? k[i] : key
        }
        guard let wordRegex = try? NSRegularExpression(pattern: "\\b\\w+\\b") else { return payload }
        let ns = payload as NSString
        let matches = wordRegex.matches(in: payload, range: NSRange(location: 0, length: ns.length))
        var result = "", lastLoc = 0
        for m in matches {
            if m.range.location > lastLoc { result += ns.substring(with: NSRange(location: lastLoc, length: m.range.location - lastLoc)) }
            let w = ns.substring(with: m.range)
            result += lookup[w] ?? w
            lastLoc = m.range.location + m.range.length
        }
        if lastLoc < ns.length { result += ns.substring(from: lastLoc) }
        return result
    }

    private func verifyFirstSegment(sessionID: String, proxy: LocalProxyServer) -> Bool {
        let vFile = proxy.rootDir.appendingPathComponent(sessionID, isDirectory: true).appendingPathComponent("video.m3u8")
        guard let text = try? String(contentsOf: vFile, encoding: .utf8) else { return true }
        let firstSeg = text.components(separatedBy: CharacterSet.newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
        guard let segStr = firstSeg, let segURL = URL(string: segStr) else { return true }
        for attempt in 0...1 {
            var req = URLRequest(url: segURL)
            req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            let task = session.dataTask(with: req) { _, resp, _ in
                if let http = resp as? HTTPURLResponse, (200...399).contains(http.statusCode) { ok = true }
                sem.signal()
            }
            task.resume()
            if sem.wait(timeout: .now() + 14) == .timedOut { task.cancel() }
            if ok { return true }
            if attempt == 0 { Thread.sleep(forTimeInterval: 0.25) }
        }
        return false
    }

    private func measureBundleBitrateKbps(sessionID: String, proxy: LocalProxyServer, declaredKbps: Int = 0) -> Int {
        let vFile = proxy.rootDir.appendingPathComponent(sessionID, isDirectory: true).appendingPathComponent("video.m3u8")
        guard let text = try? String(contentsOf: vFile, encoding: .utf8) else { return declaredKbps }
        let lines = text.components(separatedBy: CharacterSet.newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var segs: [(Double, String)] = []
        for i in 0..<lines.count {
            if lines[i].hasPrefix("#EXTINF:") && i + 1 < lines.count && !lines[i + 1].hasPrefix("#") {
                if let dStr = firstRegexMatch("#EXTINF:([\\d.]+)", in: lines[i]), let d = Double(dStr), d > 0 {
                    segs.append((d, lines[i + 1]))
                }
            }
        }
        guard !segs.isEmpty else { return declaredKbps }
        let (dur, segStr) = segs[min(10, segs.count / 4)]
        guard let segURL = URL(string: segStr) else { return declaredKbps }

        var req = URLRequest(url: segURL)
        req.httpMethod = "HEAD"
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var kbps = 0
        let headTask = session.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse,
               let clStr = http.value(forHTTPHeaderField: "Content-Length"),
               let cl = Double(clStr), cl > 0 {
                kbps = Int((cl * 8.0) / dur / 1000.0)
            }
            sem.signal()
        }
        headTask.resume()
        if sem.wait(timeout: .now() + 3.0) == .timedOut { headTask.cancel() }
        if kbps > 0 { return kbps }

        if declaredKbps > 0 && declaredKbps <= 25_000 {
            return declaredKbps
        }

        var getReq = URLRequest(url: segURL)
        getReq.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        getReq.setValue("bytes=0-262143", forHTTPHeaderField: "Range")
        let getSem = DispatchSemaphore(value: 0)
        let getTask = session.dataTask(with: getReq) { data, resp, _ in
            if let http = resp as? HTTPURLResponse,
               let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let totalStr = firstRegexMatch("/(\\d+)$", in: cr),
               let totalBytes = Double(totalStr), totalBytes > 0 {
                kbps = Int((totalBytes * 8.0) / dur / 1000.0)
            } else if let d = data, !d.isEmpty {
                kbps = Int((Double(d.count) * 8.0) / dur / 1000.0)
            }
            getSem.signal()
        }
        getTask.resume()
        if getSem.wait(timeout: .now() + 3.5) == .timedOut { getTask.cancel() }
        return kbps > 0 ? kbps : declaredKbps
    }

    func listStreamSources(urls: [String], proxy: LocalProxyServer) -> [ProbedSource] {
        _ = proxy.ensureRunning()
        let clean = urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return [] }

        func sourceName(_ u: String) -> String {
            let ul = u.lowercased()
            if ul.contains("hdfilmkedisi") { return "HDFilmKedisi" }
            if ul.contains("dizipalorjinal") { return "DiziPAL Orj" }
            if ul.contains("dizipal") { return "DiziPAL" }
            if ul.contains("ddizibox.") { return "DDiziBOX" }
            if ul.contains("dizibox.") { return "DiziBOX" }
            return "Dizi.life"
        }

        let grp = DispatchGroup()
        let lock = NSLock()
        var items: [ProbedSource] = []

        for u in clean {
            grp.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { grp.leave() }
                let sName = sourceName(u)
                let entry: ProbedSource
                do {
                    let res = try self.extractMovie(pageURLString: u, proxy: proxy)
                    let healthy = self.verifyFirstSegment(sessionID: res.sessionID, proxy: proxy)
                    let kbps = healthy ? self.measureBundleBitrateKbps(sessionID: res.sessionID, proxy: proxy, declaredKbps: res.declaredBitrateKbps) : 0
                    let parts = res.resolutionLabel.components(separatedBy: "×")
                    let w = parts.count == 2 ? (Int(parts[0]) ?? 0) : 0
                    let h = parts.count == 2 ? (Int(parts[1]) ?? 0) : 0
                    if !healthy {
                        try? FileManager.default.removeItem(at: proxy.rootDir.appendingPathComponent(res.sessionID, isDirectory: true))
                    }
                    entry = ProbedSource(
                        url: u,
                        source: res.sourceLabel.isEmpty ? sName : res.sourceLabel,
                        resolution: res.resolutionLabel,
                        width: w,
                        height: h,
                        bitrateKbps: kbps,
                        subtitles: res.subtitleCount,
                        healthy: healthy,
                        error: healthy ? "" : "Sunucu yanıt vermiyor",
                        streamResult: healthy ? res : nil
                    )
                } catch {
                    entry = ProbedSource(
                        url: u,
                        source: sName,
                        resolution: "-",
                        width: 0,
                        height: 0,
                        bitrateKbps: 0,
                        subtitles: 0,
                        healthy: false,
                        error: error.localizedDescription,
                        streamResult: nil
                    )
                }
                lock.lock(); items.append(entry); lock.unlock()
            }
        }
        _ = grp.wait(timeout: .now() + 22)

        lock.lock()
        var snapshot = items
        lock.unlock()

        let finishedURLs = Set(snapshot.map(\.url))
        for u in clean where !finishedURLs.contains(u) {
            snapshot.append(ProbedSource(
                url: u,
                source: sourceName(u),
                resolution: "-",
                width: 0,
                height: 0,
                bitrateKbps: 0,
                subtitles: 0,
                healthy: false,
                error: "Kaynak yanıt süresi aşıldı",
                streamResult: nil
            ))
        }

        func score(_ r: ProbedSource) -> Double {
            guard r.healthy else { return 0 }
            let pixels = max(1.0, Double(r.width * r.height))
            let kbps = Double(r.bitrateKbps)
            if kbps <= 0 { return pixels / 1000.0 }
            let bpp = min(1.0, kbps / max(1.0, pixels * 0.0012))
            return kbps * (1.0 + 0.35 * min(pixels / (1920.0 * 1080.0), 1.0) * bpp)
        }

        return snapshot.sorted { a, b in
            if a.healthy != b.healthy { return a.healthy }
            let sa = score(a), sb = score(b)
            if sa != sb { return sa > sb }
            return (a.width * a.height) > (b.width * b.height)
        }
    }

    func extractMovie(pageURLString: String, proxy: LocalProxyServer) throws -> MovieStreamResult {
        guard proxy.ensureRunning() else {
            throw ExtractionError("Yerel akış sunucusu başlatılamadı.")
        }
        guard let parsed = URL(string: pageURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parsed.host?.lowercased() else {
            throw ExtractionError("Geçersiz sayfa adresi.")
        }

        if firstRegexMatch("(?:^|\\.)dizi\\d*\\.life$", in: host, group: 0) != nil {
            return try extractDiziLife(pageURL: parsed, proxy: proxy)
        }
        if host.contains("ddizibox.") { return try extractDDiziBOX(pageURL: parsed, proxy: proxy) }
        if host.contains("dizibox.") { return try extractDiziBOX(pageURL: parsed, proxy: proxy) }
        if host.contains("dizipalorjinal") { return try extractDizipalOrjinal(pageURL: parsed, proxy: proxy) }
        if host.contains("dizipal") { return try extractDizipal(pageURL: parsed, proxy: proxy) }
        guard host.contains("hdfilmkedisi") else {
            throw ExtractionError("Desteklenmeyen kaynak.")
        }

        let parts = parsed.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2 && parts[0] == "film" else { throw ExtractionError("Geçersiz film adresi.") }
        let slug = parts[1]
        let cleanURLString = "\(hfkBaseURL)/film/\(slug)"
        guard let cleanURL = URL(string: cleanURLString) else { throw ExtractionError("Geçersiz film adresi.") }

        let (pageData, _) = try syncGet(url: cleanURL, referer: hfkHomeURL)
        let pageHTML = String(data: pageData, encoding: .utf8) ?? ""

        var title = slug.replacingOccurrences(of: "-", with: " ").capitalized
        if let rawTitle = firstRegexMatch("<title[^>]*>(.*?)</title>", in: pageHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            var cleaned = htmlUnescapeBasic(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = cleaned.range(of: "| HD Film Kedisi", options: .caseInsensitive) {
                cleaned = String(cleaned[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            cleaned = cleaned.replacingOccurrences(of: " Türkçe İzle", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty { title = cleaned }
        }

        let normPage = unescapeRSC(pageHTML)
        var movieID: String?
        for pat in [
            "\"id\"\\s*:\\s*(\\d+)\\s*,\\s*\"slug\"\\s*:\\s*\"\(NSRegularExpression.escapedPattern(for: slug))\"",
            "\"movieId\"\\s*:\\s*(\\d+)",
            "/api/movies/(\\d+)/progress",
            "\"id\"\\s*:\\s*(\\d+)\\s*,\\s*\"tmdbId\"\\s*:"
        ] {
            if let m = firstRegexMatch(pat, in: normPage) { movieID = m; break }
        }
        guard let validMovieID = movieID else { throw ExtractionError("Film kimliği bulunamadı.") }

        guard let sourcesJSON = firstRegexMatch("\"sources\"\\s*:\\s*(\\[(?:\\{.*?\\}(?:,\\s*\\{.*?\\})*)?\\])", in: normPage),
              let sourcesData = sourcesJSON.data(using: .utf8),
              var sources = try? JSONSerialization.jsonObject(with: sourcesData) as? [[String: Any]],
              !sources.isEmpty else {
            throw ExtractionError("Oynatılabilir kaynak bulunamadı.")
        }

        sources.sort { a, b in
            let la = "\((a["label"] as? String) ?? "") \((a["provider"] as? String) ?? "")".lowercased()
            let lb = "\((b["label"] as? String) ?? "") \((b["provider"] as? String) ?? "")".lowercased()
            return (la.contains("yedek") ? 1 : 0) < (lb.contains("yedek") ? 1 : 0)
        }
        guard let sourceID = sources[0]["id"] as? String,
              let playURL = URL(string: "\(hfkBaseURL)/api/movies/\(validMovieID)/play") else {
            throw ExtractionError("Kaynak ID bulunamadı.")
        }

        let playResp = try syncPostJSON(url: playURL, payload: ["sourceId": sourceID], referer: cleanURLString)
        guard (playResp["ok"] as? Bool) == true, let embedRel = playResp["src"] as? String,
              let embedURL = absURL(embedRel) else {
            throw ExtractionError((playResp["error"] as? String) ?? "Yayın başlatılamadı.")
        }

        let (embedData, _) = try syncGet(url: embedURL, referer: cleanURLString)
        let embedHTML = String(data: embedData, encoding: .utf8) ?? ""
        let normEmbed = unescapeRSC(embedHTML)
        let hfkCookie = cookieHeaderForHDFilmKedisi()

        let masterRel = firstRegexMatch("\"masterUrl\"\\s*:\\s*\"(/api/stream/[A-Za-z0-9_-]+)\"", in: normEmbed)
        var textTracks: [[String: Any]] = []
        var seenTracks = Set<String>()

        if let tracksJSON = firstRegexMatch("\"textTracks\"\\s*:\\s*(\\[.*?\\])", in: normEmbed),
           let tData = tracksJSON.data(using: .utf8),
           let parsedTracks = try? JSONSerialization.jsonObject(with: tData) as? [[String: Any]] {
            for tr in parsedTracks {
                let rel = (tr["file"] as? String) ?? (tr["src"] as? String) ?? ""
                if (rel.hasPrefix("/api/stream/") || rel.hasPrefix("/api/subtitle")) && !seenTracks.contains(rel) {
                    seenTracks.insert(rel)
                    textTracks.append([
                        "url": rel,
                        "label": (tr["label"] as? String) ?? "Altyazı",
                        "lang": (tr["language"] as? String) ?? (tr["srclang"] as? String) ?? "",
                        "default": (tr["default"] as? Bool) ?? false
                    ])
                }
            }
        }

        for match in allRegexMatches("<track\\b[^>]*>", in: embedHTML, options: [.caseInsensitive]) {
            guard let range = Range(match.range, in: embedHTML) else { continue }
            let tag = String(embedHTML[range])
            guard let rawSrc = firstRegexMatch("src=\"(/api/(?:stream/|subtitle)[^\"]*)\"", in: tag) else { continue }
            let src = htmlUnescapeBasic(rawSrc)
            guard !seenTracks.contains(src) else { continue }
            seenTracks.insert(src)
            let label = htmlUnescapeBasic(firstRegexMatch("label=\"([^\"]*)\"", in: tag) ?? "Altyazı")
            let lang = firstRegexMatch("srcLang=\"([^\"]*)\"", in: tag, options: [.caseInsensitive]) ?? ""
            textTracks.append(["url": src, "label": label, "lang": lang, "default": tag.lowercased().contains("default")])
        }

        var masterText: String?
        if let mr = masterRel, let mURL = absURL(mr) {
            let (mData, mCT) = try syncGet(url: mURL, referer: embedURL.absoluteString)
            let txt = String(data: mData, encoding: .utf8) ?? ""
            if mCT.lowercased().contains("mpegurl") || txt.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                masterText = txt
            }
        }
        if masterText == nil {
            var allStreams = Set<String>()
            for m in allRegexMatches("/api/stream/[A-Za-z0-9_-]+", in: embedHTML) {
                if let r = Range(m.range, in: embedHTML) { allStreams.insert(String(embedHTML[r])) }
            }
            for s in allStreams.sorted() where !seenTracks.contains(s) {
                guard let sURL = absURL(s), let (data, ct) = try? syncGet(url: sURL, referer: embedURL.absoluteString) else { continue }
                let txt = String(data: data, encoding: .utf8) ?? ""
                let trimmed = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if ct.lowercased().contains("mpegurl") || trimmed.hasPrefix("#EXTM3U") {
                    masterText = txt
                    break
                }
                if (ct.lowercased().contains("vtt") || trimmed.uppercased().hasPrefix("WEBVTT")) && !seenTracks.contains(s) {
                    textTracks.append(["url": s, "label": "Altyazı \(textTracks.count + 1)", "lang": "", "default": false])
                    seenTracks.insert(s)
                }
            }
        }
        guard let validMaster = masterText else { throw ExtractionError("HDFilmKedisi HLS (.m3u8) listesi bulunamadı.") }

        return try buildHLSBundle(
            validMaster: validMaster, masterBaseURL: hfkBaseURL, embedReferer: embedURL.absoluteString,
            cookieHeader: hfkCookie,
            slug: slug, title: title, sourceLabel: "HDFilmKedisi",
            initialTracks: textTracks, pageURLString: cleanURLString, proxy: proxy, forceProxy: true
        )
    }

    private func resolveDizipalStream(pageURL: URL, pageHTML: String) -> (URL?, String) {
        let pageStr = pageURL.absoluteString
        let origin = "\(pageURL.scheme ?? "https")://\(pageURL.host ?? "dizipal2168.com")/"
        var embedCandidates: [URL] = []

        if let cfg = firstRegexMatch("data-cfg=[\"']([^\"']+)[\"']", in: pageHTML),
           let cfgURL = URL(string: "\(origin)ajax-player-config") {
            let extra = ["Origin": String(origin.dropLast())]
            if let resp = try? syncPostForm(url: cfgURL, params: ["cfg": htmlUnescapeBasic(cfg)], referer: pageStr, extraHeaders: extra),
               let cfgObj = resp["config"] as? [String: Any],
               let vRaw = (cfgObj["v"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !vRaw.isEmpty {
                let tVal = ((cfgObj["t"] as? String) ?? "").lowercased()
                if tVal == "m3u8" || tVal == "mp4" || vRaw.lowercased().contains(".m3u8") {
                    return (absURL(vRaw, baseURL: pageStr), pageStr)
                }
                let iframeSrc = firstRegexMatch("<iframe[^>]+src=[\"']([^\"']+)[\"']", in: vRaw, options: [.caseInsensitive]) ?? vRaw
                if let eu = absURL(iframeSrc, baseURL: pageStr) { embedCandidates.append(eu) }
            }
        }

        for m in allRegexMatches("<iframe[^>]+(?:data-src|src)=[\"']([^\"']+)[\"']", in: pageHTML, options: [.caseInsensitive]) {
            if let r = Range(m.range(at: 1), in: pageHTML) {
                let raw = htmlUnescapeBasic(String(pageHTML[r]))
                let low = raw.lowercased()
                if low.contains("googletagmanager") || low.contains("google") || low.contains("facebook") || low.contains("ads") { continue }
                if let u = absURL(raw, baseURL: pageStr), !embedCandidates.contains(u) { embedCandidates.append(u) }
            }
        }

        for playerURL in embedCandidates {
            if playerURL.absoluteString.lowercased().contains(".m3u8") { return (playerURL, pageStr) }
            guard let (eb, _) = try? syncGet(url: playerURL, referer: origin, retries: 1),
                  let eHTML = String(data: eb, encoding: .utf8) else { continue }
            let unpacked = unpackDeanEdwards(eHTML)
            for srcText in [unpacked, eHTML] {
                if let vidHash = firstRegexMatch("FirePlayer\\(\\s*[\"']([a-f0-9]+)[\"']", in: srcText, options: [.caseInsensitive]),
                   let epHost = playerURL.host {
                    let epOrigin = "\(playerURL.scheme ?? "https")://\(epHost)"
                    if let fpURL = URL(string: "\(epOrigin)/player/index.php?data=\(vidHash)&do=getVideo"),
                       let fpResp = try? syncPostForm(url: fpURL, params: ["hash": vidHash, "r": origin], referer: playerURL.absoluteString, extraHeaders: ["Origin": epOrigin]),
                       let link = ((fpResp["securedLink"] as? String) ?? (fpResp["videoSource"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !link.isEmpty, let u = absURL(link, baseURL: playerURL.absoluteString) {
                        return (u, playerURL.absoluteString)
                    }
                }
                if let m = firstRegexMatch("(?:file|src)\\s*:\\s*[\"']([^\"']+\\.m3u8[^\"']*)[\"']", in: srcText)
                    ?? firstRegexMatch("https?://[^\\s\"'<>]+\\.m3u8[^\\s\"'<>]*", in: srcText, group: 0),
                   let u = absURL(htmlUnescapeBasic(m), baseURL: playerURL.absoluteString) {
                    return (u, playerURL.absoluteString)
                }
            }
        }
        if let direct = firstRegexMatch("(?:file|src)\\s*:\\s*[\"']([^\"']+\\.m3u8[^\"']*)[\"']", in: pageHTML)
            ?? firstRegexMatch("https?://[^\\s\"'<>]+\\.m3u8[^\\s\"'<>]*", in: pageHTML, group: 0) {
            return (absURL(htmlUnescapeBasic(direct), baseURL: pageStr), pageStr)
        }
        return (nil, pageStr)
    }

    private func resolveDizipalOrjinalStream(pageURL: URL, pageHTML: String) -> (URL?, String, [[String: Any]]) {
        let pageStr = pageURL.absoluteString
        let curHost = pageURL.host?.lowercased() ?? "dizipalorjinal34.com"
        var bestNum = Int(firstRegexMatch("dizipalorjinal(\\d+)\\.com", in: curHost) ?? "") ?? 34
        for m in allRegexMatches("https?://dizipalorjinal(\\d+)\\.com", in: pageHTML, options: [.caseInsensitive]) {
            if let r = Range(m.range(at: 1), in: pageHTML), let n = Int(pageHTML[r]), n > bestNum { bestNum = n }
        }
        let origin = "https://dizipalorjinal\(bestNum).com/"
        var embedURL: URL?
        if let rawIf = firstRegexMatch("<iframe[^>]+src=[\"']([^\"']+)[\"']", in: pageHTML, options: [.caseInsensitive]) {
            embedURL = absURL(htmlUnescapeBasic(rawIf), baseURL: pageStr)
        }
        if embedURL == nil {
            let unesc = pageHTML.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\/", with: "/")
            if let rawEu = firstRegexMatch("\"embed_?url\"\\s*:\\s*\"(https?://[^\"]+)\"", in: unesc, options: [.caseInsensitive]) {
                embedURL = URL(string: rawEu)
            }
        }
        guard let validEmbed = embedURL else { return (nil, pageStr, []) }

        if let comps = URLComponents(url: validEmbed, resolvingAgainstBaseURL: false),
           let vid = comps.queryItems?.first(where: { $0.name == "video" })?.value, !vid.isEmpty,
           let epHost = validEmbed.host {
            let epOrigin = "\(validEmbed.scheme ?? "https")://\(epHost)"
            var subs: [[String: Any]] = []
            if let metaURL = URL(string: "\(epOrigin)/api/videos/\(vid)"),
               let (mb, _) = try? syncGet(url: metaURL, referer: validEmbed.absoluteString, retries: 1),
               let mj = try? JSONSerialization.jsonObject(with: mb) as? [String: Any],
               let arr = mj["subtitles"] as? [[String: Any]] {
                for st in arr {
                    if let su = st["url"] as? String, !su.isEmpty {
                        subs.append(["label": (st["lang"] as? String) ?? "Altyazı", "url": su])
                    }
                }
            }
            let encRef = origin.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? origin
            if let tokURL = URL(string: "\(epOrigin)/api/videos/\(vid)/token?embed_referrer=\(encRef)"),
               let (tb, _) = try? syncGet(url: tokURL, referer: validEmbed.absoluteString, retries: 1),
               let tj = try? JSONSerialization.jsonObject(with: tb) as? [String: Any],
               let pl = tj["playlist_url"] as? String, !pl.isEmpty,
               let plURL = absURL(pl, baseURL: validEmbed.absoluteString) {
                return (plURL, validEmbed.absoluteString, subs)
            }
        }
        if let (eb, _) = try? syncGet(url: validEmbed, referer: origin, retries: 1),
           let rawEH = String(data: eb, encoding: .utf8) {
            let eh = rawEH.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u0026", with: "&")
            if let m = firstRegexMatch("(?:file|src)\\s*:\\s*[\"']([^\"']+\\.m3u8[^\"']*)[\"']", in: eh)
                ?? firstRegexMatch("https?://[^\\s\"'<>]+\\.m3u8[^\\s\"'<>]*", in: eh, group: 0),
               let u = absURL(htmlUnescapeBasic(m), baseURL: validEmbed.absoluteString) {
                return (u, validEmbed.absoluteString, [])
            }
        }
        return (nil, validEmbed.absoluteString, [])
    }

    private func extractDizipalOrjinal(pageURL: URL, proxy: LocalProxyServer) throws -> MovieStreamResult {
        let origin = "\(pageURL.scheme ?? "https")://\(pageURL.host ?? "dizipalorjinal34.com")/"
        let (pageData, _) = try syncGet(url: pageURL, referer: origin)
        let pageHTML = String(data: pageData, encoding: .utf8) ?? ""
        let (masterURL, embedRef, subs) = resolveDizipalOrjinalStream(pageURL: pageURL, pageHTML: pageHTML)
        guard let validMasterURL = masterURL else { throw ExtractionError("DiziPAL Orj akışı bulunamadı.") }

        var title = "DiziPAL Orj"
        if let rawTitle = firstRegexMatch("<title[^>]*>(.*?)</title>", in: pageHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            var t = htmlUnescapeBasic(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = t.range(of: "| Dizipal", options: .caseInsensitive) { t = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
            if !t.isEmpty { title = t }
        }
        let (mData, _) = try syncGet(url: validMasterURL, referer: embedRef)
        let masterText = String(data: mData, encoding: .utf8) ?? ""
        guard masterText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
            throw ExtractionError("DiziPAL Orj HLS listesi okunamadı.")
        }
        return try buildHLSBundle(
            validMaster: masterText, masterBaseURL: validMasterURL.absoluteString, embedReferer: embedRef,
            cookieHeader: "",
            slug: pageURL.pathComponents.last ?? "dizipalorj", title: title, sourceLabel: "DiziPAL Orj",
            initialTracks: subs, pageURLString: pageURL.absoluteString, proxy: proxy, forceProxy: true
        )
    }

    private func extractDizipal(pageURL: URL, proxy: LocalProxyServer) throws -> MovieStreamResult {
        let origin = "\(pageURL.scheme ?? "https")://\(pageURL.host ?? "dizipal2169.com")/"
        let dpHeaders = [
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8",
            "Sec-Fetch-Dest": "document",
            "Sec-Fetch-Mode": "navigate",
            "Sec-Fetch-Site": "same-origin"
        ]
        let (pageData, _) = try syncGet(url: pageURL, referer: origin, extraHeaders: dpHeaders)
        let pageHTML = String(data: pageData, encoding: .utf8) ?? ""
        if pageHTML.contains("Doğrulama · DiziPAL") || pageHTML.contains("/_bcs?t=") || pageHTML.contains("İnsan olduğunuzu doğruluyoruz") {
            throw ExtractionError("DiziPAL doğrulama gerektiriyor.")
        }
        let (masterURL, embedRef) = resolveDizipalStream(pageURL: pageURL, pageHTML: pageHTML)
        guard let validMasterURL = masterURL else { throw ExtractionError("DiziPAL akışı bulunamadı.") }

        var title = "DiziPAL"
        if let rawTitle = firstRegexMatch("<title[^>]*>(.*?)</title>", in: pageHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            var t = htmlUnescapeBasic(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = t.range(of: "| DiziPAL", options: .caseInsensitive) { t = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
            if !t.isEmpty { title = t }
        }
        let (mData, _) = try syncGet(url: validMasterURL, referer: embedRef)
        let masterText = String(data: mData, encoding: .utf8) ?? ""
        guard masterText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
            throw ExtractionError("DiziPAL HLS listesi okunamadı.")
        }
        return try buildHLSBundle(
            validMaster: masterText, masterBaseURL: validMasterURL.absoluteString, embedReferer: embedRef,
            cookieHeader: "",
            slug: pageURL.pathComponents.last ?? "dizipal", title: title, sourceLabel: "DiziPAL",
            initialTracks: [], pageURLString: pageURL.absoluteString, proxy: proxy, forceProxy: true
        )
    }

    private func extractDiziLife(pageURL: URL, proxy: LocalProxyServer) throws -> MovieStreamResult {
        let pageStr = pageURL.absoluteString
        let (pageData, _) = try syncGet(url: pageURL, referer: pageStr)
        let pageHTML = String(data: pageData, encoding: .utf8) ?? ""
        let iframes = allRegexMatches("<iframe[^>]+src=[\"']([^\"']+)[\"']", in: pageHTML, options: [.caseInsensitive]).compactMap { m -> String? in
            guard let r = Range(m.range(at: 1), in: pageHTML) else { return nil }
            return htmlUnescapeBasic(String(pageHTML[r]))
        }
        guard let rawPlayer = iframes.first(where: { $0.contains("/player/") }) ?? iframes.first,
              let playerURL = absURL(rawPlayer, baseURL: pageStr) else {
            throw ExtractionError("Dizi.life oynatıcısı bulunamadı.")
        }
        let (eData, _) = try syncGet(url: playerURL, referer: pageStr)
        let plainHTML = decryptDiziPlayerHTML(String(data: eData, encoding: .utf8) ?? "")
        guard let rawFile = firstRegexMatch("file\\s*:\\s*[\"']([^\"']+\\.m3u8[^\"']*)[\"']", in: plainHTML)
            ?? firstRegexMatch("https?://[^\\s\"'<>]+\\.m3u8[^\\s\"'<>]*", in: plainHTML, group: 0),
              let masterURL = absURL(htmlUnescapeBasic(rawFile), baseURL: playerURL.absoluteString) else {
            throw ExtractionError("Dizi.life akış adresi bulunamadı.")
        }
        var title = "Dizi.life"
        if let rawTitle = firstRegexMatch("<title[^>]*>(.*?)</title>", in: pageHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let t = htmlUnescapeBasic(rawTitle).replacingOccurrences(of: " İzle", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { title = t }
        }
        let (mData, _) = try syncGet(url: masterURL, referer: playerURL.absoluteString)
        let masterText = String(data: mData, encoding: .utf8) ?? ""
        guard masterText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
            throw ExtractionError("Dizi.life HLS listesi okunamadı.")
        }
        return try buildHLSBundle(
            validMaster: masterText, masterBaseURL: masterURL.absoluteString, embedReferer: playerURL.absoluteString,
            cookieHeader: "",
            slug: pageURL.pathComponents.last ?? "dizilife", title: title, sourceLabel: "Dizi.life",
            initialTracks: [], pageURLString: pageStr, proxy: proxy, forceProxy: true
        )
    }

    private func extractDiziBOX(pageURL: URL, proxy: LocalProxyServer) throws -> MovieStreamResult {
        let pageStr = pageURL.absoluteString
        let (pageData, _) = try syncGet(url: pageURL, referer: pageStr)
        let pageHTML = String(data: pageData, encoding: .utf8) ?? ""
        let iframes = allRegexMatches("<iframe[^>]+src=[\"']([^\"']+)[\"']", in: pageHTML, options: [.caseInsensitive]).compactMap { m -> String? in
            guard let r = Range(m.range(at: 1), in: pageHTML) else { return nil }
            return htmlUnescapeBasic(String(pageHTML[r]))
        }
        guard let rawKing = iframes.first(where: { $0.contains("king.php") || $0.contains("molystream") || $0.contains("/player/") }),
              let kingURL = absURL(rawKing, baseURL: pageStr) else {
            throw ExtractionError("DiziBOX oynatıcısı bulunamadı.")
        }
        var embedURL = kingURL
        if !kingURL.absoluteString.contains("molystream") {
            let (kData, _) = try syncGet(url: kingURL, referer: pageStr)
            let kHTML = String(data: kData, encoding: .utf8) ?? ""
            let kIframes = allRegexMatches("<iframe[^>]+src=[\"']([^\"']+)[\"']", in: kHTML, options: [.caseInsensitive]).compactMap { m -> String? in
                guard let r = Range(m.range(at: 1), in: kHTML) else { return nil }
                return htmlUnescapeBasic(String(kHTML[r]))
            }
            guard let rawMoly = kIframes.first(where: { $0.contains("molystream") || $0.contains("embed") }) ?? kIframes.first,
                  let resolved = absURL(rawMoly, baseURL: kingURL.absoluteString) else {
                throw ExtractionError("DiziBOX kaynağı bulunamadı.")
            }
            embedURL = resolved
        }
        let (eData, _) = try syncGet(url: embedURL, referer: kingURL.absoluteString)
        let eHTML = String(data: eData, encoding: .utf8) ?? ""
        var plainHTML = eHTML
        if let m = allRegexMatches("CryptoJS\\.AES\\.decrypt\\(\\s*\"([^\"]+)\"\\s*,\\s*\"([^\"]+)\"\\s*\\)", in: eHTML).first,
           let r1 = Range(m.range(at: 1), in: eHTML), let r2 = Range(m.range(at: 2), in: eHTML),
           let dec = cryptojsAESDecrypt(b64Cipher: String(eHTML[r1]), passphrase: String(eHTML[r2])) {
            plainHTML = dec
        }
        guard let rawFile = firstRegexMatch("file\\s*:\\s*['\"]([^'\"]+(?:\\.m3u8|/embed/sheila/[^'\"]+))['\"]", in: plainHTML),
              let masterURL = absURL(htmlUnescapeBasic(rawFile), baseURL: embedURL.absoluteString) else {
            throw ExtractionError("DiziBOX akış adresi bulunamadı.")
        }
        var textTracks: [[String: Any]] = []
        if let trJSON = firstRegexMatch("\"tracks\"\\s*:\\s*(\\[[^\\]]*\\])", in: plainHTML, options: [.dotMatchesLineSeparators]),
           let trData = trJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: trData) as? [[String: Any]] {
            for tr in parsed {
                if let f = tr["file"] as? String, !f.isEmpty {
                    textTracks.append([
                        "url": absURL(f, baseURL: embedURL.absoluteString)?.absoluteString ?? f,
                        "label": (tr["label"] as? String) ?? "Altyazı",
                        "lang": (tr["language"] as? String) ?? "",
                        "default": (tr["default"] as? Bool) ?? false
                    ])
                }
            }
        }
        var title = "DiziBOX"
        if let rawTitle = firstRegexMatch("<title[^>]*>(.*?)</title>", in: pageHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            var t = htmlUnescapeBasic(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = t.range(of: "DiziBOX", options: .caseInsensitive) { t = String(t[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " |-–")) }
            t = t.replacingOccurrences(of: " izle", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { title = t }
        }
        let (mData, _) = try syncGet(url: masterURL, referer: embedURL.absoluteString)
        let masterText = String(data: mData, encoding: .utf8) ?? ""
        guard masterText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
            throw ExtractionError("DiziBOX HLS listesi okunamadı.")
        }
        return try buildHLSBundle(
            validMaster: masterText, masterBaseURL: masterURL.absoluteString, embedReferer: embedURL.absoluteString,
            cookieHeader: "",
            slug: pageURL.pathComponents.last ?? "dizibox", title: title, sourceLabel: "DiziBOX",
            initialTracks: textTracks, pageURLString: pageStr, proxy: proxy, forceProxy: true
        )
    }

    private func extractDDiziBOX(pageURL: URL, proxy: LocalProxyServer) throws -> MovieStreamResult {
        let pageStr = pageURL.absoluteString
        let origin = "\(pageURL.scheme ?? "https")://\(pageURL.host ?? "ddizibox.live")/"
        let (pageData, _) = try syncGet(url: pageURL, referer: origin)
        let pageHTML = String(data: pageData, encoding: .utf8) ?? ""
        guard let pvSlug = firstRegexMatch("data-pv=[\"']([^\"']+)[\"']", in: pageHTML) else {
            throw ExtractionError("DDiziBOX bölüm verisi bulunamadı.")
        }
        let pBase = firstRegexMatch("<script[^>]+src=[\"'](https?://[^\"']+?)/(?:assets/js/core|e/c)\\.js", in: pageHTML, options: [.caseInsensitive]) ?? "https://pilavyerplay.top"
        let encSlug = pvSlug.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pvSlug
        guard let playerURL = URL(string: "\(pBase)/assets/js/s.php?s=\(encSlug)") else {
            throw ExtractionError("DDiziBOX oynatıcı adresi geçersiz.")
        }
        let (pData, _) = try syncGet(url: playerURL, referer: origin)
        let pHTML = String(data: pData, encoding: .utf8) ?? ""
        guard let rawStream = firstRegexMatch("\"stream\"\\s*:\\s*\"([^\"]+)\"", in: pHTML) else {
            throw ExtractionError("DDiziBOX akış adresi bulunamadı.")
        }
        let streamStr = rawStream.replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "\\/", with: "/")
        guard let streamURL = URL(string: streamStr) else { throw ExtractionError("DDiziBOX akış URL geçersiz.") }

        var textTracks: [[String: Any]] = []
        if let subsJSON = firstRegexMatch("\"subs\"\\s*:\\s*(\\[[^\\]]*\\])", in: pHTML, options: [.dotMatchesLineSeparators]),
           let sData = subsJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: sData) as? [[String: Any]] {
            for tr in parsed {
                if let src = tr["src"] as? String, !src.isEmpty {
                    textTracks.append([
                        "url": src,
                        "label": (tr["label"] as? String) ?? "Altyazı",
                        "lang": (tr["lang"] as? String) ?? "",
                        "default": (tr["default"] as? Bool) ?? false
                    ])
                }
            }
        }
        var title = "DDiziBOX"
        if let rawTitle = firstRegexMatch("<title[^>]*>(.*?)</title>", in: pageHTML, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            var t = htmlUnescapeBasic(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = t.range(of: "DiziBox", options: .caseInsensitive) { t = String(t[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " |-–")) }
            t = t.replacingOccurrences(of: " izle", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { title = t }
        }
        let (mData, _) = try syncGet(url: streamURL, referer: playerURL.absoluteString)
        let masterText = String(data: mData, encoding: .utf8) ?? ""
        guard masterText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
            throw ExtractionError("DDiziBOX HLS listesi okunamadı.")
        }
        let slug = pageURL.pathComponents.filter { $0 != "/" }.joined(separator: "_")
        return try buildHLSBundle(
            validMaster: masterText, masterBaseURL: streamURL.absoluteString, embedReferer: playerURL.absoluteString,
            cookieHeader: "",
            slug: slug.isEmpty ? "ddizibox" : slug, title: title, sourceLabel: "DDiziBOX",
            initialTracks: textTracks, pageURLString: pageStr, proxy: proxy, forceProxy: true
        )
    }

    func buildHLSBundle(
        validMaster: String,
        masterBaseURL: String,
        embedReferer: String,
        cookieHeader: String,
        slug: String,
        title: String,
        sourceLabel: String,
        initialTracks: [[String: Any]],
        pageURLString: String,
        proxy: LocalProxyServer,
        forceProxy: Bool
    ) throws -> MovieStreamResult {
        guard proxy.ensureRunning() else {
            throw ExtractionError("Yerel akış sunucusu başlatılamadı.")
        }
        let sessionID = "\(slugifyTurkish(slug))_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6))"
        proxy.setUpstreamAuth(sessionID: sessionID, cookieHeader: cookieHeader, referer: embedReferer)
        let sessionDir = proxy.rootDir.appendingPathComponent(sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        let lines = validMaster.components(separatedBy: CharacterSet.newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var audioLines: [String] = []
        var textTracks = initialTracks
        var seenSubURLs = Set(textTracks.compactMap { $0["url"] as? String })
        var usesFMP4 = false
        struct Variant { let inf: String; let uri: String; let width: Int; let height: Int }
        var variants: [Variant] = []

        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") {
                if let uri = firstRegexMatch("URI=\"([^\"]+)\"", in: line), let aURL = absURL(uri, baseURL: masterBaseURL) {
                    let (aData, _) = try syncGet(url: aURL, referer: embedReferer)
                    let (rewrittenAudio, aFMP4) = rewritePlaylistSegments(String(data: aData, encoding: .utf8) ?? "", proxy: proxy, baseURL: aURL.absoluteString, forceProxy: forceProxy, sessionID: sessionID)
                    usesFMP4 = usesFMP4 || aFMP4
                    let localName = "audio_\(audioLines.count).m3u8"
                    try rewrittenAudio.write(to: sessionDir.appendingPathComponent(localName), atomically: true, encoding: .utf8)
                    audioLines.append(line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(localName)\""))
                }
            } else if line.hasPrefix("#EXT-X-MEDIA:TYPE=SUBTITLES") {
                if let uri = firstRegexMatch("URI=\"([^\"]+)\"", in: line),
                   let subAbs = absURL(uri, baseURL: masterBaseURL)?.absoluteString, !seenSubURLs.contains(subAbs) {
                    seenSubURLs.insert(subAbs)
                    textTracks.append([
                        "url": subAbs,
                        "label": firstRegexMatch("NAME=\"([^\"]+)\"", in: line) ?? "Altyazı \(textTracks.count + 1)",
                        "lang": firstRegexMatch("LANGUAGE=\"([^\"]+)\"", in: line) ?? "",
                        "default": line.uppercased().contains("DEFAULT=YES")
                    ])
                }
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") && i + 1 < lines.count {
                let nextURI = lines[i + 1]
                if !nextURI.isEmpty && !nextURI.hasPrefix("#") {
                    var w = 0, h = 0
                    if let resMatch = allRegexMatches("RESOLUTION=(\\d+)x(\\d+)", in: line).first,
                       let wr = Range(resMatch.range(at: 1), in: line), let hr = Range(resMatch.range(at: 2), in: line) {
                        w = Int(line[wr]) ?? 0; h = Int(line[hr]) ?? 0
                    }
                    variants.append(Variant(inf: line, uri: nextURI, width: w, height: h))
                    i += 1
                }
            }
            i += 1
        }

        var streamInf = "#EXT-X-STREAM-INF:BANDWIDTH=6000000"
        var bestW = 0, bestH = 0
        var declaredKbps = 0
        let finalVideoPlaylist: String

        if variants.isEmpty {
            guard validMaster.contains("#EXTINF:") else { throw ExtractionError("Video kalitesi bulunamadı.") }
            let (rewrittenVideo, vFMP4) = rewritePlaylistSegments(validMaster, proxy: proxy, baseURL: masterBaseURL, forceProxy: forceProxy, sessionID: sessionID)
            usesFMP4 = usesFMP4 || vFMP4
            finalVideoPlaylist = rewrittenVideo
            try rewrittenVideo.write(to: sessionDir.appendingPathComponent("video.m3u8"), atomically: true, encoding: .utf8)
        } else {
            let allowed = variants.filter { ($0.width == 0 && $0.height == 0) || ($0.width <= kMaxWidth && $0.height <= kMaxHeight) }
            let pool = allowed.isEmpty ? variants : allowed
            let best = pool.sorted { ($0.width * $0.height, $0.height) > ($1.width * $1.height, $1.height) }[0]
            bestW = best.width; bestH = best.height
            if let avgStr = firstRegexMatch("AVERAGE-BANDWIDTH=(\\d+)", in: best.inf), let avgBps = Int(avgStr), avgBps > 0, avgBps <= 25_000_000 {
                declaredKbps = avgBps / 1000
            } else if let bwStr = firstRegexMatch("(?:^|,)BANDWIDTH=(\\d+)", in: best.inf), let bwBps = Int(bwStr), bwBps > 0, bwBps <= 25_000_000 {
                declaredKbps = bwBps / 1000
            }
            guard let bestVideoURL = absURL(best.uri, baseURL: masterBaseURL) else { throw ExtractionError("Video akış adresi geçersiz.") }
            let (vData, _) = try syncGet(url: bestVideoURL, referer: embedReferer)
            let (rewrittenVideo, vFMP4) = rewritePlaylistSegments(String(data: vData, encoding: .utf8) ?? "", proxy: proxy, baseURL: bestVideoURL.absoluteString, forceProxy: forceProxy, sessionID: sessionID)
            usesFMP4 = usesFMP4 || vFMP4
            finalVideoPlaylist = rewrittenVideo
            try rewrittenVideo.write(to: sessionDir.appendingPathComponent("video.m3u8"), atomically: true, encoding: .utf8)
            streamInf = best.inf
            if let bwRegex = try? NSRegularExpression(pattern: "BANDWIDTH=\\d+") {
                streamInf = bwRegex.stringByReplacingMatches(in: streamInf, range: NSRange(streamInf.startIndex..., in: streamInf), withTemplate: "BANDWIDTH=6000000")
            }
            if let subAttrRegex = try? NSRegularExpression(pattern: ",?SUBTITLES=\"[^\"]*\"") {
                streamInf = subAttrRegex.stringByReplacingMatches(in: streamInf, range: NSRange(streamInf.startIndex..., in: streamInf), withTemplate: "")
            }
        }

        let videoMediaSeq = Int(firstRegexMatch("#EXT-X-MEDIA-SEQUENCE:(\\d+)", in: finalVideoPlaylist) ?? "") ?? 0
        var totalVideoSeconds = 0.0
        for m in allRegexMatches("#EXTINF:([\\d.]+)", in: finalVideoPlaylist) {
            if let r = Range(m.range(at: 1), in: finalVideoPlaylist), let d = Double(finalVideoPlaylist[r]), d.isFinite, d > 0 {
                totalVideoSeconds += d
            }
        }
        let subTargetDur = max(3600, Int(ceil(totalVideoSeconds)) + 60)

        var subResults = [String?](repeating: nil, count: textTracks.count)
        let subGroup = DispatchGroup()
        let subLock = NSLock()
        for (idx, tr) in textTracks.enumerated() {
            guard let rel = tr["url"] as? String, let sURL = absURL(rel, baseURL: masterBaseURL) else { continue }
            subGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { subGroup.leave() }
                guard let initialSub = try? self.syncGet(url: sURL, referer: embedReferer, retries: 0) else { return }
                var sData = initialSub.0, sCT = initialSub.1
                var rawVTT = String(data: sData, encoding: .utf8) ?? ""
                if rawVTT.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") || sURL.path.lowercased().hasSuffix(".m3u8") {
                    let vttRel = rawVTT.components(separatedBy: CharacterSet.newlines).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty && !$0.hasPrefix("#") }
                    guard let vr = vttRel, let vURL = self.absURL(vr, baseURL: sURL.absoluteString),
                          let (vData, vCT) = try? self.syncGet(url: vURL, referer: embedReferer, retries: 0) else { return }
                    sData = vData; sCT = vCT
                    rawVTT = String(data: sData, encoding: .utf8) ?? ""
                }
                let trimmedSub = rawVTT.trimmingCharacters(in: .whitespacesAndNewlines)
                let looksValidSub = sCT.lowercased().contains("vtt")
                    || sCT.lowercased().contains("subrip")
                    || trimmedSub.uppercased().hasPrefix("WEBVTT")
                    || trimmedSub.contains("-->")
                guard !trimmedSub.isEmpty && looksValidSub else { return }
                let cleanedVTT = cleanVTT(rawVTT)
                let vttName = "sub_\(idx).vtt", m3u8Name = "sub_\(idx).m3u8"
                let subPlaylist = "#EXTM3U\n#EXT-X-TARGETDURATION:\(subTargetDur)\n#EXT-X-VERSION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MEDIA-SEQUENCE:\(videoMediaSeq)\n#EXTINF:\(subTargetDur).000,\n\(vttName)\n#EXT-X-ENDLIST\n"
                do {
                    try cleanedVTT.write(to: sessionDir.appendingPathComponent(vttName), atomically: true, encoding: .utf8)
                    try subPlaylist.write(to: sessionDir.appendingPathComponent(m3u8Name), atomically: true, encoding: .utf8)
                } catch { return }
                let rawLabel = ((tr["label"] as? String) ?? "Altyazı \(idx + 1)").replacingOccurrences(of: "\"", with: "")
                let givenLang = (tr["lang"] as? String) ?? ""
                let lang = !givenLang.isEmpty ? givenLang : ((rawLabel.lowercased().contains("ing") || rawLabel.lowercased().contains("eng")) ? "en" : "tr")
                let entry = "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs0\",NAME=\"\(rawLabel)\",LANGUAGE=\"\(lang)\",DEFAULT=NO,AUTOSELECT=NO,FORCED=NO,URI=\"\(m3u8Name)\""
                subLock.lock(); subResults[idx] = entry; subLock.unlock()
            }
        }
        // Subtitle fetch is strictly bounded and non-fatal: video playback never blocks if subtitle server hangs.
        _ = subGroup.wait(timeout: .now() + 6)
        subLock.lock()
        let subLines = subResults.compactMap { $0 }
        subLock.unlock()
        if !subLines.isEmpty && !streamInf.contains("SUBTITLES=") { streamInf += ",SUBTITLES=\"subs0\"" }

        let hlsVersion = usesFMP4 ? "#EXT-X-VERSION:7" : (audioLines.isEmpty ? "#EXT-X-VERSION:3" : "#EXT-X-VERSION:6")
        var masterOut = ["#EXTM3U", hlsVersion]
        masterOut.append(contentsOf: audioLines)
        masterOut.append(contentsOf: subLines)
        masterOut.append(streamInf)
        masterOut.append("video.m3u8")
        try (masterOut.joined(separator: "\n") + "\n").write(to: sessionDir.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)

        let resLabel = (bestW > 0 && bestH > 0) ? "\(bestW)×\(bestH)" : "Oto"
        let wk = WatchHistoryStore.shared.makeWatchKey(urls: [pageURLString], title: title)
        return MovieStreamResult(
            sessionID: sessionID, title: title, resolutionLabel: resLabel, sourceLabel: sourceLabel,
            masterURL: proxy.masterURL(for: sessionID), audioCount: audioLines.count, subtitleCount: subLines.count,
            watchKey: wk, resumeSeconds: WatchHistoryStore.shared.getResumeSeconds(key: wk), comparedCount: 1,
            declaredBitrateKbps: declaredKbps
        )
    }
}
