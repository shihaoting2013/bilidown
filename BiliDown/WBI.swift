import Foundation
import CryptoKit

/// B 站 playurl 接口现在需要 wbi 签名：w_rid = md5(query + mixinKey)
enum WBI {
    // 官方固定的 64 位置换表
    private static let mixinKeyEncTab: [Int] = [
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
        27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
        37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
        22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
    ]

    private static var cachedKey: String?
    private static var cachedAt: Date = .distantPast
    private static var inflight: Task<String, Error>?

    static func mixinKey() async throws -> String {
        if let cachedKey, Date().timeIntervalSince(cachedAt) < 1800 { return cachedKey }
        if let inflight { return try await inflight.value }

        let task = Task<String, Error> { try await fetchKey() }
        inflight = task
        defer { inflight = nil }

        let key = try await task.value
        cachedKey = key
        cachedAt = Date()
        return key
    }

    private static func fetchKey() async throws -> String {
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/nav") else {
            throw BiliError.api("wbi 地址异常")
        }
        let obj = try await BiliHTTP.getJSON(url)
        guard let data = obj["data"] as? [String: Any],
              let wbi = data["wbi_img"] as? [String: Any],
              let img = wbi["img_url"] as? String,
              let sub = wbi["sub_url"] as? String else {
            throw BiliError.api("拿不到 wbi 密钥")
        }
        let raw = stem(img) + stem(sub)
        guard raw.count >= 64 else { throw BiliError.api("wbi 密钥长度异常") }

        var chars: [Character] = []
        for index in mixinKeyEncTab.prefix(32) {
            chars.append(raw[raw.index(raw.startIndex, offsetBy: index)])
        }
        return String(chars)
    }

    private static func stem(_ urlString: String) -> String {
        guard let last = urlString.split(separator: "/").last else { return "" }
        return String(last).replacingOccurrences(of: ".png", with: "")
    }

    static func sign(_ params: [String: String], mixinKey: String) -> String {
        var p = params
        p["wts"] = String(Int(Date().timeIntervalSince1970))
        let query = p.keys.sorted()
            .map { "\($0)=\(encode(p[$0] ?? ""))" }
            .joined(separator: "&")
        return query + "&w_rid=" + md5(query + mixinKey)
    }

    /// 官方要求：先去掉 !'()* 这几个字符，再做 URL 编码
    static func encode(_ text: String) -> String {
        var t = text
        for ch in ["!", "'", "(", ")", "*"] {
            t = t.replacingOccurrences(of: ch, with: "")
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return t.addingPercentEncoding(withAllowedCharacters: allowed) ?? t
    }

    static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
