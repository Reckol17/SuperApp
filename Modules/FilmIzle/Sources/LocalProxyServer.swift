import Foundation
import Darwin

final class LocalProxyServer {
    static let shared = LocalProxyServer()

    let rootDir: URL
    private let stateLock = NSLock()
    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var running = false
    private let acceptQueue = DispatchQueue(label: "com.filmizle.ios.proxy.accept", qos: .userInitiated)
    private let acceptQueueKey = DispatchSpecificKey<Bool>()
    private let workerQueue = DispatchQueue(label: "com.filmizle.ios.proxy.worker", qos: .userInitiated, attributes: .concurrent)
    private let urlSession: URLSession

    private let authLock = NSLock()
    private var upstreamCookieHeader = ""
    private var upstreamReferer = ""
    private var sessionAuth: [String: (cookieHeader: String, referer: String)] = [:]
    private var keyCache: [String: Data] = [:]

    /// Only enabled in automated tests to proxy a local test upstream server.
    var allowLoopbackUpstream = false

    private init() {
        acceptQueue.setSpecific(key: acceptQueueKey, value: true)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("FilmIzleIOS", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.rootDir = base

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        cfg.waitsForConnectivity = true
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlSession = URLSession(configuration: cfg)
    }

    func setUpstreamAuth(sessionID: String? = nil, cookieHeader: String, referer: String) {
        authLock.lock()
        if let sid = sessionID, !sid.isEmpty {
            sessionAuth[sid] = (cookieHeader, referer)
        } else {
            upstreamCookieHeader = cookieHeader
            upstreamReferer = referer
        }
        authLock.unlock()
    }

    func hasUpstreamAuth(for sessionID: String) -> Bool {
        authLock.lock()
        let exists = sessionAuth[sessionID] != nil
        authLock.unlock()
        return exists
    }

    func upstreamAuth(for sessionID: String?) -> (cookieHeader: String, referer: String) {
        getUpstreamAuth(for: sessionID)
    }

    private func getUpstreamAuth(for sessionID: String?) -> (String, String) {
        authLock.lock()
        let pair: (String, String)
        if let sid = sessionID, !sid.isEmpty, let scoped = sessionAuth[sid] {
            pair = scoped
        } else {
            pair = (upstreamCookieHeader, upstreamReferer)
        }
        authLock.unlock()
        return pair
    }

    var isRunning: Bool {
        stateLock.lock()
        let ok = running && port > 0 && listenFD >= 0 && acceptSource != nil && Darwin.fcntl(listenFD, F_GETFD) != -1
        stateLock.unlock()
        return ok
    }

    @discardableResult
    func ensureRunning() -> Bool {
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        if isRunning { return true }
        stop()
        return start()
    }

    @discardableResult
    func start() -> Bool {
        stateLock.lock()
        if running && port > 0 && listenFD >= 0 && acceptSource != nil && Darwin.fcntl(listenFD, F_GETFD) != -1 {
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

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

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
        guard bindResult == 0 else {
            Darwin.close(fd)
            return false
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actualAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &actualLen)
            }
        }
        let boundPort = UInt16(bigEndian: actualAddr.sin_port)
        guard nameResult == 0, boundPort > 0, Darwin.listen(fd, 128) == 0 else {
            Darwin.close(fd)
            return false
        }

        let readySem = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setRegistrationHandler {
            readySem.signal()
        }
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(on: fd)
        }
        source.setCancelHandler {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        stateLock.lock()
        if running && port > 0 && listenFD >= 0 && acceptSource != nil && Darwin.fcntl(listenFD, F_GETFD) != -1 {
            stateLock.unlock()
            source.resume()
            source.cancel()
            return true
        }
        self.listenFD = fd
        self.port = boundPort
        self.acceptSource = source
        self.running = true
        stateLock.unlock()

        source.resume()
        if DispatchQueue.getSpecific(key: acceptQueueKey) == nil {
            _ = readySem.wait(timeout: .now() + 1.0)
        }
        return true
    }

