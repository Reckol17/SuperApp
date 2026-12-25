import Foundation
import SwiftUI

// MARK: - Constants & Theme

let kKickUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
let kKickDefaultSlug = "hype"
let kKickDefaultChannelID = 24783370

enum KickTheme {
    static let bg = Color(red: 0.043, green: 0.055, blue: 0.059)         // #0b0e0f
    static let panel = Color(red: 0.078, green: 0.094, blue: 0.106)     // #14181b
    static let card = Color(red: 0.098, green: 0.114, blue: 0.129)      // #191d21
    static let kickGreen = Color(red: 0.325, green: 0.988, blue: 0.094) // #53fc18
    static let muted = Color(red: 0.596, green: 0.635, blue: 0.678)     // #98a2ad
    static let warn = Color(red: 0.961, green: 0.620, blue: 0.043)      // #f59e0b
}

// MARK: - Low-Level Helpers

func kickBase64URLEncode(_ text: String) -> String {
    guard let data = text.data(using: .utf8) else { return "" }
    return data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func kickBase64URLDecode(_ encoded: String) -> String? {
    var b64 = encoded
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let rem = b64.count % 4
    if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
    guard let data = Data(base64Encoded: b64) else { return nil }
    return String(data: data, encoding: .utf8)
}

func kickIsPrivateOrLocalHost(_ host: String) -> Bool {
    let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if h.isEmpty || h == "localhost" || h == "127.0.0.1" || h == "0.0.0.0" || h == "::1" {
        return true
    }
    if h.hasPrefix("127.") || h.hasPrefix("10.") || h.hasPrefix("192.168.") || h.hasPrefix("169.254.") {
        return true
    }
    if h.hasPrefix("172.") {
        let parts = h.split(separator: ".")
        if parts.count >= 2, let oct = Int(parts[1]), oct >= 16 && oct <= 31 {
            return true
        }
    }
    return false
}

func kickAbsURL(_ raw: String, base: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
        return trimmed
    }
    if let baseURL = URL(string: base), let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
        return resolved.absoluteString
    }
    return trimmed
}

func kickFirstRegexMatch(_ pattern: String, in text: String, group: Int = 1) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
    let ns = text as NSString
    let range = NSRange(location: 0, length: ns.length)
    guard let m = re.firstMatch(in: text, options: [], range: range), m.numberOfRanges > group else {
        return nil
    }
    let gr = m.range(at: group)
    guard gr.location != NSNotFound else { return nil }
    return ns.substring(with: gr)
}

func kickAllRegexMatches(_ pattern: String, in text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
    let ns = text as NSString
    let range = NSRange(location: 0, length: ns.length)
    return re.matches(in: text, options: [], range: range).compactMap { m in
        guard m.range.location != NSNotFound else { return nil }
        return ns.substring(with: m.range)
    }
}

func kickFormatClock(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let sec = max(0, Int(seconds))
    let h = sec / 3600
    let m = (sec % 3600) / 60
    let s = sec % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%d:%02d", m, s)
}

func kickFormatDuration(_ seconds: Int) -> String {
    let sec = max(0, seconds)
    let h = sec / 3600
    let m = (sec % 3600) / 60
    let s = sec % 60
    if h > 0 {
        return String(format: "%ds %02ddk", h, m)
    }
    return String(format: "%d:%02d", m, s)
}

func kickFormatViews(_ n: Int) -> String {
    if n >= 1_000_000 {
        return String(format: "%.1fM", Double(n) / 1_000_000.0)
    }
    if n >= 1_000 {
        return String(format: "%.1fB", Double(n) / 1_000.0)
    }
    return "\(n)"
}

func kickFormatDate(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }

    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var date = iso.date(from: trimmed)
    if date == nil {
        let iso2 = ISO8601DateFormatter()
        iso2.formatOptions = [.withInternetDateTime]
        date = iso2.date(from: trimmed)
    }
    if date == nil {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        date = df.date(from: trimmed)
    }
    guard let d = date else { return trimmed }
    let out = DateFormatter()
    out.locale = Locale(identifier: "tr_TR")
    out.dateFormat = "dd MMM yyyy • HH:mm"
    return out.string(from: d)
}

// MARK: - Domain Models

