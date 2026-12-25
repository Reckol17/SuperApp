import Foundation
import Darwin

// MARK: - Isolated Local HTTP/1.1 HLS Proxy for KickIzle (Zero Port Collision with FilmIzle)

final class KickLocalProxyServer {
    static let shared = KickLocalProxyServer()

    struct SessionData {
        let variants: [KickVariant]
        let chosen: KickVariant?
        let directMediaURL: String?
    }

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var _port: UInt16 = 0
    private var _running = false
    private var generation: Int = 0
    private var sessions: [String: SessionData] = [:]
    private var upstreamSession: URLSession?

    /// Allows 127.0.0.1 upstream ONLY during unit tests (SuperAppTests).
    var allowLoopbackUpstream = false

    var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _port
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _running && listenFD >= 0 && _port > 0
    }

    let rootDir: URL = {
        FileManager.default.temporaryDirectory.appendingPathComponent("KickIzleProxy", isDirectory: true)
    }()

    private init() {}

    @discardableResult
    func ensureRunning() -> Bool {
        if isRunning { return true }
        return start()
    }

    @discardableResult
    func start() -> Bool {
        lock.lock()
        if _running && listenFD >= 0 && _port > 0 {
            lock.unlock()
            return true
        }
        lock.unlock()

        signal(SIGPIPE, SIG_IGN)
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            return false
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        let assignedPort = UInt16(bigEndian: boundAddr.sin_port)
        guard assignedPort > 0 else {
            Darwin.close(fd)
            return false
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18.0
        cfg.timeoutIntervalForResource = 30.0
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 12
        let session = URLSession(configuration: cfg)

        lock.lock()
        listenFD = fd
        _port = assignedPort
        _running = true
        generation &+= 1
        let myGen = generation
        upstreamSession = session
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd, gen: myGen)
        }
        return true
    }

    func stop() {
        lock.lock()
        _running = false
        let fd = listenFD
        listenFD = -1
        _port = 0
        generation &+= 1
        let oldSession = upstreamSession
        upstreamSession = nil
        sessions.removeAll()
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        oldSession?.invalidateAndCancel()
    }

    func shutdownAndCleanup() {
        stop()
        try? FileManager.default.removeItem(at: rootDir)
    }

    func registerSession(variants: [KickVariant], chosen: KickVariant?, directMediaURL: String? = nil) -> String {
        let sid = "kick_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6))"
        lock.lock()
        // Keep at most 16 recent sessions in memory
        if sessions.count > 16 {
            let oldest = sessions.keys.sorted().prefix(sessions.count - 12)
            for k in oldest { sessions.removeValue(forKey: k) }
        }
        sessions[sid] = SessionData(variants: variants, chosen: chosen, directMediaURL: directMediaURL)
        lock.unlock()
        return sid
    }

    func masterURL(for sid: String) -> URL? {
        let p = port
        guard p > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(p)/\(sid)/master.m3u8")
    }

    func proxySegmentURL(for upstreamURL: String, route: String = "seg") -> String {
        "http://127.0.0.1:\(port)/\(route)?u=\(kickBase64URLEncode(upstreamURL))"
    }

    func hasSession(_ sid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessions[sid] != nil
    }

    // MARK: - Accept & Request Loop

    private func acceptLoop(listenFD fd: Int32, gen: Int) {
        while true {
            lock.lock()
            let active = _running && generation == gen && listenFD == fd
            lock.unlock()
            if !active { break }

            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func sendAll(_ fd: Int32, data: Data) {
        let total = data.count
        var sent = 0
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func sendResponse(
        _ fd: Int32,
        status: Int,
        statusText: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:],
        headOnly: Bool = false
    ) {
        var hdr = "HTTP/1.1 \(status) \(statusText)\r\n"
        hdr += "Content-Type: \(contentType)\r\n"
        hdr += "Content-Length: \(body.count)\r\n"
        hdr += "Access-Control-Allow-Origin: *\r\n"
        hdr += "Cache-Control: no-store\r\n"
        hdr += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            hdr += "\(k): \(v)\r\n"
        }
        hdr += "\r\n"
        if let hData = hdr.data(using: .utf8) {
            sendAll(fd, data: hData)
        }
        if !headOnly && !body.isEmpty {
            sendAll(fd, data: body)
        }
    }

    private func isHostAllowed(_ host: String) -> Bool {
        if allowLoopbackUpstream && (host == "127.0.0.1" || host.lowercased() == "localhost") {
            return true
        }
        return !kickIsPrivateOrLocalHost(host)
    }

    private func fetchUpstream(
        _ urlString: String,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 15.0,
        retries: Int = 3
    ) -> (status: Int, headers: [String: String], data: Data)? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              isHostAllowed(host) else {
            return nil
        }

        lock.lock()
        let session = upstreamSession
        lock.unlock()
        guard let activeSession = session else { return nil }

        for attempt in 0..<max(1, retries) {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
            req.httpMethod = "GET"
            req.setValue(kKickUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://kick.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://kick.com", forHTTPHeaderField: "Origin")
            req.setValue("tr-TR,tr;q=0.9,en-US;q=0.8,en;q=0.7", forHTTPHeaderField: "Accept-Language")
            for (k, v) in extraHeaders {
                req.setValue(v, forHTTPHeaderField: k)
            }

            let sem = DispatchSemaphore(value: 0)
            var outStatus = 0
            var outHeaders: [String: String] = [:]
            var outData = Data()
            var outErr: Error?

            let task = activeSession.dataTask(with: req) { data, resp, err in
                if let http = resp as? HTTPURLResponse {
                    outStatus = http.statusCode
                    for (k, v) in http.allHeaderFields {
                        outHeaders["\(k)".lowercased()] = "\(v)"
                    }
                }
                if let d = data { outData = d }
                outErr = err
                sem.signal()
            }
            task.resume()
            if sem.wait(timeout: .now() + timeout + 1.0) == .timedOut {
                task.cancel()
                outErr = NSError(domain: "KickLocalProxyServer", code: -1001)
            }

            if outErr == nil && outStatus >= 200 && outStatus < 400 {
                return (outStatus, outHeaders, outData)
            }
            if outStatus == 403 || outStatus == 404 || outStatus == 410 {
                return (outStatus, outHeaders, outData)
            }
            if !isRunning { return nil }
            if attempt + 1 < retries {
                Thread.sleep(forTimeInterval: 0.25 * Double(attempt + 1))
            }
        }
        return nil
    }

    func rewriteVariantM3U8(_ text: String, baseURL: String) -> String {
        let currentPort = port
        var out: [String] = []
        let uriRegex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#, options: [])
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                out.append("")
                continue
            }
            if line.hasPrefix("#") {
                if line.contains("URI=\""), let re = uriRegex {
                    let ns = line as NSString
                    var updated = line
                    let matches = re.matches(in: line, options: [], range: NSRange(location: 0, length: ns.length)).reversed()
                    for m in matches where m.numberOfRanges > 1 {
                        let uRaw = ns.substring(with: m.range(at: 1))
                        let absU = kickAbsURL(uRaw, base: baseURL)
                        let rep = "URI=\"http://127.0.0.1:\(currentPort)/seg?u=\(kickBase64URLEncode(absU))\""
                        updated = (updated as NSString).replacingCharacters(in: m.range, with: rep)
                    }
                    out.append(updated)
                    continue
                }
                out.append(line)
            } else {
                let absU = kickAbsURL(line, base: baseURL)
                out.append("http://127.0.0.1:\(currentPort)/seg?u=\(kickBase64URLEncode(absU))")
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        var headerEndIdx: Int?

        while reqData.count < 512_000 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            reqData.append(contentsOf: buf[0..<n])
            if let r = reqData.range(of: Data("\r\n\r\n".utf8)) {
                headerEndIdx = r.upperBound
                break
            }
        }
        guard let hdrEnd = headerEndIdx,
              let hdrStr = String(data: reqData[0..<hdrEnd], encoding: .utf8) else { return }
        let lines = hdrStr.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0]).uppercased()
        let headOnly = (method == "HEAD")
        let fullTarget = String(parts[1])

        var reqHeaders: [String: String] = [:]
        for l in lines.dropFirst() {
            if let idx = l.firstIndex(of: ":") {
                let k = l[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = l[l.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                reqHeaders[k] = v
            }
        }

        let comps = URLComponents(string: "http://127.0.0.1\(fullTarget)")
        let path = comps?.path ?? "/"
        if path.contains("..") {
            sendResponse(fd, status: 403, statusText: "Forbidden", contentType: "text/plain", body: Data("Forbidden".utf8), headOnly: headOnly)
            return
        }

        // Watch history LAN sync compatibility endpoint
        if path == "/sync/history" {
            if method == "POST" {
                let clen = Int(reqHeaders["content-length"] ?? "0") ?? 0
                if clen > 0 && clen <= 2_000_000 {
                    while reqData.count < hdrEnd + clen {
                        let n = Darwin.recv(fd, &buf, buf.count, 0)
                        if n <= 0 { break }
                        reqData.append(contentsOf: buf[0..<n])
                    }
                    let bodySlice = reqData[hdrEnd..<min(reqData.count, hdrEnd + clen)]
                    if let obj = try? JSONSerialization.jsonObject(with: bodySlice) as? [String: Any] {
                        if let h = obj["history"] as? [String: [String: Any]] {
                            _ = KickWatchHistoryStore.shared.mergeHistory(h)
                        }
                    }
                }
            }
            let outObj: [String: Any] = ["history": KickWatchHistoryStore.shared.getRawHistory(includeDeleted: true)]
            let outData = (try? JSONSerialization.data(withJSONObject: outObj, options: [])) ?? Data("{\"history\":{}}".utf8)
            sendResponse(fd, status: 200, statusText: "OK", contentType: "application/json; charset=utf-8", body: outData, headOnly: headOnly)
            return
        }

        if path == "/seg" || path == "/seg.ts" || path == "/seg.mp4" {
            let uEnc = comps?.queryItems?.first(where: { $0.name == "u" })?.value ?? ""
            guard let target = kickBase64URLDecode(uEnc),
                  let url = URL(string: target),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = url.host,
                  isHostAllowed(host) else {
                sendResponse(fd, status: 403, statusText: "Forbidden", contentType: "text/plain", body: Data("Forbidden".utf8), headOnly: headOnly)
                return
            }

            var fwd: [String: String] = [:]
            if let r = reqHeaders["range"] {
                fwd["Range"] = r
            }
            if let resp = fetchUpstream(target, extraHeaders: fwd, timeout: 18.0, retries: 4) {
                var extra: [String: String] = ["Accept-Ranges": "bytes"]
                if let cr = resp.headers["content-range"] {
                    extra["Content-Range"] = cr
                }
                var ctype = resp.headers["content-type"] ?? (path == "/seg.mp4" ? "video/mp4" : "video/mp2t")
                let lowCT = ctype.lowercased()
                if path != "/seg.mp4" && (lowCT.contains("octet-stream") || lowCT.contains("image/") || target.lowercased().contains(".ts")) {
                    ctype = "video/mp2t"
                }
                let stText = resp.status == 206 ? "Partial Content" : "OK"
                sendResponse(fd, status: resp.status, statusText: stText, contentType: ctype, body: resp.data, extraHeaders: extra, headOnly: headOnly)
            } else {
                sendResponse(fd, status: 502, statusText: "Bad Gateway", contentType: "text/plain", body: Data("Upstream error".utf8), headOnly: headOnly)
            }
            return
        }

        let segs = path.split(separator: "/").map(String.init)
        if segs.count == 2 {
            let sid = segs[0]
            let fname = segs[1]
            lock.lock()
            let sess = sessions[sid]
            let currentPort = _port
            lock.unlock()

            guard let s = sess else {
                sendResponse(fd, status: 404, statusText: "Not Found", contentType: "text/plain", body: Data("No session".utf8), headOnly: headOnly)
                return
            }

            if fname == "master.m3u8" {
                if let direct = s.directMediaURL, !direct.isEmpty, s.variants.isEmpty {
                    if let resp = fetchUpstream(direct, timeout: 15.0, retries: 3),
                       let txt = String(data: resp.data, encoding: .utf8) {
                        let rewritten = rewriteVariantM3U8(txt, baseURL: direct)
                        sendResponse(fd, status: 200, statusText: "OK", contentType: "application/vnd.apple.mpegurl", body: Data(rewritten.utf8), headOnly: headOnly)
                        return
                    }
                    sendResponse(fd, status: 502, statusText: "Bad Gateway", contentType: "text/plain", body: Data("Upstream master error".utf8), headOnly: headOnly)
                    return
                }

                var out = ["#EXTM3U", "#EXT-X-VERSION:3"]
                if let c = s.chosen {
                    let bw = max(100_000, c.bandwidth)
                    let resPart = c.resolution.isEmpty ? "" : ",RESOLUTION=\(c.resolution)"
                    out.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bw)\(resPart)")
                    out.append("http://127.0.0.1:\(currentPort)/\(sid)/variant.m3u8")
                } else {
                    for (idx, v) in s.variants.enumerated() {
                        let bw = max(100_000, v.bandwidth)
                        let resPart = v.resolution.isEmpty ? "" : ",RESOLUTION=\(v.resolution)"
                        out.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bw)\(resPart)")
                        out.append("http://127.0.0.1:\(currentPort)/\(sid)/v_\(idx).m3u8")
                    }
                }
                let body = Data((out.joined(separator: "\n") + "\n").utf8)
                sendResponse(fd, status: 200, statusText: "OK", contentType: "application/vnd.apple.mpegurl", body: body, headOnly: headOnly)
                return
            }

            if fname == "variant.m3u8", let c = s.chosen {
                if let resp = fetchUpstream(c.url, timeout: 15.0, retries: 3),
                   let txt = String(data: resp.data, encoding: .utf8) {
                    let rewritten = rewriteVariantM3U8(txt, baseURL: c.url)
                    sendResponse(fd, status: 200, statusText: "OK", contentType: "application/vnd.apple.mpegurl", body: Data(rewritten.utf8), headOnly: headOnly)
                    return
                }
                sendResponse(fd, status: 502, statusText: "Bad Gateway", contentType: "text/plain", body: Data("Variant upstream error".utf8), headOnly: headOnly)
                return
            }

            if fname.hasPrefix("v_") && fname.hasSuffix(".m3u8") {
                let numStr = String(fname.dropFirst(2).dropLast(5))
                if let idx = Int(numStr), idx >= 0 && idx < s.variants.count {
                    let v = s.variants[idx]
                    if let resp = fetchUpstream(v.url, timeout: 15.0, retries: 3),
                       let txt = String(data: resp.data, encoding: .utf8) {
                        let rewritten = rewriteVariantM3U8(txt, baseURL: v.url)
                        sendResponse(fd, status: 200, statusText: "OK", contentType: "application/vnd.apple.mpegurl", body: Data(rewritten.utf8), headOnly: headOnly)
                        return
                    }
                    sendResponse(fd, status: 502, statusText: "Bad Gateway", contentType: "text/plain", body: Data("Variant upstream error".utf8), headOnly: headOnly)
                    return
                }
            }
        }

        sendResponse(fd, status: 404, statusText: "Not Found", contentType: "text/plain", body: Data("Not Found".utf8), headOnly: headOnly)
    }
}
