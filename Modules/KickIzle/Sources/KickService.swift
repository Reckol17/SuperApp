import Foundation

// MARK: - Kick VOD API & Stream Service (Ephemeral Zero-Disk Networking)

enum KickServiceError: LocalizedError {
    case invalidURL
    case networkFailure(String)
    case httpStatus(Int, String)
    case parseFailure(String)
    case streamNotFound(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Geçersiz Kick adresi."
        case .networkFailure(let detail):
            return "Ağ hatası: \(detail)"
        case .httpStatus(let code, let detail):
            return "HTTP \(code): \(detail)"
        case .parseFailure(let detail):
            return "Veri çözümlenemedi: \(detail)"
        case .streamNotFound(let detail):
            return detail
        case .timeout(let stage):
            return "15 sn zaman aşımı (\(stage)). Sunucu yanıt vermedi."
        }
    }
}

final class KickService {
    static let shared = KickService()

    private let lock = NSLock()
    private var activeTasks: [UUID: URLSessionTask] = [:]

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 14.0
        cfg.timeoutIntervalForResource = 20.0
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: cfg)
    }()

    private init() {}

    func cancelAllRequests() {
        lock.lock()
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    private func performRequest(
        _ urlString: String,
        headers: [String: String] = [:],
        timeout: TimeInterval = 14.0,
        retries: Int = 2
    ) throws -> (status: Int, data: Data) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !kickIsPrivateOrLocalHost(host) else {
            throw KickServiceError.invalidURL
        }

        var lastError: Error = KickServiceError.networkFailure("Bilinmeyen ağ hatası")

        for attempt in 0..<max(1, retries) {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
            req.httpMethod = "GET"
            req.setValue(kKickUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://kick.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://kick.com", forHTTPHeaderField: "Origin")
            req.setValue("tr-TR,tr;q=0.9,en-US;q=0.8,en;q=0.7", forHTTPHeaderField: "Accept-Language")
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }

            let sem = DispatchSemaphore(value: 0)
            let taskID = UUID()
            var outStatus = 0
            var outData = Data()
            var outErr: Error?

            let task = session.dataTask(with: req) { [weak self] data, resp, err in
                self?.lock.lock()
                self?.activeTasks.removeValue(forKey: taskID)
                self?.lock.unlock()

                if let http = resp as? HTTPURLResponse {
                    outStatus = http.statusCode
                }
                if let d = data { outData = d }
                outErr = err
                sem.signal()
            }

            lock.lock()
            activeTasks[taskID] = task
            lock.unlock()
            task.resume()

            if sem.wait(timeout: .now() + timeout + 1.0) == .timedOut {
                task.cancel()
                lock.lock()
                activeTasks.removeValue(forKey: taskID)
                lock.unlock()
                lastError = KickServiceError.timeout("1/3 Kanal/API")
            } else if let err = outErr {
                if (err as NSError).code == NSURLErrorCancelled {
                    throw KickServiceError.networkFailure("İstek iptal edildi.")
                }
                lastError = KickServiceError.networkFailure(err.localizedDescription)
            } else if (200..<400).contains(outStatus) {
                return (outStatus, outData)
            } else if outStatus == 403 || outStatus == 404 || outStatus == 410 {
                throw KickServiceError.httpStatus(outStatus, "Kaynak erişilemedi (\(url.path))")
            } else {
                lastError = KickServiceError.httpStatus(outStatus, "Sunucu geçici hata döndü")
            }

            if attempt + 1 < retries {
                Thread.sleep(forTimeInterval: 0.25 * Double(attempt + 1))
            }
        }
        throw lastError
    }

    // MARK: - Channel Info

    func getChannelInfo(slug: String = kKickDefaultSlug) throws -> KickChannelInfo {
        let cleanSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanSlug.isEmpty,
              let encoded = cleanSlug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw KickServiceError.invalidURL
        }
        let resp = try performRequest(
            "https://kick.com/api/v2/channels/\(encoded)",
            headers: ["Accept": "application/json"]
        )
        guard let info = Self.parseChannelInfo(data: resp.data, fallbackSlug: cleanSlug) else {
            throw KickServiceError.parseFailure("Kanal bilgisi okunamadı (\(cleanSlug)).")
        }
        return info
    }

    static func parseChannelInfo(data: Data, fallbackSlug: String = kKickDefaultSlug) -> KickChannelInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let id = (obj["id"] as? Int) ?? (fallbackSlug == kKickDefaultSlug ? kKickDefaultChannelID : 0)
        let slug = (obj["slug"] as? String) ?? fallbackSlug
        let user = obj["user"] as? [String: Any] ?? [:]
        let username = (user["username"] as? String) ?? slug.capitalized
        let profilePic = (user["profile_pic"] as? String) ?? ""
        let followers = (obj["followers_count"] as? Int) ?? (obj["followersCount"] as? Int) ?? 0
        return KickChannelInfo(
            id: id,
            slug: slug,
            username: username,
            profilePic: profilePic,
            followersCount: followers
        )
    }

    // MARK: - Channel VODs

    func getChannelVideos(channelID: Int = kKickDefaultChannelID, slug: String = kKickDefaultSlug) throws -> [KickVODItem] {
        if channelID > 0 {
            if let resp = try? performRequest(
                "https://web.kick.com/api/v1/channels/\(channelID)/videos",
                headers: ["Accept": "application/json"]
            ) {
                let parsed = Self.parseV1ChannelVideos(data: resp.data, defaultSlug: slug)
                if !parsed.isEmpty { return parsed }
            }
        }
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let resp = try performRequest(
            "https://kick.com/api/v2/channels/\(encoded)/videos",
            headers: ["Accept": "application/json"]
        )
        return Self.parseV2ChannelVideos(data: resp.data, defaultSlug: slug)
    }

    static func parseV1ChannelVideos(data: Data, defaultSlug: String = kKickDefaultSlug) -> [KickVODItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = root["data"] as? [[String: Any]] else {
            return []
        }
        var items: [KickVODItem] = []
        for raw in arr {
            guard let uuid = raw["id"] as? String, !uuid.isEmpty else { continue }
            let thumbObj = raw["thumbnail"] as? [String: Any] ?? [:]
            let thumbSrc = (thumbObj["src"] as? String) ?? (thumbObj["url"] as? String) ?? ""
            let cat = raw["category"] as? [String: Any] ?? [:]
            let catName = (cat["name"] as? String) ?? ""
            let ch = raw["channel"] as? [String: Any] ?? [:]
            let chSlug = (ch["slug"] as? String) ?? defaultSlug
            let durSec = max(0, (raw["duration"] as? Int) ?? 0)
            let views = (raw["viewer_count"] as? Int) ?? (raw["views"] as? Int) ?? 0
            let title = ((raw["title"] as? String) ?? "İsimsiz Yayın").trimmingCharacters(in: .whitespacesAndNewlines)
            let createdAt = (raw["start_time"] as? String) ?? (raw["created_at"] as? String) ?? ""
            let source = (raw["recording_url"] as? String) ?? ""

            items.append(KickVODItem(
                id: uuid,
                uuid: uuid,
                channelSlug: chSlug,
                title: title,
                createdAt: createdAt,
                durationSec: durSec,
                thumbnail: thumbSrc,
                category: catName,
                views: views,
                source: source
            ))
        }
        return items
    }

    static func parseV2ChannelVideos(data: Data, defaultSlug: String = kKickDefaultSlug) -> [KickVODItem] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var items: [KickVODItem] = []
        for raw in arr {
            let videoObj = raw["video"] as? [String: Any] ?? [:]
            let uuid = (videoObj["uuid"] as? String) ?? (raw["slug"] as? String) ?? ""
            guard !uuid.isEmpty else { continue }
            let thumbObj = raw["thumbnail"] as? [String: Any] ?? [:]
            let thumbSrc = (thumbObj["src"] as? String) ?? (thumbObj["url"] as? String) ?? ""
            let cats = raw["categories"] as? [[String: Any]] ?? []
            let catName = (cats.first?["name"] as? String) ?? ""
            let rawDur = (raw["duration"] as? Int) ?? 0
            let durSec = rawDur > 86400 ? (rawDur / 1000) : max(0, rawDur)
            let views = (raw["views"] as? Int) ?? (raw["viewer_count"] as? Int) ?? 0
            let title = ((raw["session_title"] as? String) ?? (raw["title"] as? String) ?? "İsimsiz Yayın")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let createdAt = (raw["start_time"] as? String) ?? (raw["created_at"] as? String) ?? ""
            let source = (raw["source"] as? String) ?? ""

            items.append(KickVODItem(
                id: uuid,
                uuid: uuid,
                channelSlug: defaultSlug,
                title: title,
                createdAt: createdAt,
                durationSec: durSec,
                thumbnail: thumbSrc,
                category: catName,
                views: views,
                source: source
            ))
        }
        return items
    }

    // MARK: - VOD Stream Extraction

    func extractVODStream(slug: String, uuid: String, sourceHint: String) throws -> (masterURL: String, variants: [KickVariant]) {
        var masterURL = sourceHint.contains(".m3u8") ? sourceHint : ""
        if masterURL.isEmpty {
            let encSlug = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
            let encUUID = uuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? uuid
            let pageURL = "https://kick.com/\(encSlug)/videos/\(encUUID)"
            let pageResp = try performRequest(pageURL, headers: ["Accept": "text/html,application/xhtml+xml"])
            let html = String(data: pageResp.data, encoding: .utf8) ?? ""
            masterURL = KickHLSParser.extractM3U8FromHTML(html) ?? ""
        }
        guard !masterURL.isEmpty else {
            throw KickServiceError.streamNotFound("Yayın akışı (.m3u8) sayfasından alınamadı.")
        }
        return try fetchAndParseMasterM3U8(masterURL)
    }

    func fetchAndParseMasterM3U8(_ masterURL: String) throws -> (masterURL: String, variants: [KickVariant]) {
        let mResp = try performRequest(masterURL, timeout: 12.0, retries: 3)
        guard let mText = String(data: mResp.data, encoding: .utf8), !mText.isEmpty else {
            throw KickServiceError.parseFailure("HLS master playlist okunamadı.")
        }
        let variants = KickHLSParser.parseMasterM3U8(mText, baseURL: masterURL)
        if variants.isEmpty && !mText.contains("#EXTINF") {
            throw KickServiceError.streamNotFound("Geçerli HLS video varyantı bulunamadı.")
        }
        return (masterURL, variants)
    }
}
