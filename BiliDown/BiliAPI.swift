import Foundation

enum BiliError: LocalizedError {
    case badLink
    case api(String)
    case noStream
    case muxFailed(String)
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .badLink: return "没从内容里认出 B 站视频（支持 BV 号、链接、b23.tv 短链，可整段粘贴分享文案）"
        case .api(let message): return message
        case .noStream: return "没有拿到可用的视频流"
        case .muxFailed(let message): return message
        case .http(let code): return "HTTP \(code)"
        }
    }
}

enum BiliHTTP {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static func request(_ url: URL, referer: String = "https://www.bilibili.com") -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue(referer, forHTTPHeaderField: "Referer")
        r.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        let cookie = CookieStore.shared.cookieHeader
        if cookie.isEmpty == false {
            r.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        return r
    }

    static func getJSON(_ url: URL, referer: String = "https://www.bilibili.com") async throws -> [String: Any] {
        let (data, resp) = try await URLSession.shared.data(for: request(url, referer: referer))
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw BiliError.http(http.statusCode)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BiliError.api("接口返回的不是 JSON")
        }
        if let code = obj["code"] as? Int, code != 0 {
            let message = obj["message"] as? String ?? "错误码 \(code)"
            throw BiliError.api(message)
        }
        return obj
    }
}

struct VideoStream {
    let id: Int
    let url: URL
    let backups: [URL]
    let bandwidth: Int
    let codecid: Int
    let width: Int
    let height: Int
    let frameRate: String
}

struct AudioStream {
    let id: Int
    let url: URL
    let backups: [URL]
    let bandwidth: Int
}

struct PlayInfo {
    let quality: Int
    let accept: [Int]
    let videos: [VideoStream]
    let audios: [AudioStream]

    func bestVideo(qn: Int, preferAVC: Bool = true) -> VideoStream? {
        func pick(_ list: [VideoStream]) -> VideoStream? {
            if preferAVC {
                // 7 = H.264/AVC，12 = H.265/HEVC
                let avc = list.filter { $0.codecid == 7 }
                if let best = avc.max(by: { $0.bandwidth < $1.bandwidth }) { return best }
            }
            return list.max(by: { $0.bandwidth < $1.bandwidth })
        }

        if let exact = pick(videos.filter { $0.id == qn }) { return exact }

        if let top = videos.filter({ $0.id <= qn }).map({ $0.id }).max() {
            return pick(videos.filter { $0.id == top })
        }
        return pick(videos)
    }

    func bestAudio() -> AudioStream? {
        audios.max(by: { $0.bandwidth < $1.bandwidth })
    }
}

final class RedirectStopper: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 不让 URLSession 自己跳，我们自己读 Location，逐跳解析
        completionHandler(nil)
    }
}

