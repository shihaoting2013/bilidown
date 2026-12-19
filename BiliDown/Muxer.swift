import Foundation
import AVFoundation

/// B 站 DASH 返回的是「纯视频 m4s」+「纯音频 m4s」。
///
/// v1.4 起不再用 AVMutableComposition + AVAssetExportSession（对分片 m4s 经常
/// 直接报 “无法打开”），改成 AVAssetReader → AVAssetWriter 逐帧搬运：
/// - 源是 H.264 且要兼容优先：压缩帧直接搬进 mp4，零重编码，最快
/// - 源是 H.265 且要兼容优先：解码后用 H.264 重新编码（老电脑也能播）
/// - 音频单独搬运，音频坏了也不影响出片
enum Muxer {

    static func merge(video: URL, audio: URL?, output: URL, forceH264: Bool) async throws {
        let videoSize = size(of: video)
        guard videoSize > 1024 else {
            throw BiliError.muxFailed("视频只有 \(videoSize) 字节，下载没拿到数据")
        }
        let vAsset = AVURLAsset(url: video)
        guard let vDuration = try? await vAsset.load(.duration), vDuration.seconds.isFinite, vDuration.seconds > 0 else {
            throw BiliError.muxFailed("视频文件打不开（\(videoSize / 1024) KB）")
        }
        guard let vTrack = (try? await vAsset.loadTracks(withMediaType: .video))?.first else {
            throw BiliError.muxFailed("视频流里没有视频轨")
        }
        let vFormats = (try? await vTrack.load(.formatDescriptions)) ?? []
        let vFormat = vFormats.first
        let isHEVC = vFormat.map { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC } ?? false
        let reencode = forceH264 && isHEVC

        var aAsset: AVURLAsset?
        var aTrack: AVAssetTrack?
        if let audio, size(of: audio) > 1024 {
            let asset = AVURLAsset(url: audio)
            if let track = (try? await asset.loadTracks(withMediaType: .audio))?.first,
               let d = try? await asset.load(.duration), d.seconds > 0 {
                aAsset = asset
                aTrack = track
            }
        }

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)

        let vReader = try AVAssetReader(asset: vAsset)
        let vOut: AVAssetReaderTrackOutput
        if reencode {
            vOut = AVAssetReaderTrackOutput(track: vTrack,
                                            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        } else {
            vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        }
        vOut.alwaysCopiesSampleData = false
        guard vReader.canAdd(vOut) else { throw BiliError.muxFailed("视频流无法解析") }
        vReader.add(vOut)

        let vIn: AVAssetWriterInput
        if reencode {
            let size = (try? await vTrack.load(.naturalSize)) ?? CGSize(width: 1920, height: 1080)
            let transform = (try? await vTrack.load(.preferredTransform)) ?? .identity
            let shown = size.applying(transform)
            let w = Int(abs(shown.width).rounded()) & ~1
            let h = Int(abs(shown.height).rounded()) & ~1
            let rate = (try? await vTrack.load(.estimatedDataRate)) ?? 0
            let bitrate = max(Int(rate), 4_000_000)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: max(w, 2),
                AVVideoHeightKey: max(h, 2),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalKey: 60
                ]
            ]
            vIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        } else {
            vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vFormat)
        }
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw BiliError.muxFailed("无法创建视频轨") }
        writer.add(vIn)

        var aReader: AVAssetReader?
        var aOut: AVAssetReaderTrackOutput?
        var aIn: AVAssetWriterInput?
        if let aAsset, let aTrack {
            if let reader = try? AVAssetReader(asset: aAsset) {
                let out = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                if reader.canAdd(out) {
                    reader.add(out)
                    let fmt = (try? await aTrack.load(.formatDescriptions))?.first
                    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
                    input.expectsMediaDataInRealTime = false
                    if writer.canAdd(input) {
                        writer.add(input)
                        aReader = reader
                        aOut = out
                        aIn = input
                    }
                }
            }
        }

        guard writer.startWriting() else {
            throw BiliError.muxFailed("合成启动失败：\(writer.error?.localizedDescription ?? "未知")")
        }
        writer.startSession(atSourceTime: .zero)
        guard vReader.startReading() else {
            throw BiliError.muxFailed("读取视频失败：\(vReader.error?.localizedDescription ?? "未知")")
        }
        aReader?.startReading()

        let state = PumpState(pending: aIn == nil ? 1 : 2, writer: writer)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            state.attach(c)
            let queue = DispatchQueue(label: "bilidown.mux", attributes: .concurrent)
            pump(input: vIn, output: vOut, reader: vReader, state: state, queue: queue)
            if let aIn, let aOut, let aReader {
                pump(input: aIn, output: aOut, reader: aReader, state: state, queue: DispatchQueue(label: "bilidown.mux.audio"))
            }
        }
    }

    private static func pump(input: AVAssetWriterInput,
                             output: AVAssetReaderTrackOutput,
                             reader: AVAssetReader,
                             state: PumpState,
                             queue: DispatchQueue) {
        input.requestMediaDataWhenReady(on: queue) {
            while input.isReadyForMoreMediaData {
                if state.isCancelled { return }
                if let buffer = output.copyNextSampleBuffer() {
                    if input.append(buffer) == false {
                        let error = reader.error ?? state.writerError()
                        state.fail(error ?? BiliError.muxFailed("写入样本失败"))
                        return
                    }
                } else {
                    input.markAsFinished()
                    state.done()
                    return
                }
            }
        }
    }

    static func codecName(of url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let formats = try? await track.load(.formatDescriptions),
              let first = formats.first else { return "未知" }
        let code = CMFormatDescriptionGetMediaSubType(first)
        switch code {
        case kCMVideoCodecType_HEVC: return "H.265 / HEVC"
        case kCMVideoCodecType_H264: return "H.264 / AVC"
        case kCMVideoCodecType_AppleProRes422: return "ProRes 422"
        default: return "其它编码"
        }
    }

    static func isPlayable(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        // B 站的 m4s 是分片 MP4（moof/mdat），有些片段 duration 会算成 0 或读不出来，
        // 所以这里只认「有没有视频轨」，不再要求时长 > 0。
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard tracks.isEmpty == false else { return false }
        let formats = (try? await tracks[0].load(.formatDescriptions)) ?? []
        return formats.isEmpty == false
    }

    private static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
}

/// 两个轨道的搬运进度汇总，全部结束后负责 finishWriting
private final class PumpState: @unchecked Sendable {
    private var pending: Int
    private var finished = false
    private var continuation: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    private let writer: AVAssetWriter

    init(pending: Int, writer: AVAssetWriter) {
        self.pending = pending
        self.writer = writer
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    func attach(_ c: CheckedContinuation<Void, Error>) {
        lock.lock(); continuation = c; lock.unlock()
    }

    func writerError() -> Error? { writer.error }

    func done() {
        lock.lock()
        if finished { lock.unlock(); return }
        pending -= 1
        if pending > 0 { lock.unlock(); return }
        finished = true
        let c = continuation
        continuation = nil
        lock.unlock()

        writer.finishWriting {
            if self.writer.status == .completed {
                c?.resume()
            } else {
                c?.resume(throwing: BiliError.muxFailed(self.writer.error?.localizedDescription ?? "合成失败"))
            }
        }
    }

    func fail(_ error: Error) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        pending = 0
        let c = continuation
        continuation = nil
        lock.unlock()
        writer.cancelWriting()
        c?.resume(throwing: error)
    }
}