    func stop() {
        stateLock.lock()
        let src = acceptSource
        let fd = listenFD
        running = false
        port = 0
        listenFD = -1
        acceptSource = nil
        stateLock.unlock()

        if let src = src {
            src.cancel()
        } else if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    func shutdownAndCleanup() {
        stop()
        authLock.lock()
        upstreamCookieHeader = ""
        upstreamReferer = ""
        sessionAuth.removeAll()
        keyCache.removeAll()
        authLock.unlock()
        urlSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
        try? FileManager.default.removeItem(at: rootDir)
    }

    func cleanupOld(keeping sessionID: String) {
        cleanupOld(keepingSessionIDs: [sessionID])
    }

    func cleanupOld(keepingSessionIDs keepSet: Set<String>) {
        authLock.lock()
        sessionAuth = sessionAuth.filter { keepSet.contains($0.key) }
        keyCache = keyCache.filter { entry in
            guard let prefix = entry.key.split(separator: "|", maxSplits: 1).first else { return false }
            return keepSet.contains(String(prefix))
        }
        authLock.unlock()
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for item in items where !keepSet.contains(item.lastPathComponent) {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { try? fm.removeItem(at: item) }
        }
    }

    func masterURL(for sessionID: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(sessionID)/master.m3u8")!
    }

    func proxySegmentURL(for remoteURL: String, route: String = "seg.ts", sessionID: String? = nil) -> String {
        if let sid = sessionID, !sid.isEmpty {
            let encSid = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
            return "http://127.0.0.1:\(port)/\(route)?s=\(encSid)&u=\(base64URLEncode(remoteURL))"
        }
        return "http://127.0.0.1:\(port)/\(route)?u=\(base64URLEncode(remoteURL))"
    }

    private func acceptPendingConnections(on fd: Int32) {
        while true {
            stateLock.lock()
            let active = running && listenFD == fd
            stateLock.unlock()
            guard active else { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(fd, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR {
                    break
                }
                break
            }
            var one: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 25, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            // Ensure client socket is blocking for simple read/write on workerQueue
            let cFlags = fcntl(clientFD, F_GETFL, 0)
            if cFlags >= 0 && (cFlags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, cFlags & ~O_NONBLOCK)
            }
            workerQueue.async { [weak self] in self?.handleClient(fd: clientFD) }
        }
    }

    private func readRequestHeader(fd: Int32) -> String? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let terminator = Data([13, 10, 13, 10])
        while buffer.count < 32768 {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            buffer.append(chunk, count: n)
            if buffer.range(of: terminator) != nil { break }
        }
        guard !buffer.isEmpty else { return nil }
        return String(data: buffer, encoding: .utf8)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.write(fd, base.advanced(by: totalSent), data.count - totalSent)
                if sent < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if sent == 0 { return false }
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
            : (ext == "vtt" ? "text/vtt; charset=utf-8"
               : (ext == "mp4" || ext == "m4s" ? "video/mp4"
                  : (ext == "ts" ? "video/mp2t" : "application/octet-stream")))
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
        var sessionID: String?
        for pair in query.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count == 2 {
                if kv[0] == "u" { encoded = kv[1] }
                else if kv[0] == "s" { sessionID = kv[1].removingPercentEncoding ?? kv[1] }
            }
        }
        guard let enc = encoded,
              let remoteStr = base64URLDecode(enc),
              let remoteURL = URL(string: remoteStr),
              let scheme = remoteURL.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
              let host = remoteURL.host?.lowercased() else {
            sendResponse(fd: fd, status: 400, reason: "Bad Request", headers: [:], body: Data(), isHead: isHead)
            return
        }

        let isLoopback = (host == "127.0.0.1" || host == "localhost" || host == "::1")
        if isLoopback {
            guard allowLoopbackUpstream, remoteURL.port != Int(self.port) else {
                sendResponse(fd: fd, status: 400, reason: "Bad Request", headers: [:], body: Data(), isHead: isHead)
                return
            }
        }

        let keyCacheID = "\(sessionID ?? "_")|\(enc)"
        if route == "/seg.key" && rangeHeader == nil {
            authLock.lock()
            let cachedKey = keyCache[keyCacheID]
            authLock.unlock()
            if let kData = cachedKey, !kData.isEmpty {
                let hdrs = [
                    "Content-Type": "application/octet-stream",
                    "Accept-Ranges": "bytes",
                    "Cache-Control": "public, max-age=3600"
                ]
                sendResponse(fd: fd, status: 200, reason: "OK", headers: hdrs, body: isHead ? Data() : kData, isHead: isHead)
                return
            }
        }

        var upstreamHeaders: [String: String] = ["User-Agent": kDesktopUserAgent]
        let (cookieHdr, ref) = getUpstreamAuth(for: sessionID)
        if !cookieHdr.isEmpty && ((sessionID != nil && !sessionID!.isEmpty) || host.contains("hdfilmkedisi")) {
            upstreamHeaders["Cookie"] = cookieHdr
        }
        if !ref.isEmpty {
            upstreamHeaders["Referer"] = ref
        }
        if let rng = rangeHeader {
            upstreamHeaders["Range"] = rng
        }