struct KickChannelInfo: Identifiable, Hashable {
    let id: Int
    let slug: String
    let username: String
    let profilePic: String
    let followersCount: Int
    let bio: String
    let isLive: Bool
    let playbackURL: String
    let liveTitle: String
    let liveViewers: Int
    let liveCategory: String
    let liveThumbnail: String
    let chatroomID: Int
}

struct KickVODItem: Identifiable, Hashable {
    let id: String
    let uuid: String
    let channelSlug: String
    let title: String
    let createdAt: String
    let durationSec: Int
    let thumbnail: String
    let category: String
    let views: Int
    let source: String
}

struct KickLiveStreamItem: Identifiable, Hashable {
    let id: Int
    let channelID: Int
    let slug: String
    let username: String
    let profilePic: String
    let title: String
    let thumbnail: String
    let category: String
    let categorySlug: String
    let viewers: Int
    let language: String
    let chatroomID: Int
}

struct KickCategoryItem: Identifiable, Hashable {
    let id: Int
    let name: String
    let slug: String
    let viewers: Int
    let thumbnail: String
}

struct KickClipItem: Identifiable, Hashable {
    let id: String
    let title: String
    let thumbnail: String
    let videoURL: String
    let durationSec: Int
    let views: Int
    let createdAt: String
    let channelSlug: String
}

struct KickFavoriteChannel: Identifiable, Codable, Hashable {
    var id: String { slug }
    let slug: String
    let username: String
    let channelID: Int
    let profilePic: String
}

struct KickSearchResult {
    let channels: [KickChannelInfo]
    let livestreams: [KickLiveStreamItem]
    let categories: [KickCategoryItem]
}

struct KickVariant: Identifiable, Hashable {
    var id: String { "\(label)_\(bandwidth)_\(url)" }
    let label: String
    let resolution: String
    let height: Int
    let bandwidth: Int
    let url: String
}

struct KickStreamResult: Identifiable {
    let id = UUID()
    let uuid: String
    let channelSlug: String
    let channelID: Int
    let chatroomID: Int
    let title: String
    let isLive: Bool
    let masterURL: String
    let proxyURL: URL
    let sessionID: String
    let variants: [KickVariant]
    let chosenLabel: String
    let meta: [String: Any]
}

struct KickWatchHistoryEntry: Identifiable, Hashable {
    var id: String { uuid }
    let uuid: String
    let channelSlug: String
    let title: String
    let thumbnail: String
    let createdAt: String
    let category: String
    let position: Int
    let duration: Int
    let views: Int
    let updatedAt: Int
}

enum KickChatSegment: Hashable {
    case text(String)
    case emote(id: String, name: String)
}

struct KickChatMessage: Identifiable, Hashable {
    let id: String
    let username: String
    let colorHex: String
    let content: String
    let badges: [String]
    let createdAt: String
    let segments: [KickChatSegment]

    static func parseSegments(_ content: String) -> [KickChatSegment] {
        guard content.contains("[emote:") else {
            return [.text(content)]
        }
        guard let re = try? NSRegularExpression(pattern: #"\[emote:(\d+):([^\]]+)\]"#) else {
            return [.text(content)]
        }
        let ns = content as NSString
        let matches = re.matches(in: content, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return [.text(content)] }

        var out: [KickChatSegment] = []
        var cursor = 0
        for m in matches {
            let full = m.range(at: 0)
            if full.location > cursor {
                let piece = ns.substring(with: NSRange(location: cursor, length: full.location - cursor))
                if !piece.isEmpty { out.append(.text(piece)) }
            }
            let eid = ns.substring(with: m.range(at: 1))
            let ename = ns.substring(with: m.range(at: 2))
            out.append(.emote(id: eid, name: ename))
            cursor = full.location + full.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor)
            if !tail.isEmpty { out.append(.text(tail)) }
        }
        return out
    }
}

