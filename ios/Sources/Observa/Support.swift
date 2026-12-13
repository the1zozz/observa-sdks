import CommonCrypto
import Foundation

let maxMessage = 1_000
let maxStack = 16 * 1024
private let maxTagLength = 100
private let maxDepth = 20

/// The app's data as JSON values: strings, numbers, booleans, null, arrays and dictionaries as themselves; dates as ISO
/// 8601 text; anything else by its description, so a value the SDK doesn't know never breaks a call. NaN and infinity,
/// which JSON can't hold, become text.
func jsonValue(_ value: Any?, depth: Int = 0) -> Any {
    guard let value = value else { return NSNull() }
    if depth > maxDepth { return String(describing: value) }
    // An Optional inside Any: unwrap it, or it prints as "Optional(…)".
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
        guard let inner = mirror.children.first?.value else { return NSNull() }
        return jsonValue(inner, depth: depth + 1)
    }
    switch value {
    case is NSNull: return NSNull()
    case let v as String: return v
    case let v as Bool: return v
    case let v as Int: return v
    case let v as Double: return v.isFinite ? v : String(v)
    case let v as Float: return v.isFinite ? Double(v) : String(v)
    case let v as NSNumber: return v.doubleValue.isFinite ? v : v.stringValue
    case let v as Date: return iso(v)
    case let v as URL: return v.absoluteString
    case let v as [String: Any?]:
        return v.mapValues { jsonValue($0, depth: depth + 1) }
    case let v as [AnyHashable: Any]:
        var out: [String: Any] = [:]
        for (k, item) in v { out[String(describing: k.base)] = jsonValue(item, depth: depth + 1) }
        return out
    case let v as [Any?]:
        return v.map { jsonValue($0, depth: depth + 1) }
    default:
        return String(describing: value)
    }
}

func jsonObject(_ map: [String: Any?]) -> [String: Any] {
    map.mapValues { jsonValue($0) }
}

func jsonData(_ value: Any) -> Data? {
    guard JSONSerialization.isValidJSONObject(value) else { return nil }
    return try? JSONSerialization.data(withJSONObject: value, options: [])
}

func jsonText(_ value: Any) -> String? {
    jsonData(value).flatMap { String(data: $0, encoding: .utf8) }
}

func parseObject(_ text: String?) -> [String: Any]? {
    guard let data = text?.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
}

private let isoFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()
private let isoLock = NSLock()

func iso(_ date: Date) -> String {
    isoLock.lock()
    defer { isoLock.unlock() }
    return isoFormatter.string(from: date)
}

func uuid() -> String { UUID().uuidString.lowercased() }

/// Text cut to `max` characters.
func truncate(_ text: String?, _ max: Int) -> String? {
    guard let text = text, text.count > max else { return text }
    return String(text.prefix(max - 1)) + "…"
}

/// The same for the same failure at the same place, as the other SDKs do it: SHA-256 of "kind\nwhere", 16 hex characters.
func fingerprint(_ kind: String, _ location: String) -> String {
    let data = Array("\(kind)\n\(location)".utf8)
    var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    _ = data.withUnsafeBufferPointer { CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash) }
    return hash.prefix(8).map { String(format: "%02x", $0) }.joined()
}

/// The function names of the top five frames of `Thread.callStackSymbols`, without the addresses and offsets that change
/// with every build: "3   MyApp   0x0000000102f1c8a0 $s5MyApp4mainyyF + 123" is "$s5MyApp4mainyyF".
func topFrames(_ stack: [String], skipping prefixes: [String] = []) -> String {
    var frames: [String] = []
    for line in stack {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 4, parts[2].hasPrefix("0x") else { continue }
        let symbol = parts[3...].joined(separator: " ").components(separatedBy: " + ").first ?? ""
        if prefixes.contains(where: { symbol.hasPrefix($0) }) { continue }
        frames.append(symbol)
        if frames.count >= 5 { break }
    }
    return frames.joined(separator: "\n")
}

private let utm: [(String, String)] = [
    ("utm_source", "source"), ("utm_medium", "medium"), ("utm_campaign", "name"), ("utm_term", "term"),
    ("utm_content", "content"),
]

/// The campaign tags of a link that opened the app (`myapp://offer?utm_source=newsletter`, or a universal link).
func campaignOf(_ url: String?) -> [String: String]? {
    guard let url = url, let query = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first?
        .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first else { return nil }
    var params: [String: String] = [:]
    for part in query.split(separator: "&") {
        let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let decode = { (s: Substring) -> String? in String(s).replacingOccurrences(of: "+", with: " ").removingPercentEncoding }
        guard let name = decode(pair[0]), let value = pair.count > 1 ? decode(pair[1]) : "" else { continue }
        params[name] = value
    }
    var campaign: [String: String] = [:]
    for (param, field) in utm {
        if let value = params[param]?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
            campaign[field] = String(value.prefix(maxTagLength))
        }
    }
    if campaign["source"] == nil, params["gclid"] != nil {
        campaign["source"] = "google"
        if campaign["medium"] == nil { campaign["medium"] = "cpc" }
    }
    return campaign.isEmpty ? nil : campaign
}

/// 1 s doubling to 60 s, plus up to 20 % random jitter (contract §6).
func backoff(_ attempt: Int) -> TimeInterval {
    let base = min(60, pow(2, Double(min(20, max(0, attempt - 1)))))
    return base + Double.random(in: 0..<(base * 0.2))
}

func isRetryable(_ status: Int) -> Bool { status == 0 || status == 408 || status == 429 || status >= 500 }
