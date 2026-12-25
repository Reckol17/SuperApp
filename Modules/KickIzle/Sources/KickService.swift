import Foundation

// MARK: - Kick API & Stream Service (Ephemeral Zero-Disk Networking)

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
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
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
            req.httpMethod = method
            req.httpBody = body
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
        let bio = (user["bio"] as? String) ?? ""
        let playbackURL = (obj["playback_url"] as? String) ?? ""
        let chatroom = obj["chatroom"] as? [String: Any] ?? [:]
        let chatroomID = (chatroom["id"] as? Int) ?? 0

        let ls = obj["livestream"] as? [String: Any]
        let isLive = (ls != nil) && ((ls?["is_live"] as? Bool) ?? true)
        let liveTitle = (ls?["session_title"] as? String) ?? ""
        let liveViewers = (ls?["viewer_count"] as? Int) ?? (ls?["viewers"] as? Int) ?? 0
        var liveCat = ""
        if let cats = ls?["categories"] as? [[String: Any]], let first = cats.first {
            liveCat = (first["name"] as? String) ?? ""
        }
        var liveThumb = ""
        if let th = ls?["thumbnail"] as? [String: Any] {
            liveThumb = (th["url"] as? String) ?? (th["src"] as? String) ?? ""
        }

        return KickChannelInfo(
            id: id,
            slug: slug,
            username: username,
            profilePic: profilePic,
            followersCount: followers,
            bio: bio,
            isLive: isLive,
            playbackURL: playbackURL,
            liveTitle: liveTitle,
            liveViewers: liveViewers,
            liveCategory: liveCat,
            liveThumbnail: liveThumb,
            chatroomID: chatroomID
        )
    }

    // MARK: - Channel VODs

    func getChannelVideos(channelID: Int, slug: String = kKickDefaultSlug) throws -> [KickVODItem] {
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
            // v2 duration is in milliseconds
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

    // MARK: - Channel Clips

    func getChannelClips(slug: String) throws -> [KickClipItem] {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let resp = try performRequest(
            "https://kick.com/api/v2/channels/\(encoded)/clips",
            headers: ["Accept": "application/json"]
        )
        return Self.parseClips(data: resp.data, defaultSlug: slug)
    }

    static func parseClips(data: Data, defaultSlug: String) -> [KickClipItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = root["clips"] as? [[String: Any]] else {
            return []
        }
        var out: [KickClipItem] = []
        for raw in arr {
            guard let id = raw["id"] as? String, !id.isEmpty else { continue }
            let clipURL = (raw["clip_url"] as? String) ?? (raw["video_url"] as? String) ?? ""
            guard !clipURL.isEmpty else { continue }
            let title = ((raw["title"] as? String) ?? "Klip").trimmingCharacters(in: .whitespacesAndNewlines)
            let thumb = (raw["thumbnail_url"] as? String) ?? ""
            let dur = max(0, (raw["duration"] as? Int) ?? 0)
            let views = (raw["views"] as? Int) ?? (raw["view_count"] as? Int) ?? 0
            let createdAt = (raw["created_at"] as? String) ?? ""
            out.append(KickClipItem(
                id: id,
                title: title,
                thumbnail: thumb,
                videoURL: clipURL,
                durationSec: dur,
                views: views,
                createdAt: createdAt,
                channelSlug: defaultSlug
            ))
        }
        return out
    }

    // MARK: - Featured Live Streams & Categories

    func getFeaturedLivestreams(language: String = "tr") throws -> [KickLiveStreamItem] {
        let lang = language.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "tr"
        let resp = try performRequest(
            "https://kick.com/stream/featured-livestreams/\(lang)",
            headers: ["Accept": "application/json"]
        )
        return Self.parseFeaturedLivestreams(data: resp.data)
    }

    static func parseFeaturedLivestreams(data: Data) -> [KickLiveStreamItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = root["data"] as? [[String: Any]] else {
            return []
        }
        var out: [KickLiveStreamItem] = []
        for raw in arr {
            let id = (raw["id"] as? Int) ?? 0
            let channel = raw["channel"] as? [String: Any] ?? [:]
            let user = channel["user"] as? [String: Any] ?? [:]
            let slug = (channel["slug"] as? String) ?? ""
            guard !slug.isEmpty else { continue }
            let chID = (raw["channel_id"] as? Int) ?? (channel["id"] as? Int) ?? 0
            let username = (user["username"] as? String) ?? slug
            let pic = (user["profilepic"] as? String) ?? (user["profile_pic"] as? String) ?? ""
            let title = ((raw["session_title"] as? String) ?? "Canlı Yayın").trimmingCharacters(in: .whitespacesAndNewlines)
            let viewers = (raw["viewer_count"] as? Int) ?? (raw["viewers"] as? Int) ?? 0
            let language = (raw["language"] as? String) ?? ""
            let thumbObj = raw["thumbnail"] as? [String: Any] ?? [:]
            var thumb = (thumbObj["src"] as? String) ?? (thumbObj["url"] as? String) ?? ""
            if thumb.isEmpty, let srcset = thumbObj["srcset"] as? String {
                thumb = srcset.components(separatedBy: " ").first ?? ""
            }
            let cats = raw["categories"] as? [[String: Any]] ?? []
            let catName = (cats.first?["name"] as? String) ?? ""
            let catSlug = (cats.first?["slug"] as? String) ?? ""
            let chatroom = channel["chatroom"] as? [String: Any] ?? [:]
            let chatroomID = (chatroom["id"] as? Int) ?? 0

            out.append(KickLiveStreamItem(
                id: id == 0 ? chID : id,
                channelID: chID,
                slug: slug,
                username: username,
                profilePic: pic,
                title: title,
                thumbnail: thumb,
                category: catName,
                categorySlug: catSlug,
                viewers: viewers,
                language: language,
                chatroomID: chatroomID
            ))
        }
        return out
    }

    func getCategories(limit: Int = 24) throws -> [KickCategoryItem] {
        let resp = try performRequest(
            "https://kick.com/api/v1/subcategories?limit=\(limit)",
            headers: ["Accept": "application/json"]
        )
        return Self.parseCategories(data: resp.data)
    }

    static func parseCategories(data: Data) -> [KickCategoryItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = root["data"] as? [[String: Any]] else {
            return []
        }
        var out: [KickCategoryItem] = []
        for raw in arr {
            guard let id = raw["id"] as? Int,
                  let name = raw["name"] as? String,
                  let slug = raw["slug"] as? String else { continue }
            let viewers = (raw["viewers"] as? Int) ?? 0
            let banner = raw["banner"] as? [String: Any] ?? [:]
            let thumb = (banner["src"] as? String) ?? (banner["url"] as? String) ?? ""
            out.append(KickCategoryItem(id: id, name: name, slug: slug, viewers: viewers, thumbnail: thumb))
        }
        return out
    }

    // MARK: - Search

    func search(query: String) throws -> KickSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let q = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return KickSearchResult(channels: [], livestreams: [], categories: [])
        }
        let resp = try performRequest(
            "https://kick.com/api/search?searched_word=\(q)",
            headers: ["Accept": "application/json"]
        )
        return Self.parseSearchResult(data: resp.data)
    }

    static func parseSearchResult(data: Data) -> KickSearchResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return KickSearchResult(channels: [], livestreams: [], categories: [])
        }

        var channels: [KickChannelInfo] = []
        if let rawChs = root["channels"] as? [[String: Any]] {
            for raw in rawChs {
                guard let slug = raw["slug"] as? String, !slug.isEmpty else { continue }
                let id = (raw["id"] as? Int) ?? 0
                let user = raw["user"] as? [String: Any] ?? [:]
                let username = (user["username"] as? String) ?? (raw["username"] as? String) ?? slug
                let pic = (user["profile_pic"] as? String) ?? (user["profilePic"] as? String) ?? ""
                let followers = (raw["followersCount"] as? Int) ?? (raw["followers_count"] as? Int) ?? 0
                let isLive = (raw["is_live"] as? Bool) ?? (raw["livestream"] != nil && !(raw["livestream"] is NSNull))
                let pb = (raw["playback_url"] as? String) ?? ""
                channels.append(KickChannelInfo(
                    id: id,
                    slug: slug,
                    username: username,
                    profilePic: pic,
                    followersCount: followers,
                    bio: "",
                    isLive: isLive,
                    playbackURL: pb,
                    liveTitle: "",
                    liveViewers: 0,
                    liveCategory: "",
                    liveThumbnail: "",
                    chatroomID: 0
                ))
            }
        }

        var categories: [KickCategoryItem] = []
        if let rawCats = root["categories"] as? [[String: Any]] {
            for raw in rawCats {
                guard let id = raw["id"] as? Int,
                      let name = raw["name"] as? String,
                      let slug = raw["slug"] as? String else { continue }
                categories.append(KickCategoryItem(
                    id: id,
                    name: name,
                    slug: slug,
                    viewers: (raw["viewers"] as? Int) ?? 0,
                    thumbnail: ""
                ))
            }
        }

        var livestreams: [KickLiveStreamItem] = []
        if let rawLives = root["livestreams"] as? [[String: Any]] {
            for raw in rawLives {
                let channel = raw["channel"] as? [String: Any] ?? [:]
                let slug = (channel["slug"] as? String) ?? ""
                guard !slug.isEmpty else { continue }
                let id = (raw["id"] as? Int) ?? 0
                let chID = (raw["channel_id"] as? Int) ?? (channel["id"] as? Int) ?? 0
                let user = channel["user"] as? [String: Any] ?? [:]
                let username = (user["username"] as? String) ?? slug
                let title = (raw["session_title"] as? String) ?? "Canlı Yayın"
                let viewers = (raw["viewer_count"] as? Int) ?? (raw["viewers"] as? Int) ?? 0
                let thumbObj = raw["thumbnail"] as? [String: Any] ?? [:]
                let thumb = (thumbObj["src"] as? String) ?? (thumbObj["url"] as? String) ?? ""
                livestreams.append(KickLiveStreamItem(
                    id: id == 0 ? chID : id,
                    channelID: chID,
                    slug: slug,
                    username: username,
                    profilePic: (user["profile_pic"] as? String) ?? "",
                    title: title,
                    thumbnail: thumb,
                    category: "",
                    categorySlug: "",
                    viewers: viewers,
                    language: (raw["language"] as? String) ?? "",
                    chatroomID: 0
                ))
            }
        }

        return KickSearchResult(channels: channels, livestreams: livestreams, categories: categories)
    }

    // MARK: - Stream Extraction (VOD + Live + Clip)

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

    func extractLiveStream(playbackURL: String) throws -> (masterURL: String, variants: [KickVariant]) {
        guard !playbackURL.isEmpty else {
            throw KickServiceError.streamNotFound("Canlı yayın akış adresi bulunamadı.")
        }
        return try fetchAndParseMasterM3U8(playbackURL)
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

    // MARK: - Live Chat REST & Realtime Handshake

    func fetchRecentChatMessages(channelID: Int) throws -> [KickChatMessage] {
        guard channelID > 0 else { return [] }
        let resp = try performRequest(
            "https://kick.com/api/v2/channels/\(channelID)/messages",
            headers: ["Accept": "application/json"],
            timeout: 10.0,
            retries: 1
        )
        return Self.parseChatMessages(data: resp.data)
    }

    static func parseChatMessages(data: Data) -> [KickChatMessage] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let arr = dataObj["messages"] as? [[String: Any]] else {
            return []
        }
        var out: [KickChatMessage] = []
        for raw in arr {
            if let msg = parseSingleChatObject(raw) {
                out.append(msg)
            }
        }
        return out.reversed()
    }

    static func parseSingleChatObject(_ raw: [String: Any]) -> KickChatMessage? {
        guard let id = raw["id"] as? String, !id.isEmpty,
              let content = raw["content"] as? String else { return nil }
        let sender = raw["sender"] as? [String: Any] ?? [:]
        let username = (sender["username"] as? String) ?? "Kullanıcı"
        let identity = sender["identity"] as? [String: Any] ?? [:]
        let colorHex = (identity["color"] as? String) ?? "#53fc18"
        let badgesArr = identity["badges"] as? [[String: Any]] ?? []
        let badges = badgesArr.compactMap { ($0["text"] as? String) ?? ($0["type"] as? String) }
        let createdAt = (raw["created_at"] as? String) ?? ""
        return KickChatMessage(
            id: id,
            username: username,
            colorHex: colorHex,
            content: content,
            badges: badges,
            createdAt: createdAt,
            segments: KickChatMessage.parseSegments(content)
        )
    }

    func fetchRealtimeChatConnection(channelID: Int) throws -> (wsURL: String, token: String) {
        let clientID = UUID().uuidString.lowercased()
        let connPayload: [String: Any] = [
            "client": ["id": clientID, "type": "web"],
            "capabilities": [
                "accepted_providers": [
                    ["provider": "pusher"],
                    ["provider": "centrifugo"]
                ]
            ]
        ]
        let connBody = try JSONSerialization.data(withJSONObject: connPayload)
        let connResp = try performRequest(
            "https://web.kick.com/api/v1/realtime/channels/\(channelID)/chat/connection",
            method: "POST",
            headers: ["Accept": "application/json", "Content-Type": "application/json"],
            body: connBody,
            timeout: 10.0,
            retries: 1
        )
        var wsURL = "wss://realtime.us-east-1.platform.kick.com/connection/websocket"
        if let root = try? JSONSerialization.jsonObject(with: connResp.data) as? [String: Any],
           let dataObj = root["data"] as? [String: Any],
           let conns = dataObj["connections"] as? [[String: Any]],
           let first = conns.first,
           let creds = first["credentials"] as? [String: Any],
           let urlStr = creds["url"] as? String, !urlStr.isEmpty {
            wsURL = urlStr
        }

        let authBody = try JSONSerialization.data(withJSONObject: ["client_id": clientID])
        let authResp = try performRequest(
            "https://web.kick.com/api/v1/realtime/auth/connection",
            method: "POST",
            headers: ["Accept": "application/json", "Content-Type": "application/json"],
            body: authBody,
            timeout: 10.0,
            retries: 1
        )
        var token = ""
        if let root = try? JSONSerialization.jsonObject(with: authResp.data) as? [String: Any],
           let dataObj = root["data"] as? [String: Any],
           let tok = dataObj["token"] as? String {
            token = tok
        }
        return (wsURL, token)
    }
}