extension Color {
    init(kickHex: String, fallback: Color = KickTheme.kickGreen) {
        let hex = kickHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard hex.count == 6, let intVal = UInt64(hex, radix: 16) else {
            self = fallback
            return
        }
        let r = Double((intVal >> 16) & 0xFF) / 255.0
        let g = Double((intVal >> 8) & 0xFF) / 255.0
        let b = Double(intVal & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - HLS Parsing Helpers (Pure & Testable)

enum KickHLSParser {
    static func parseMasterM3U8(_ text: String, baseURL: String) -> [KickVariant] {
        var variants: [KickVariant] = []
        let lines = text.components(separatedBy: .newlines)
        for i in 0..<lines.count {
            let s = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("#EXT-X-STREAM-INF:") {
                let res = kickFirstRegexMatch(#"RESOLUTION=(\d+x\d+)"#, in: s) ?? ""
                let bwStr = kickFirstRegexMatch(#"BANDWIDTH=(\d+)"#, in: s) ?? "0"
                let vidLabel = kickFirstRegexMatch(#"VIDEO="([^"]+)""#, in: s)
                var uri = ""
                for j in (i + 1)..<lines.count {
                    let cand = lines[j].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cand.isEmpty && !cand.hasPrefix("#") {
                        uri = cand
                        break
                    }
                }
                if !uri.isEmpty {
                    let absUri = kickAbsURL(uri, base: baseURL)
                    let parts = res.split(separator: "x")
                    let hPx = parts.count == 2 ? (Int(parts[1]) ?? 0) : 0
                    let bw = Int(bwStr) ?? 0
                    let label = vidLabel ?? (hPx > 0 ? "\(hPx)p" : "Oto")
                    variants.append(KickVariant(label: label, resolution: res, height: hPx, bandwidth: bw, url: absUri))
                }
            }
        }
        variants.sort { ($0.height, $0.bandwidth) > ($1.height, $1.bandwidth) }
        return variants
    }

    static func chooseVariant(from variants: [KickVariant], preferredQuality: String) -> KickVariant? {
        let q = preferredQuality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty || q == "auto" {
            return variants.first
        }
        if let exact = variants.first(where: { $0.label.lowercased().contains(q) }) {
            return exact
        }
        let targetHeight = Int(q.components(separatedBy: CharacterSet.decimalDigits.inverted).first ?? "") ?? 0
        if targetHeight > 0 {
            if let heightHit = variants.first(where: { $0.height == targetHeight }) {
                return heightHit
            }
            if let closest = variants.min(by: { abs($0.height - targetHeight) < abs($1.height - targetHeight) }) {
                return closest
            }
        }
        return variants.first
    }

    static func extractM3U8FromHTML(_ html: String) -> String? {
        let normalized = html.replacingOccurrences(of: "\\/", with: "/")
        let matches = kickAllRegexMatches(#"https?://[^\s"'\\<>]+\.m3u8[^\s"'\\<>]*"#, in: normalized)
        for m in matches {
            if m.contains("stream.kick.com") || m.contains("master.m3u8") || m.contains("live-video.net") {
                return m
            }
        }
        return matches.first
    }
}

// MARK: - KickWatchHistoryStore (Compatible with Mac/Windows UserDefaults Schema)

final class KickWatchHistoryStore {
    static let shared = KickWatchHistoryStore()

    private let lock = NSLock()
    private let histKey = "KickIzle.WatchHistory.v1"
    private let qualityKey = "KickIzle.PreferredQuality.v1"
    private let syncCodeKey = "KickIzle.SyncCode.v1"
    private let favoritesKey = "KickIzle.FavoriteChannels.v1"

    static let qualityOptions: [(value: String, label: String)] = [
        ("1080p60", "1080p60 (Ham)"),
        ("720p60", "720p60 (Hafif)"),
        ("480p", "480p (Tasarruf)"),
        ("auto", "Otomatik")
    ]

    private init() {}

    func saveProgress(watchKey: String, position: Int, duration: Int, meta: [String: Any]? = nil) {
        guard !watchKey.isEmpty else { return }
        lock.lock()
        var all = UserDefaults.standard.dictionary(forKey: histKey) as? [String: [String: Any]] ?? [:]
        var entry = all[watchKey] ?? [:]
        entry["watch_key"] = watchKey
        entry["uuid"] = watchKey
        entry["position"] = max(0, position)
        entry.removeValue(forKey: "deleted_at")
        if duration > 0 {
            entry["duration"] = duration
        }
        entry["updated_at"] = Int(Date().timeIntervalSince1970)
        if let m = meta {
            for (k, v) in m {
                entry[k] = v
            }
        }
        all[watchKey] = entry
        UserDefaults.standard.set(all, forKey: histKey)
        lock.unlock()
        KickCloudSyncService.shared.triggerPush()
    }

    @discardableResult
    func mergeHistory(_ remoteHist: [String: [String: Any]]) -> Bool {
        lock.lock()
        var all = UserDefaults.standard.dictionary(forKey: histKey) as? [String: [String: Any]] ?? [:]
        var changed = false
        for (k, rv) in remoteHist {
            guard !k.isEmpty else { continue }
            let rUpd = rv["updated_at"] as? Int ?? 0
            let rPos = rv["position"] as? Int ?? 0
            let lv = all[k]
            let lUpd = lv?["updated_at"] as? Int ?? -1
            if rUpd > lUpd && rPos >= 0 {
                var merged = lv ?? [:]
                for (mk, mv) in rv {
                    merged[mk] = mv
                }
                merged["watch_key"] = k
                if merged["uuid"] == nil { merged["uuid"] = k }
                all[k] = merged
                changed = true
            }
        }
        if changed {
            UserDefaults.standard.set(all, forKey: histKey)
        }
        lock.unlock()
        return changed
    }

    func getRawHistory(includeDeleted: Bool = false) -> [String: [String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        let all = UserDefaults.standard.dictionary(forKey: histKey) as? [String: [String: Any]] ?? [:]
        if includeDeleted { return all }
        var filtered: [String: [String: Any]] = [:]
        for (k, v) in all where v["deleted_at"] == nil {
            filtered[k] = v
        }
        return filtered
    }

    func getResumeEntries(limit: Int = 6) -> [KickWatchHistoryEntry] {
        let hist = getRawHistory(includeDeleted: false)
        var list: [KickWatchHistoryEntry] = []
        for (k, v) in hist {
            let pos = v["position"] as? Int ?? 0
            let dur = v["duration"] as? Int ?? 0
            guard pos >= 10 else { continue }
            if dur > 60 && pos >= Int(Double(dur) * 0.96) { continue }
            list.append(KickWatchHistoryEntry(
                uuid: (v["uuid"] as? String) ?? k,
                channelSlug: (v["channel_slug"] as? String) ?? kKickDefaultSlug,
                title: (v["title"] as? String) ?? "Hype Yayın",
                thumbnail: (v["thumbnail"] as? String) ?? "",
                createdAt: (v["created_at"] as? String) ?? "",
                category: (v["category"] as? String) ?? "",
                position: pos,
                duration: dur,
                views: (v["views"] as? Int) ?? 0,
                updatedAt: (v["updated_at"] as? Int) ?? 0
            ))
        }
        return Array(list.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
    }

    func entryFor(watchKey: String) -> (position: Int, duration: Int)? {
        let hist = getRawHistory(includeDeleted: false)
        guard let v = hist[watchKey] else { return nil }
        return (v["position"] as? Int ?? 0, v["duration"] as? Int ?? 0)
    }

    func getResumeSeconds(watchKey: String) -> Int {
        guard let item = entryFor(watchKey: watchKey) else { return 0 }
        if item.position < 10 { return 0 }
        if item.duration > 60 && item.position >= Int(Double(item.duration) * 0.96) { return 0 }
        return item.position
    }

    func clearItem(watchKey: String) {
        guard !watchKey.isEmpty else { return }
        lock.lock()
        var all = UserDefaults.standard.dictionary(forKey: histKey) as? [String: [String: Any]] ?? [:]
        let prev = all[watchKey] ?? [:]
        let now = Int(Date().timeIntervalSince1970)
        all[watchKey] = [
            "watch_key": watchKey,
            "uuid": prev["uuid"] as? String ?? watchKey,
            "position": 0,
            "duration": prev["duration"] as? Int ?? 0,
            "deleted_at": now,
            "updated_at": now
        ]
        UserDefaults.standard.set(all, forKey: histKey)
        lock.unlock()
        KickCloudSyncService.shared.triggerPush()
    }

    func getPreferredQuality() -> String {
        lock.lock()
        defer { lock.unlock() }
        return UserDefaults.standard.string(forKey: qualityKey) ?? "1080p60"
    }

    func setPreferredQuality(_ q: String) {
        lock.lock()
        defer { lock.unlock() }
        UserDefaults.standard.set(q, forKey: qualityKey)
    }

    func getSyncCode() -> String {
        lock.lock()
        defer { lock.unlock() }
        return UserDefaults.standard.string(forKey: syncCodeKey) ?? ""
    }

    @discardableResult
    func setSyncCode(_ code: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let filtered = String(
            code.trimmingCharacters(in: .whitespacesAndNewlines)
                .unicodeScalars
                .filter { allowed.contains($0) }
                .prefix(48)
        )
        lock.lock()
        UserDefaults.standard.set(filtered, forKey: syncCodeKey)
        lock.unlock()
        KickCloudSyncService.shared.onCodeChanged()
        return filtered
    }

    // MARK: Favorite Channels

    func getFavorites() -> [KickFavoriteChannel] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = UserDefaults.standard.data(forKey: favoritesKey),
              let decoded = try? JSONDecoder().decode([KickFavoriteChannel].self, from: data) else {
            return [
                KickFavoriteChannel(slug: "hype", username: "Hype", channelID: kKickDefaultChannelID, profilePic: "")
            ]
        }
        return decoded
    }

    func isFavorite(slug: String) -> Bool {
        let lower = slug.lowercased()
        return getFavorites().contains { $0.slug.lowercased() == lower }
    }

    func toggleFavorite(_ channel: KickFavoriteChannel) {
        lock.lock()
        var current: [KickFavoriteChannel]
        if let data = UserDefaults.standard.data(forKey: favoritesKey),
           let decoded = try? JSONDecoder().decode([KickFavoriteChannel].self, from: data) {
            current = decoded
        } else {
            current = [KickFavoriteChannel(slug: "hype", username: "Hype", channelID: kKickDefaultChannelID, profilePic: "")]
        }
        let lower = channel.slug.lowercased()
        if let idx = current.firstIndex(where: { $0.slug.lowercased() == lower }) {
            current.remove(at: idx)
        } else {
            current.insert(channel, at: 0)
        }
        if let encoded = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(encoded, forKey: favoritesKey)
        }
        lock.unlock()
    }
}

// MARK: - KickCloudSyncService (ntfy.sh — Exact Mac/Windows Protocol, Clean On/Off)

final class KickCloudSyncService {
    static let shared = KickCloudSyncService()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.reckol17.superapp.kickizle.cloudsync", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var activeSession: URLSession?
    private var running = false
    private var dirty = false
    private var lastPushTs: TimeInterval = 0
    private var lastEventId: String?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private init() {}

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 10.0
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: cfg)
        activeSession = session

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 10, repeating: 12.0)
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = t
        lock.unlock()

        t.resume()
        queue.async { [weak self] in
            self?.pullNow()
        }
    }

    func stop() {
        lock.lock()
        running = false
        let t = timer
        timer = nil
        let s = activeSession
        activeSession = nil
        lock.unlock()

        t?.cancel()
        s?.invalidateAndCancel()
    }

    func triggerPush() {
        lock.lock()
        dirty = true
        let active = running
        lock.unlock()
        guard active else { return }
        queue.async { [weak self] in
            self?.pushIfDue(force: false)
        }
    }

    func onCodeChanged() {
        lock.lock()
        lastPushTs = 0
        lastEventId = nil
        dirty = true
        let active = running
        lock.unlock()
        guard active else { return }
        queue.async { [weak self] in
            self?.pullNow()
            self?.pushIfDue(force: true)
        }
    }

    func syncNow(completion: ((Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let pulled = self.pullNow()
            let pushed = self.pushNow()
            DispatchQueue.main.async {
                completion?(pulled || pushed)
            }
        }
    }

    private func tick() {
        guard isRunning else { return }
        pushIfDue(force: false)
        _ = pullNow()
    }

    private func topicFor(_ code: String) -> String {
        "kickizle-hype-\(code)"
    }

    private func getSession() -> URLSession? {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return nil }
        return activeSession
    }

    @discardableResult
    func pullNow() -> Bool {
        guard let session = getSession() else { return false }
        let code = KickWatchHistoryStore.shared.getSyncCode()
        guard code.count >= 4 else { return false }

        lock.lock()
        let sinceVal = lastEventId ?? "12h"
        lock.unlock()

        guard let enc = topicFor(code).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let sinceEnc = sinceVal.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://ntfy.sh/\(enc)/json?poll=1&since=\(sinceEnc)") else {
            return false
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 8.0)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue(kKickUserAgent, forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        let task = session.dataTask(with: req) { data, _, _ in
            outData = data
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 9.0)

        guard let d = outData, let raw = String(data: d, encoding: .utf8) else { return false }
        var mergedAny = false
        for line in raw.components(separatedBy: .newlines) {
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty { continue }
            guard let ld = s.data(using: .utf8),
                  let ev = try? JSONSerialization.jsonObject(with: ld) as? [String: Any] else { continue }
            if let evId = ev["id"] as? String, !evId.isEmpty {
                lock.lock()
                lastEventId = evId
                lock.unlock()
            }
            guard let msgStr = ev["message"] as? String,
                  let md = msgStr.data(using: .utf8),
                  let payload = try? JSONSerialization.jsonObject(with: md) as? [String: Any],
                  (payload["app"] as? String) == "kickizle",
                  let h = payload["history"] as? [String: [String: Any]] else { continue }
            if KickWatchHistoryStore.shared.mergeHistory(h) {
                mergedAny = true
            }
        }
        return mergedAny
    }

    private func pushIfDue(force: Bool) {
        lock.lock()
        let isDirty = dirty
        let elapsed = Date().timeIntervalSince1970 - lastPushTs
        lock.unlock()
        if isDirty && (force || elapsed >= 10.0) {
            _ = pushNow()
        }
    }

    @discardableResult
    func pushNow() -> Bool {
        guard let session = getSession() else { return false }
        let code = KickWatchHistoryStore.shared.getSyncCode()
        guard code.count >= 4,
              let enc = topicFor(code).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://ntfy.sh/\(enc)") else { return false }

        let hist = KickWatchHistoryStore.shared.getRawHistory(includeDeleted: true)
        if hist.isEmpty {
            lock.lock()
            dirty = false
            lock.unlock()
            return false
        }

        let sorted = hist.values.sorted {
            ($0["updated_at"] as? Int ?? 0) > ($1["updated_at"] as? Int ?? 0)
        }.prefix(10)

        var orderedIds: [String] = []
        var compact: [String: [String: Any]] = [:]
        for it in sorted {
            guard let uid = it["uuid"] as? String, !uid.isEmpty else { continue }
            var entry: [String: Any] = [
                "uuid": uid,
                "position": it["position"] as? Int ?? 0,
                "duration": it["duration"] as? Int ?? 0,
                "updated_at": it["updated_at"] as? Int ?? 0,
                "title": String((it["title"] as? String ?? "").prefix(90)),
                "thumbnail": it["thumbnail"] as? String ?? "",
                "created_at": it["created_at"] as? String ?? "",
                "category": String((it["category"] as? String ?? "").prefix(40))
            ]
            if let delAt = it["deleted_at"] as? Int {
                entry["deleted_at"] = delAt
            }
            orderedIds.append(uid)
            compact[uid] = entry
        }

        var bodyData = try? JSONSerialization.data(withJSONObject: ["app": "kickizle", "history": compact], options: [])
        if let bd = bodyData, bd.count > 3500 {
            for k in compact.keys {
                compact[k]?.removeValue(forKey: "thumbnail")
            }
            bodyData = try? JSONSerialization.data(withJSONObject: ["app": "kickizle", "history": compact], options: [])
        }
        while let bd = bodyData, bd.count > 3500, let oldestId = orderedIds.popLast() {
            compact.removeValue(forKey: oldestId)
            if compact.isEmpty {
                bodyData = nil
                break
            }
            bodyData = try? JSONSerialization.data(withJSONObject: ["app": "kickizle", "history": compact], options: [])
        }
        guard let finalBody = bodyData, finalBody.count <= 3500 else { return false }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(kKickUserAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = finalBody

        let sem = DispatchSemaphore(value: 0)
        var ok = false
        let task = session.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                ok = true
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 9.0)
        if ok {
            lock.lock()
            lastPushTs = Date().timeIntervalSince1970
            dirty = false
            lock.unlock()
        }
        return ok
    }
}
