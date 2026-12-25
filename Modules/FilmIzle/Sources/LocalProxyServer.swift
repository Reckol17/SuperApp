import Foundation
import Darwin

final class LocalProxyServer {
    static let shared = LocalProxyServer()

    let rootDir: URL
    private let stateLock = NSLock()
    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private var running = false
    private let acceptQueue = DispatchQueue(label: "com.filmizle.ios.proxy.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "com.filmizle.ios.proxy.worker", qos: .userInitiated, attributes: .concurrent)
    private let urlSession: URLSession

    private let authLock = NSLock()
    private var upstreamCookieHeader = ""
    private var upstreamReferer = ""

    private init() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("FilmIzleIOS", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.rootDir = base

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = true
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlSession = URLSession(configuration: cfg)
    }

    func setUpstreamAuth(cookieHeader: String, referer: String) {
        authLock.lock()
        upstreamCookieHeader = cookieHeader
        upstreamReferer = referer
        authLock.unlock()
    }

    private func getUpstreamAuth() -> (String, String) {
        authLock.lock()
        let pair = (upstreamCookieHeader, upstreamReferer)
        authLock.unlock()
        return pair
    }

    var isRunning: Bool {
        stateLock.lock()
        let ok = running && port > 0 && listenFD >= 0
        stateLock.unlock()
        return ok
    }

    @discardableResult
    func ensureRunning() -> Bool {
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        if isRunning { return true }
        return start()
    }

    @discardableResult
    func start() -> Bool {
        stateLock.lock()
        if running && port > 0 && listenFD >= 0 {
            stateLock.unlock()
            try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            return true
        }
        stateLock.unlock()

        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        signal(SIGPIPE, SIG_IGN)
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { Darwin.close(fd); return false }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actualAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &actualLen)
            }
        }
        guard nameResult == 0, Darwin.listen(fd, 64) == 0 else { Darwin.close(fd); return false }

        stateLock.lock()
        self.listenFD = fd
        self.port = UInt16(bigEndian: actualAddr.sin_port)
        self.running = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in self?.acceptLoop() }
        return true
    }

    func stop() {
        stateLock.lock()
        running = false
        port = 0
        let fd = listenFD
        listenFD = -1
        stateLock.unlock()
        if fd >= 0 { Darwin.close(fd) }
    }

    func shutdownAndCleanup() {
        stop()
        setUpstreamAuth(cookieHeader: "", referer: "")
        urlSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
        try? FileManager.default.removeItem(at: rootDir)
    }

    func cleanupOld(keeping sessionID: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for item in items where item.lastPathComponent != sessionID {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { try? fm.removeItem(at: item) }
        }
    }

    func masterURL(for sessionID: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(sessionID)/master.m3u8")!
    }

    func proxySegmentURL(for remoteURL: String, route: String = "seg.ts") -> String {
        "http://127.0.0.1:\(port)/\(route)?u=\(base64URLEncode(remoteURL))"
    }

    private func acceptLoop() {
        while running && listenFD >= 0 {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                continue
            }
            var one: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            workerQueue.async { [weak self] in self?.handleClient(fd: clientFD) }
        }
    }

    private func readRequestHeader(fd: Int32) -> String? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let terminator = Data([13, 10, 13, 10])
        while buffer.count < 32768 {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if buffer.range(of: terminator) != nil { break }
        }
        return String(data: buffer, encoding: .utf8)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.write(fd, base.advanced(by: totalSent), data.count - totalSent)
                if sent <= 0 { return false }
                totalSent += sent
            }
            return true
        }
    }

    private func sendResponse(fd: Int32, status: Int, reason: String, headers: [String: String], body: Data, isHead: Bool) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        var allHeaders = headers
        if allHeaders["Content-Length"] == nil { allHeaders["Content-Length"] = "\(body.count)" }
        allHeaders["Connection"] = "close"
        for (k, v) in allHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        guard let headData = head.data(using: .utf8) else { return }
        if !writeAll(fd: fd, data: headData) { return }
        if !isHead && !body.isEmpty { _ = writeAll(fd: fd, data: body) }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }
        guard let rawReq = readRequestHeader(fd: fd) else { return }
        let lines = rawReq.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else { return }

        let method = parts[0].uppercased()
        let isHead = (method == "HEAD")
        guard method == "GET" || method == "HEAD" else {
            sendResponse(fd: fd, status: 405, reason: "Method Not Allowed", headers: [:], body: Data(), isHead: true)
            return
        }

        let target = parts[1]
        var rangeHeader: String?
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }

        let pathAndQuery = target.components(separatedBy: "?")
        let path = pathAndQuery[0]
        let query = pathAndQuery.count > 1 ? pathAndQuery[1] : ""

        if path == "/seg.ts" || path == "/seg.mp4" || path == "/seg.key" {
            handleSegmentProxy(fd: fd, route: path, query: query, rangeHeader: rangeHeader, isHead: isHead)
        } else {
            handleLocalFile(fd: fd, path: path, rangeHeader: rangeHeader, isHead: isHead)
        }
    }

    private func handleLocalFile(fd: Int32, path: String, rangeHeader: String?, isHead: Bool) {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty || trimmed.contains("..") {
            sendResponse(fd: fd, status: 404, reason: "Not Found", headers: [:], body: Data(), isHead: isHead)
            return
        }
        let fileURL = rootDir.appendingPathComponent(trimmed).standardizedFileURL
        guard fileURL.path.hasPrefix(rootDir.standardizedFileURL.path + "/"),
              let fullData = try? Data(contentsOf: fileURL) else {
            sendResponse(fd: fd, status: 404, reason: "Not Found", headers: [:], body: Data(), isHead: isHead)
            return
        }

        let ext = fileURL.pathExtension.lowercased()
        let contentType = ext == "m3u8" ? "application/vnd.apple.mpegurl"
            : (ext == "vtt" ? "text/vtt; charset=utf-8" : "application/octet-stream")
        var headers = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store"
        ]

        if let rng = rangeHeader, rng.lowercased().hasPrefix("bytes="), !fullData.isEmpty {
            let spec = rng.dropFirst(6).components(separatedBy: ",")[0]
            let bounds = spec.components(separatedBy: "-")
            if bounds.count == 2 {
                let total = fullData.count
                let start = Int(bounds[0]) ?? 0
                let endReq = bounds[1].isEmpty ? (total - 1) : (Int(bounds[1]) ?? (total - 1))
                let clampedStart = max(0, min(start, total - 1))
                let clampedEnd = max(clampedStart, min(endReq, total - 1))
                let slice = fullData.subdata(in: clampedStart..<(clampedEnd + 1))
                headers["Content-Range"] = "bytes \(clampedStart)-\(clampedEnd)/\(total)"
                sendResponse(fd: fd, status: 206, reason: "Partial Content", headers: headers, body: slice, isHead: isHead)
                return
            }
        }
        sendResponse(fd: fd, status: 200, reason: "OK", headers: headers, body: fullData, isHead: isHead)
    }

    private func handleSegmentProxy(fd: Int32, route: String, query: String, rangeHeader: String?, isHead: Bool) {
        var encoded: String?
        for pair in query.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count == 2 && kv[0] == "u" { encoded = kv[1]; break }
        }
        guard let enc = encoded,
              let remoteStr = base64URLDecode(enc),
              let remoteURL = URL(string: remoteStr),
              let scheme = remoteURL.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
              let host = remoteURL.host?.lowercased(), host != "127.0.0.1" && host != "localhost" else {
            sendResponse(fd: fd, status: 400, reason: "Bad Request", headers: [:], body: Data(), isHead: isHead)
            return
        }

        var req = URLRequest(url: remoteURL)
        req.httpMethod = isHead ? "HEAD" : "GET"
        req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
        let (cookieHdr, ref) = getUpstreamAuth()
        if host.contains("hdfilmkedisi") && !cookieHdr.isEmpty {
            req.setValue(cookieHdr, forHTTPHeaderField: "Cookie")
        }
        if !ref.isEmpty { req.setValue(ref, forHTTPHeaderField: "Referer") }
        if let rng = rangeHeader { req.setValue(rng, forHTTPHeaderField: "Range") }

        var fetchedData: Data?
        var fetchedResp: HTTPURLResponse?
        for attempt in 0...3 {
            let sem = DispatchSemaphore(value: 0)
            var tryData: Data?
            var tryResp: HTTPURLResponse?
            let task = urlSession.dataTask(with: req) { data, resp, _ in
                tryData = data
                tryResp = resp as? HTTPURLResponse
                sem.signal()
            }
            task.resume()
            if sem.wait(timeout: .now() + 14) == .timedOut {
                task.cancel()
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.15); continue }
                sendResponse(fd: fd, status: 504, reason: "Gateway Timeout", headers: [:], body: Data(), isHead: isHead)
                return
            }
            if let r = tryResp, r.statusCode < 500 {
                fetchedData = tryData; fetchedResp = r; break
            }
            fetchedData = tryData; fetchedResp = tryResp
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.15) }
        }

        guard let httpResp = fetchedResp else {
            sendResponse(fd: fd, status: 502, reason: "Bad Gateway", headers: [:], body: Data(), isHead: isHead)
            return
        }

        let status = httpResp.statusCode
        let upCT = (httpResp.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let contentType: String
        if route == "/seg.key" { contentType = "application/octet-stream" }
        else if route == "/seg.mp4" || upCT.contains("mp4") { contentType = "video/mp4" }
        else if route == "/seg.ts" || upCT.contains("image/") || upCT.contains("text/") || remoteStr.lowercased().hasSuffix(".jpg") {
            contentType = "video/mp2t"
        } else { contentType = upCT.isEmpty ? "video/mp2t" : upCT }

        var headers: [String: String] = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "public, max-age=3600"
        ]
        if let cr = httpResp.value(forHTTPHeaderField: "Content-Range") { headers["Content-Range"] = cr }
        if isHead, let cl = httpResp.value(forHTTPHeaderField: "Content-Length") { headers["Content-Length"] = cl }
        let body = isHead ? Data() : (fetchedData ?? Data())
        let reason = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        sendResponse(fd: fd, status: status, reason: reason, headers: headers, body: body, isHead: isHead)
    }
}
