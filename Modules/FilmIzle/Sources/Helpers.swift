import Foundation
import CommonCrypto
import Network
import Security

let kUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
let kDesktopUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
let kMaxWidth = 2560
let kMaxHeight = 1600

// MARK: - DNS-over-HTTPS (DoH) + TLS SNI Fallback Client (matches Windows _DoHHTTPSConnection)

final class DoHHTTPClient {
    static let shared = DoHHTTPClient()

    private let lock = NSLock()
    private var ipCache: [String: String] = [:]
    private var dohPreferredHosts: Set<String> = []
    private let nwQueue = DispatchQueue(label: "com.filmizle.ios.doh.nw", qos: .userInitiated, attributes: .concurrent)

    private let dohSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 6
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    private init() {}

    func clearCache() {
        lock.lock()
        ipCache.removeAll()
        dohPreferredHosts.removeAll()
        lock.unlock()
    }

    func markNeedsDoH(_ host: String) {
        let h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return }
        lock.lock()
        dohPreferredHosts.insert(h)
        lock.unlock()
    }

    func isDoHPreferred(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return false }
        lock.lock()
        let known = dohPreferredHosts.contains(h)
        lock.unlock()
        return known
    }

    private func matchesPreconfiguredDoHHost(_ host: String) -> Bool {
        if (host.hasPrefix("dizi") && host.hasSuffix(".life")) || host.hasPrefix("dizipal") || host.contains(".dizipal") {
            return true
        }
        return false
    }

    func shouldUseDoHFirst(for host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, h != "127.0.0.1", h != "localhost", h != "1.1.1.1", h != "dns.google" else {
            return false
        }
        lock.lock()
        let known = dohPreferredHosts.contains(h)
        lock.unlock()
        if known { return true }

        if matchesPreconfiguredDoHHost(h) {
            markNeedsDoH(h)
            return true
        }

        // Detect Turkish ISP / OpenDNS block-page DNS poisoning (146.112.61.x)
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(h, nil, &hints, &res)
        defer { if res != nil { freeaddrinfo(res) } }
        if rc != 0 || res == nil {
            markNeedsDoH(h)
            return true
        }
        var cur = res
        while let ptr = cur {
            if let sa = ptr.pointee.ai_addr {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(ptr.pointee.ai_addrlen), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuf)
                    if ip.hasPrefix("146.112.61.") {
                        markNeedsDoH(h)
                        return true
                    }
                }
            }
            cur = ptr.pointee.ai_next
        }
        return false
    }

    func resolveIP(for host: String) -> String? {
        let h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, h != "127.0.0.1", h != "localhost", h != "1.1.1.1", h != "dns.google" else {
            return nil
        }
        lock.lock()
        if let cached = ipCache[h] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let enc = h.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? h
        let endpoints = [
            "https://1.1.1.1/dns-query?name=\(enc)&type=A",
            "https://dns.google/resolve?name=\(enc)&type=A"
        ]
        for ep in endpoints {
            guard let url = URL(string: ep) else { continue }
            var req = URLRequest(url: url)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            req.setValue(kDesktopUserAgent, forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            var foundIP: String?
            let task = dohSession.dataTask(with: req) { data, _, _ in
                defer { sem.signal() }
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let answers = obj["Answer"] as? [[String: Any]] else { return }
                for ans in answers {
                    if (ans["type"] as? Int) == 1, let ip = ans["data"] as? String, !ip.isEmpty {
                        foundIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
                        break
                    }
                }
            }
            task.resume()
            if sem.wait(timeout: .now() + 5) == .timedOut { task.cancel() }
            if let ip = foundIP {
                lock.lock()
                ipCache[h] = ip
                lock.unlock()
                return ip
            }
        }
        return nil
    }

    struct Response {
        let data: Data
        let statusCode: Int
        let headers: [String: String]
        let finalURL: URL
    }

    func performRequest(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 12,
        maxRedirects: Int = 5
    ) -> Response? {
        var currentURL = url
        var currentMethod = method.uppercased()
        var currentBody = body

        for _ in 0...maxRedirects {
            guard let host = currentURL.host,
                  let scheme = currentURL.scheme?.lowercased(),
                  scheme == "https" else { return nil }
            guard let ip = resolveIP(for: host) else { return nil }
            let portNum = UInt16(currentURL.port ?? 443)
            guard let nwPort = NWEndpoint.Port(rawValue: portNum) else { return nil }

            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, host)
            let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)

            var pathAndQuery = currentURL.path.isEmpty ? "/" : currentURL.path
            if let q = currentURL.query, !q.isEmpty { pathAndQuery += "?\(q)" }

            var reqLines = ["\(currentMethod) \(pathAndQuery) HTTP/1.1"]
            reqLines.append("Host: \(host)")
            var hasUA = false
            var hasAcceptEnc = false
            var hasConn = false
            for (k, v) in headers {
                let kl = k.lowercased()
                if kl == "host" { continue }
                if kl == "user-agent" { hasUA = true }
                if kl == "accept-encoding" { hasAcceptEnc = true }
                if kl == "connection" { hasConn = true }
                reqLines.append("\(k): \(v)")
            }
            if !hasUA { reqLines.append("User-Agent: \(kDesktopUserAgent)") }
            if !hasAcceptEnc { reqLines.append("Accept-Encoding: identity") }
            if !hasConn { reqLines.append("Connection: close") }
            if let b = currentBody, !b.isEmpty {
                reqLines.append("Content-Length: \(b.count)")
            }
            var rawReq = Data((reqLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            if let b = currentBody, !b.isEmpty { rawReq.append(b) }

            let doneSem = DispatchSemaphore(value: 0)
            let stateLock = NSLock()
            var finished = false
            var received = Data()
            var failed = false

            func finish(isError: Bool) {
                stateLock.lock()
                if !finished {
                    finished = true
                    failed = isError
                    doneSem.signal()
                }
                stateLock.unlock()
            }

            func readLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let d = data, !d.isEmpty {
                        stateLock.lock()
                        received.append(d)
                        stateLock.unlock()
                    }
                    if isComplete {
                        finish(isError: false)
                        return
                    }
                    if error != nil {
                        stateLock.lock()
                        let hasData = !received.isEmpty
                        stateLock.unlock()
                        finish(isError: !hasData)
                        return
                    }
                    readLoop()
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: rawReq, completion: .contentProcessed { err in
                        if err != nil {
                            finish(isError: true)
                        } else {
                            readLoop()
                        }
                    })
                case .failed, .cancelled:
                    stateLock.lock()
                    let hasData = !received.isEmpty
                    stateLock.unlock()
                    finish(isError: !hasData)
                default:
                    break
                }
            }

            conn.start(queue: nwQueue)
            let waitRes = doneSem.wait(timeout: .now() + timeout)
            conn.cancel()
            if waitRes == .timedOut || failed { return nil }

            let sep = Data([13, 10, 13, 10])
            guard let sepRange = received.range(of: sep) else { return nil }
            let headerData = received.subdata(in: 0..<sepRange.lowerBound)
            var bodyData = received.subdata(in: sepRange.upperBound..<received.count)

            guard let headerStr = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
                return nil
            }
            let hLines = headerStr.components(separatedBy: "\r\n")
            guard let statusLine = hLines.first else { return nil }
            let sParts = statusLine.components(separatedBy: " ")
            guard sParts.count >= 2, let statusCode = Int(sParts[1]) else { return nil }

            var respHeaders: [String: String] = [:]
            for line in hLines.dropFirst() {
                if let idx = line.firstIndex(of: ":") {
                    let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                    respHeaders[k] = v
                }
            }

            if (301...308).contains(statusCode), let loc = respHeaders["location"],
               let nextURL = URL(string: loc, relativeTo: currentURL)?.absoluteURL {
                currentURL = nextURL
                if statusCode == 301 || statusCode == 302 || statusCode == 303 {
                    currentMethod = "GET"
                    currentBody = nil
                }
                continue
            }

            if let te = respHeaders["transfer-encoding"], te.lowercased().contains("chunked") {
                bodyData = decodeChunked(bodyData)
            }

            markNeedsDoH(host)
            return Response(data: bodyData, statusCode: statusCode, headers: respHeaders, finalURL: currentURL)
        }
        return nil
    }

    private func decodeChunked(_ data: Data) -> Data {
        var out = Data()
        var idx = 0
        let crlf = Data([13, 10])
        while idx < data.count {
            guard let lineEnd = data.range(of: crlf, in: idx..<data.count) else { break }
            let sizeStr = String(data: data.subdata(in: idx..<lineEnd.lowerBound), encoding: .ascii)?
                .components(separatedBy: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let chunkSize = Int(sizeStr, radix: 16) else { break }
            idx = lineEnd.upperBound
            if chunkSize == 0 { break }
            let endIdx = min(idx + chunkSize, data.count)
            out.append(data.subdata(in: idx..<endIdx))
            idx = endIdx + 2
        }
        return out
    }
}

