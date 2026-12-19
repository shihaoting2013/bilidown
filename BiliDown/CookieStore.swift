import Foundation

/// 保存登录后的 Cookie（SESSDATA 等），只存在本机 UserDefaults，不上传任何服务器。
final class CookieStore {
    static let shared = CookieStore()

    private let storageKey = "bili.cookies"
    private(set) var cookies: [String: String] = [:]

    private init() {
        if let saved = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String] {
            cookies = saved
        }
        if cookies["buvid3"] == nil {
            Task { await fetchBuvidIfNeeded() }
        }
    }

    var isLoggedIn: Bool {
        (cookies["SESSDATA"] ?? "").isEmpty == false
    }

    var cookieHeader: String {
        cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// 从 WKWebView 的 Cookie 仓库同步
    func update(from httpCookies: [HTTPCookie]) {
        var changed = false
        for c in httpCookies where c.domain.contains("bilibili.com") {
            if cookies[c.name] != c.value {
                cookies[c.name] = c.value
                changed = true
            }
        }
        if changed { persist() }
    }

    func clear() {
        cookies = [:]
        persist()
        Task { await fetchBuvidIfNeeded() }
    }

    private func persist() {
        UserDefaults.standard.set(cookies, forKey: storageKey)
    }

    /// 没有 buvid3 时接口容易 -412 风控，这里补一个匿名设备标识
    func fetchBuvidIfNeeded() async {
        guard (cookies["buvid3"] ?? "").isEmpty else { return }
        guard let url = URL(string: "https://api.bilibili.com/x/frontend/finger/spi") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = obj["data"] as? [String: Any] {
                if let b3 = d["b_3"] as? String { cookies["buvid3"] = b3 }
                if let b4 = d["b_4"] as? String { cookies["buvid4"] = b4 }
                persist()
            }
        } catch {
            // 忽略：失败也能走 360P
        }
    }
}
