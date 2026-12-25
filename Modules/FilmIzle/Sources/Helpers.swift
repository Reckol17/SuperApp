import Foundation
import CommonCrypto

let kUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
let kDesktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Safari/605.1.15"
let kMaxWidth = 2560
let kMaxHeight = 1600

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

func htmlUnescapeBasic(_ text: String) -> String {
    text.replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&#x27;", with: "'")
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
