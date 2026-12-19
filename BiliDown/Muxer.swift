import Foundation
import AVFoundation

/// B 站 DASH 返回的是「纯视频 m4s」+「纯音频 m4s」，这里用 AVFoundation 合成一个 mp4
enum Muxer {
    /// - Parameter forceH264: true 时，若源视频是 HEVC 就跳过直通、强制重编码成 H.264，
    ///   代价是慢一些、体积大一些，换来全平台都能流畅播放。
    static func merge(video: URL, audio: URL?, output: URL, forceH264: Bool) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let videoDuration = try await videoAsset.load(.duration)

        guard let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw BiliError.muxFailed("视频流里没有视频轨")
        }
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw BiliError.muxFailed("无法创建视频轨")
        }
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration),
                                       of: sourceVideo,
                                       at: .zero)
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)

        if let audio {
            let audioAsset = AVURLAsset(url: audio)
            if let sourceAudio = try await audioAsset.loadTracks(withMediaType: .audio).first,
               let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                            preferredTrackID: kCMPersistentTrackID_Invalid) {
                let audioDuration = try await audioAsset.load(.duration)
                let useDuration = CMTimeMinimum(audioDuration, videoDuration)
                try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: useDuration),
                                               of: sourceAudio,
                                               at: .zero)
            }
        }

        try? FileManager.default.removeItem(at: output)

        let sourceIsHEVC = await isHEVC(sourceVideo)
        var presets: [String]
        if forceH264 && sourceIsHEVC {
            // 必须重编码，直通救不了
            presets = [AVAssetExportPresetHighestQuality]
        } else if forceH264 {
            // 源已经是 AVC，直接直通不损失画质
            presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        } else {
            presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        }

        var lastError: Error?
        for preset in presets {
            guard let exporter = AVAssetExportSession(asset: composition, presetName: preset) else { continue }
            exporter.outputURL = output
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true
            do {
                try await run(exporter)
                return
            } catch {
                lastError = error
                try? FileManager.default.removeItem(at: output)
            }
        }
        throw BiliError.muxFailed(lastError?.localizedDescription ?? "合并失败")
    }

    static func isHEVC(_ track: AVAssetTrack) async -> Bool {
        guard let formats = try? await track.load(.formatDescriptions) else { return false }
        for format in formats {
            if CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC {
                return true
            }
        }
        return false
    }

    /// 合成后报告实际使用的编码，方便界面上提示用户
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

    private static func run(_ exporter: AVAssetExportSession) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    c.resume()
                case .cancelled:
                    c.resume(throwing: BiliError.muxFailed("导出被取消"))
                default:
                    c.resume(throwing: exporter.error ?? BiliError.muxFailed("导出失败"))
                }
            }
        }
    }
}