func base64URLEncode(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func base64URLDecode(_ encoded: String) -> String? {
    var s = encoded
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let rem = s.count % 4
    if rem != 0 {
        s.append(String(repeating: "=", count: 4 - rem))
    }
    guard let data = Data(base64Encoded: s) else { return nil }
    return String(data: data, encoding: .utf8)
}

func slugifyTurkish(_ text: String, fallback: String = "item") -> String {
    let map: [Character: String] = [
        "ı": "i", "İ": "I", "ş": "s", "Ş": "S",
        "ğ": "g", "Ğ": "G", "ü": "u", "Ü": "U",
        "ö": "o", "Ö": "O", "ç": "c", "Ç": "C"
    ]
    var replaced = ""
    for ch in text { replaced.append(map[ch] ?? String(ch)) }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
    let folded = replaced.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    var out = ""
    var prevUnderscore = false
    for scalar in folded.unicodeScalars {
        if allowed.contains(scalar) {
            out.append(Character(scalar))
            prevUnderscore = false
        } else if !prevUnderscore {
            out.append("_")
            prevUnderscore = true
        }
    }
    let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    return trimmed.isEmpty ? fallback : String(trimmed.prefix(40))
}

func unescapeRSC(_ text: String) -> String {
    text.replacingOccurrences(of: "\\\"", with: "\"")
        .replacingOccurrences(of: "\\\\", with: "\\")
}

private let htmlEntityRegex = try? NSRegularExpression(pattern: "&([a-zA-Z]+|#\\d+|#x[0-9a-fA-F]+);")

func htmlUnescapeBasic(_ text: String) -> String {
    guard text.contains("&"), let regex = htmlEntityRegex else { return text }
    let named: [String: String] = [
        "amp": "&",
        "lt": "<",
        "gt": ">",
        "quot": "\"",
        "apos": "'",
        "nbsp": " ",
        "ndash": "–",
        "mdash": "—",
        "lsquo": "‘",
        "rsquo": "’",
        "ldquo": "“",
        "rdquo": "”",
        "hellip": "…",
        "laquo": "«",
        "raquo": "»"
    ]
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    if matches.isEmpty { return text }

    var out = ""
    var lastIdx = 0
    for m in matches {
        let fullRange = m.range(at: 0)
        let tokenRange = m.range(at: 1)
        if fullRange.location > lastIdx {
            out += ns.substring(with: NSRange(location: lastIdx, length: fullRange.location - lastIdx))
        }
        let token = ns.substring(with: tokenRange)
        var replacement: String?
        if token.hasPrefix("#x") || token.hasPrefix("#X") {
            let hex = String(token.dropFirst(2))
            if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                replacement = String(scalar)
            }
        } else if token.hasPrefix("#") {
            let dec = String(token.dropFirst(1))
            if let code = UInt32(dec, radix: 10), let scalar = UnicodeScalar(code) {
                replacement = String(scalar)
            }
        } else {
            replacement = named[token] ?? named[token.lowercased()]
        }
        out += replacement ?? ns.substring(with: fullRange)
        lastIdx = fullRange.location + fullRange.length
    }
    if lastIdx < ns.length {
        out += ns.substring(from: lastIdx)
    }
    return out
}