        var fetchedData: Data?
        var fetchedStatus: Int?
        var fetchedCT = ""
        var fetchedContentRange: String?
        var fetchedContentLength: String?

        let methodStr = isHead ? "HEAD" : "GET"
        let useDoHFirst = (!isLoopback && scheme == "https" && DoHHTTPClient.shared.shouldUseDoHFirst(for: host))

        func runDirectFetch() -> Bool {
            var req = URLRequest(url: remoteURL)
            req.httpMethod = methodStr
            for (k, v) in upstreamHeaders { req.setValue(v, forHTTPHeaderField: k) }

            var hadNetworkFailure = false
            for attempt in 0...2 {
                let sem = DispatchSemaphore(value: 0)
                var tryData: Data?
                var tryResp: HTTPURLResponse?
                var tryErr: Error?
                let task = urlSession.dataTask(with: req) { data, resp, err in
                    tryData = data
                    tryResp = resp as? HTTPURLResponse
                    tryErr = err
                    sem.signal()
                }
                task.resume()
                if sem.wait(timeout: .now() + 18) == .timedOut {
                    task.cancel()
                    hadNetworkFailure = true
                    if attempt < 2 { Thread.sleep(forTimeInterval: 0.15); continue }
                    break
                }
                if tryErr != nil || tryResp == nil {
                    hadNetworkFailure = true
                    if attempt < 2 { Thread.sleep(forTimeInterval: 0.15); continue }
                    break
                }
                if let r = tryResp {
                    fetchedStatus = r.statusCode
                    fetchedData = tryData
                    fetchedCT = (r.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    fetchedContentRange = r.value(forHTTPHeaderField: "Content-Range")
                    fetchedContentLength = r.value(forHTTPHeaderField: "Content-Length")
                    if r.statusCode < 500 { break }
                }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.15) }
            }
            return hadNetworkFailure
        }

        func runDoHFetch(attempts: Int) {
            for attempt in 0..<attempts {
                if let resp = DoHHTTPClient.shared.performRequest(url: remoteURL, method: methodStr, headers: upstreamHeaders, timeout: 14) {
                    fetchedStatus = resp.statusCode
                    fetchedData = resp.data
                    fetchedCT = (resp.headers["content-type"] ?? "").lowercased()
                    fetchedContentRange = resp.headers["content-range"]
                    fetchedContentLength = resp.headers["content-length"]
                    if resp.statusCode < 500 { break }
                }
                if attempt + 1 < attempts { Thread.sleep(forTimeInterval: 0.15) }
            }
        }

        if useDoHFirst {
            runDoHFetch(attempts: 2)
            if fetchedStatus == nil {
                _ = runDirectFetch()
            }
        } else {
            let hadNetworkFailure = runDirectFetch()
            if fetchedStatus == nil && hadNetworkFailure && !isLoopback && scheme == "https" {
                DoHHTTPClient.shared.markNeedsDoH(host)
                runDoHFetch(attempts: 2)
            }
        }

        if route == "/seg.key", let st = fetchedStatus, st == 200, !isHead, rangeHeader == nil,
           let kData = fetchedData, !kData.isEmpty {
            authLock.lock()
            if keyCache.count > 48 { keyCache.removeAll() }
            keyCache[keyCacheID] = kData
            authLock.unlock()
        }

        guard let status = fetchedStatus else {
            sendResponse(fd: fd, status: 502, reason: "Bad Gateway", headers: [:], body: Data(), isHead: isHead)
            return
        }

        let contentType: String
        if route == "/seg.key" { contentType = "application/octet-stream" }
        else if route == "/seg.mp4" || fetchedCT.contains("mp4") { contentType = "video/mp4" }
        else if route == "/seg.ts" || fetchedCT.contains("image/") || fetchedCT.contains("text/") || remoteStr.lowercased().hasSuffix(".jpg") {
            contentType = "video/mp2t"
        } else { contentType = fetchedCT.isEmpty ? "video/mp2t" : fetchedCT }

        var headers: [String: String] = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "public, max-age=3600"
        ]
        if let cr = fetchedContentRange { headers["Content-Range"] = cr }
        if isHead, let cl = fetchedContentLength { headers["Content-Length"] = cl }
        let body = isHead ? Data() : (fetchedData ?? Data())
        let reason = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        sendResponse(fd: fd, status: status, reason: reason, headers: headers, body: body, isHead: isHead)
    }
}