enum BiliClient {
    static func firstCapture(_ text: String, pattern: String, group: Int = 1) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern), re.numberOfCaptureGroups >= group - 1 else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > group else {
            return nil
        }
        let range = m.range(at: group)
        guard range.location != NSNotFound else { return nil }
        return ns.substring(with: range)
    }

    /// 从任意文本里认出 BV / av
    private static func key(in text: String) -> String? {
        if let bv = firstCapture(text, pattern: "([Bb][Vv][0-9A-Za-z]{10})") {
            return "BV" + String(bv.dropFirst(2))
        }
        if let av = firstCapture(text, pattern: "([aA][vV]\\d+)") {
            return "av" + String(av.dropFirst(2))
        }
        return nil
    }

    /// 支持：BV 号 / av 号 / 完整链接 / b23.tv 短链 / 带 ?p=N 的多 P / 「【标题】+ 链接」整段分享文案
    static func parse(_ input: String) async throws -> (key: String, page: Int) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let page = Int(firstCapture(text, pattern: "[?&]p=(\\d+)") ?? "") ?? 1

        // 1. 文案里直接带 BV / av
        if let k = key(in: text) { return (k, page) }

        // 2. 从分享文案里把第一个链接抠出来（前面可能带【标题】、空格、中文标点）
        guard var link = firstCapture(text, pattern: "(https?://[A-Za-z0-9\\-._~:/?#@!$&*+,;=%\\[\\]]+)") else {
            throw BiliError.api("没在内容里找到链接，把链接单独粘一次试试")
        }
        let junk = CharacterSet(charactersIn: ".,;:!?)]}>'\"，。、；：）】」》")
        while let last = link.unicodeScalars.last, junk.contains(last) {
            link = String(link.dropLast())
        }
        guard link.count > 10, let start = URL(string: link) else {
            throw BiliError.api("链接不完整，重新复制一次")
        }

        // 3. 自己逐跳跟 302（最多 6 跳），每跳都试着认出 BV
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: config, delegate: RedirectStopper(), delegateQueue: nil)

        var current = start
        for _ in 0..<6 {
            if let k = key(in: current.absoluteString) { return (k, page) }

            var req = BiliHTTP.request(current)
            req.httpMethod = "GET"
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse else {
                throw BiliError.api("连不上短链服务，检查网络后重试")
            }
            if let location = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: current)?.absoluteURL {
                current = next
                continue
            }
            // 200 的情况：页面里可能藏着跳转地址
            let body = String(data: data, encoding: .utf8) ?? ""
            if let k = key(in: body) { return (k, page) }
            throw BiliError.api("短链没跳到视频页（HTTP \(http.statusCode)）")
        }
        throw BiliError.badLink
    }

    struct PageInfo {
        let cid: Int
        let part: String
        let count: Int
    }

    static func pageInfo(key: String, page: Int) async throws -> PageInfo {
        let param = key.hasPrefix("av") ? "aid=\(key.dropFirst(2))" : "bvid=\(key)"
        guard let url = URL(string: "https://api.bilibili.com/x/player/pagelist?\(param)") else {
            throw BiliError.badLink
        }
        let obj = try await BiliHTTP.getJSON(url)
        guard let arr = obj["data"] as? [[String: Any]], arr.isEmpty == false else {
            throw BiliError.api("没有分 P 信息")
        }
        let index = min(max(page - 1, 0), arr.count - 1)
        let item = arr[index]
        return PageInfo(cid: item["cid"] as? Int ?? 0,
                        part: item["part"] as? String ?? "未命名",
                        count: arr.count)
    }

    static func videoTitle(key: String) async -> String? {
        let param = key.hasPrefix("av") ? "aid=\(key.dropFirst(2))" : "bvid=\(key)"
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/view?\(param)") else { return nil }
        guard let obj = try? await BiliHTTP.getJSON(url),
              let data = obj["data"] as? [String: Any] else { return nil }
        return data["title"] as? String
    }

    static func playInfo(key: String, cid: Int, qn: Int) async throws -> PlayInfo {
        let mixin = try await WBI.mixinKey()
        var params: [String: String] = [
            "cid": "\(cid)",
            "qn": "\(qn)",
            "fnver": "0",
            "fnval": "4048",   // 4048 = 请求 DASH 格式
            "fourk": "1",
            "platform": "pc"
        ]
        if key.hasPrefix("av") {
            params["avid"] = String(key.dropFirst(2))
        } else {
            params["bvid"] = key
        }

        let query = WBI.sign(params, mixinKey: mixin)
        guard let url = URL(string: "https://api.bilibili.com/x/player/wbi/playurl?\(query)") else {
            throw BiliError.badLink
        }
        let obj = try await BiliHTTP.getJSON(url)
        guard let data = obj["data"] as? [String: Any] else { throw BiliError.noStream }

        let accept = data["accept_quality"] as? [Int] ?? []
        let quality = data["quality"] as? Int ?? 0
        var videos: [VideoStream] = []
        var audios: [AudioStream] = []

        if let dash = data["dash"] as? [String: Any] {
            for raw in (dash["video"] as? [[String: Any]] ?? []) {
                guard let id = raw["id"] as? Int,
                      let base = raw["baseUrl"] as? String,
                      let u = URL(string: base) else { continue }
                videos.append(VideoStream(id: id,
                                          url: u,
                                          backups: (raw["backupUrl"] as? [String] ?? []).compactMap { URL(string: $0) },
                                          bandwidth: raw["bandwidth"] as? Int ?? 0,
                                          codecid: raw["codecid"] as? Int ?? 7,
                                          width: raw["width"] as? Int ?? 0,
                                          height: raw["height"] as? Int ?? 0,
                                          frameRate: raw["frameRate"] as? String ?? ""))
            }
            for raw in (dash["audio"] as? [[String: Any]] ?? []) {
                guard let id = raw["id"] as? Int,
                      let base = raw["baseUrl"] as? String,
                      let u = URL(string: base) else { continue }
                audios.append(AudioStream(id: id,
                                          url: u,
                                          backups: (raw["backupUrl"] as? [String] ?? []).compactMap { URL(string: $0) },
                                          bandwidth: raw["bandwidth"] as? Int ?? 0))
            }
        }

        guard videos.isEmpty == false else { throw BiliError.noStream }
        return PlayInfo(quality: quality, accept: accept, videos: videos, audios: audios)
    }
}