func cleanVTT(_ raw: String) -> String {
    var text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    if let fontOpen = try? NSRegularExpression(pattern: "<font\\b[^>]*>", options: [.caseInsensitive]) {
        text = fontOpen.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }
    if let fontClose = try? NSRegularExpression(pattern: "</font>", options: [.caseInsensitive]) {
        text = fontClose.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }
    let lines = text.components(separatedBy: "\n")
    if let first = lines.first, first.uppercased().hasPrefix("WEBVTT") {
        let rest = lines.dropFirst().joined(separator: "\n")
        if rest.contains("X-TIMESTAMP-MAP") { return text }
        return first + "\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n" + rest
    }
    return "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n" + text
}

func firstRegexMatch(_ pattern: String, in text: String, group: Int = 1, options: NSRegularExpression.Options = []) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = regex.firstMatch(in: text, range: range), group < match.numberOfRanges else { return nil }
    guard let swiftRange = Range(match.range(at: group), in: text) else { return nil }
    return String(text[swiftRange])
}

func allRegexMatches(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [NSTextCheckingResult] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
}

func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "00:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}

func normalizeTurkishLower(_ text: String) -> String {
    let map: [Character: String] = [
        "ı": "i", "İ": "i", "ş": "s", "Ş": "s",
        "ğ": "g", "Ğ": "g", "ü": "u", "Ü": "u",
        "ö": "o", "Ö": "o", "ç": "c", "Ç": "c"
    ]
    var out = ""
    for ch in text { out.append(map[ch] ?? String(ch).lowercased()) }
    return out
}

