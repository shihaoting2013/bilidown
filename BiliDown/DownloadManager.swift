import Foundation
import SwiftUI
import Photos

@MainActor
final class DownloadItem: ObservableObject, Identifiable {
    let id = UUID()
    @Published var title: String
    @Published var part: String = ""
    @Published var status: String = "准备中"
    @Published var progress: Double = 0
    @Published var speed: Double = 0
    @Published var errorText: String?
    @Published var fileURL: URL?
    @Published var isFinished = false

    private var totals: [String: Int64] = [:]
    private var received: [String: Int64] = [:]
    private var lastBytes: Int64 = 0
    private var lastTick = Date()

    init(title: String) {
        self.title = title
    }

    func knownTotal(stream: String) -> Int64 {
        totals[stream] ?? 0
    }

    func begin(stream: String, total: Int64) {
        totals[stream] = total
        if received[stream] == nil { received[stream] = 0 }
        recompute()
    }

    func update(stream: String, received value: Int64) {
        received[stream] = value
        recompute()
    }

    private func recompute() {
        let total = totals.values.reduce(Int64(0), +)
        let got = received.values.reduce(Int64(0), +)
        if total > 0 {
            progress = min(1, Double(got) / Double(total))
        }
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        if dt >= 0.4 {
            speed = Double(got - lastBytes) / dt
            lastBytes = got
            lastTick = now
        }
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published var items: [DownloadItem] = []
    @Published var connections: Int = 16
    /// true = 优先 H.264（兼容性最好），false = 原画质直通不重编码
    @Published var preferH264 = true
    @Published var showLogin = false

    func start(link: String, qn: Int) {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty == false else { return }
        guard CookieStore.shared.isLoggedIn else {
            showLogin = true
            return
        }
        let item = DownloadItem(title: "解析中…")
        items.insert(item, at: 0)
        Task { await run(item, link: text, qn: qn) }
    }

    private func run(_ item: DownloadItem, link: String, qn: Int) async {
        do {
            let parsed = try await BiliClient.parse(link)
            item.status = "已识别 \(parsed.key)，读取信息…"
            if let title = await BiliClient.videoTitle(key: parsed.key) {
                item.title = title
            }
            item.status = "读取分 P…"
            let page = try await BiliClient.pageInfo(key: parsed.key, page: parsed.page)
            if page.count > 1 { item.part = page.part }

            item.status = "申请播放地址…"
            let play = try await BiliClient.playInfo(key: parsed.key, cid: page.cid, qn: qn)
            guard let video = play.bestVideo(qn: qn, preferAVC: preferH264) else { throw BiliError.noStream }
            let audio = play.bestAudio()

            if video.id < qn {
                item.status = "只拿到 \(Self.qualityName(video.id))，继续下载"
            } else {
                item.status = "开始下载 \(Self.qualityName(video.id))"
            }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bili-\(item.id.uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let videoFile = dir.appendingPathComponent("video.mp4")
            let audioFile = dir.appendingPathComponent("audio.mp4")

            item.status = "下载视频…"
            try await fetch(video.url, backups: video.backups, to: videoFile, item: item, tag: "video", expectVideo: true)

            if let audio {
                item.status = "下载音频…"
                // 音频是可选件：拿不到就出无声视频，不要让整单失败
                try? await fetch(audio.url, backups: audio.backups, to: audioFile, item: item, tag: "audio", expectVideo: false)
            }

            item.status = "合成 MP4…"
            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(Self.safeName(item.title)).mp4")
            let audioForMux = audio == nil ? nil : audioFile
            try await Muxer.merge(video: videoFile,
                                  audio: audioForMux,
                                  output: output,
                                  forceH264: preferH264)

            item.fileURL = output
            item.progress = 1
            item.isFinished = true
            let codec = await Muxer.codecName(of: output)
            item.status = "完成（\(codec)），已存到 App 文件夹"
            try? FileManager.default.removeItem(at: dir)

            await saveToPhotos(output, item: item)
        } catch {
            let ns = error as NSError
            let stage = item.status
            item.status = "失败"
            item.errorText = "\(stage)｜\(error.localizedDescription)（\(ns.domain) \(ns.code)）"
        }
    }

    private func fetch(_ url: URL, backups: [URL], to file: URL, item: DownloadItem, tag: String, expectVideo: Bool) async throws {
        var lastError: Error?
        for candidate in ([url] + backups) {
            do {
                let downloader = MultiPartDownloader(connections: connections)
                try await downloader.download(url: candidate, to: file) { got, total in
                    Task { @MainActor in
                        if total > 0, item.knownTotal(stream: tag) != total {
                            item.begin(stream: tag, total: total)
                        }
                        item.update(stream: tag, received: got)
                    }
                }
                let bytes = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
                if expectVideo {
                    // 结构自检（纯字节判断，不依赖 AVFoundation 猜文件类型）
                    var valid = MultiPartDownloader.boxesOK(file)
                    if !valid { valid = await Muxer.isPlayable(file) }
                    if valid { return }
                    lastError = BiliError.muxFailed("下到的视频流无效（\(bytes / 1024) KB），换线路重试")
                } else {
                    if bytes > 1024 { return }
                    lastError = BiliError.muxFailed("音频流量为空")
                }
                try? FileManager.default.removeItem(at: file)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? BiliError.noStream
    }

    private func saveToPhotos(_ url: URL, item: DownloadItem) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            item.status = "完成，已存到 App 文件夹（未授权相册）"
            return
        }
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }, completionHandler: { ok, err in
                    if ok {
                        c.resume()
                    } else {
                        c.resume(throwing: err ?? BiliError.muxFailed("相册写入失败"))
                    }
                })
            }
            item.status = "完成，已存入相册"
        } catch {
            item.status = "完成，已存到 App 文件夹（相册写入失败）"
        }
    }

    static func qualityName(_ id: Int) -> String {
        switch id {
        case 120: return "4K"
        case 116: return "1080P60"
        case 112: return "1080P+"
        case 80: return "1080P"
        case 74: return "720P60"
        case 64: return "720P"
        case 32: return "480P"
        case 16: return "360P"
        default: return "清晰度 \(id)"
        }
    }

    static func safeName(_ text: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:\n\r\t")
        let cleaned = text.components(separatedBy: invalid).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
        let name = trimmed.isEmpty ? "bilibili-video" : trimmed
        return String(name.prefix(60))
    }
}