func normalizeCatalogKey(_ title: String) -> String {
    var s = normalizeTurkishLower(title)
        .folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    for word in ["dizi", "film", "izle", "hd", "turkce", "dublaj", "altyazili"] {
        if let r = try? NSRegularExpression(pattern: "\\b\(word)\\b") {
            s = r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
    }
    return s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
}

func cryptojsAESDecrypt(b64Cipher: String, passphrase: String) -> String? {
    guard let raw = Data(base64Encoded: b64Cipher), raw.count > 16 else { return nil }
    let header = String(data: raw.subdata(in: 0..<8), encoding: .ascii)
    guard header == "Salted__" else { return nil }
    let salt = raw.subdata(in: 8..<16)
    let ct = raw.subdata(in: 16..<raw.count)
    let pwData = Data(passphrase.utf8)

    var derived = Data()
    var prev = Data()
    while derived.count < 48 {
        var input = Data()
        input.append(prev)
        input.append(pwData)
        input.append(salt)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        input.withUnsafeBytes { buf in
            _ = CC_MD5(buf.baseAddress, CC_LONG(input.count), &digest)
        }
        prev = Data(digest)
        derived.append(prev)
    }

    let key = derived.subdata(in: 0..<32)
    let iv = derived.subdata(in: 32..<48)
    let outCapacity = ct.count + kCCBlockSizeAES128
    var outData = Data(count: outCapacity)
    var numBytesDecrypted: size_t = 0

    let status = key.withUnsafeBytes { keyPtr in
        iv.withUnsafeBytes { ivPtr in
            ct.withUnsafeBytes { ctPtr in
                outData.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, 32,
                        ivPtr.baseAddress,
                        ctPtr.baseAddress, ct.count,
                        outPtr.baseAddress, outCapacity,
                        &numBytesDecrypted
                    )
                }
            }
        }
    }
    guard status == kCCSuccess else { return nil }
    outData.count = numBytesDecrypted
    return String(data: outData, encoding: .utf8)
}

func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
    let pa = a.split(separator: ".").compactMap { Int($0) }
    let pb = b.split(separator: ".").compactMap { Int($0) }
    let count = max(pa.count, pb.count)
    for i in 0..<count {
        let va = i < pa.count ? pa[i] : 0
        let vb = i < pb.count ? pb[i] : 0
        if va < vb { return .orderedAscending }
        if va > vb { return .orderedDescending }
    }
    return .orderedSame
}
