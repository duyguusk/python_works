import AVFoundation
import CoreMedia

enum ExportMode {
    /// Bit-exact stream copy (passthrough). Instant, zero quality loss, but
    /// the cut point snaps to the nearest keyframe.
    case copy
    /// Frame-accurate re-encode at the highest quality AVFoundation offers.
    /// Visually lossless; the cut point lands exactly where requested.
    case precise
}

enum MediaEngineError: LocalizedError {
    case exportSessionCreationFailed
    case noVideoTrack
    case noAudioTrack
    case noAudioToMux
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .exportSessionCreationFailed: return "Export session oluşturulamadı"
        case .noVideoTrack: return "Video parçası bulunamadı"
        case .noAudioTrack: return "Ses parçası bulunamadı"
        case .noAudioToMux: return "Karıştırılacak ses yok"
        case .exportFailed(let reason): return "Export başarısız: \(reason)"
        }
    }
}

struct MediaInfo {
    let duration: Double
    let width: Int
    let height: Int
    let fps: Double
    let hasVideo: Bool
    let hasAudio: Bool
}

struct AudioOverlay {
    let url: URL
    let start: Double       // position on the timeline, seconds
    let volume: Double
    let trimStart: Double
    let trimEnd: Double?    // nil = to the end of the source
}

/// AVFoundation-backed media engine. Mirrors the desktop app's
/// `editor/ffmpeg_utils.py`: the video stream is only ever re-encoded when a
/// cut truly requires it, and mixing audio tracks never touches the video
/// stream at all (the video track is copied sample-for-sample).
enum MediaEngine {

    // MARK: - Probe

    static func probe(url: URL) async throws -> MediaInfo {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        var width = 0
        var height = 0
        var fps = 0.0
        if let track = videoTracks.first {
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let transformed = size.applying(transform)
            width = Int(abs(transformed.width))
            height = Int(abs(transformed.height))
            fps = Double(try await track.load(.nominalFrameRate))
        }

        return MediaInfo(
            duration: duration,
            width: width,
            height: height,
            fps: fps,
            hasVideo: !videoTracks.isEmpty,
            hasAudio: !audioTracks.isEmpty
        )
    }

    // MARK: - Trim

    @discardableResult
    static func trim(sourceURL: URL, start: Double, end: Double, outputURL: URL, mode: ExportMode) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let presetName = mode == .copy ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: asset, presetName: presetName) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: max(0, end - start), preferredTimescale: 600)
        )
        try await runExport(session, outputURL: outputURL, fileType: .mp4)
        return outputURL
    }

    // MARK: - Concat

    @discardableResult
    static func concat(clipURLs: [URL], outputURL: URL, mode: ExportMode) async throws -> URL {
        if clipURLs.count == 1 {
            try? FileManager.default.removeItem(at: outputURL)
            try FileManager.default.copyItem(at: clipURLs[0], to: outputURL)
            return outputURL
        }

        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaEngineError.noVideoTrack
        }
        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        for clipURL in clipURLs {
            let asset = AVURLAsset(url: clipURL)
            let duration = try await asset.load(.duration)
            let range = CMTimeRange(start: .zero, duration: duration)

            if let sourceVideo = try await asset.loadTracks(withMediaType: .video).first {
                try videoTrack.insertTimeRange(range, of: sourceVideo, at: cursor)
            }
            if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first, let audioTrack {
                try audioTrack.insertTimeRange(range, of: sourceAudio, at: cursor)
            }
            cursor = CMTimeAdd(cursor, duration)
        }

        let presetName = mode == .copy ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: presetName) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        try await runExport(session, outputURL: outputURL, fileType: .mp4)
        return outputURL
    }

    // MARK: - Mux audio overlays onto a video without touching its video stream

    @discardableResult
    static func muxAudioTracks(
        videoURL: URL,
        overlays: [AudioOverlay],
        keepOriginalAudio: Bool,
        outputURL: URL
    ) async throws -> URL {
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Stage 1: mix every audio source down to a single AAC track. This
        // re-encodes audio only -- the video is not involved in this step.
        let mixedAudioURL = workDir.appendingPathComponent("mixed.m4a")
        try await mixAudioOnly(
            videoURL: videoURL, overlays: overlays, keepOriginalAudio: keepOriginalAudio, outputURL: mixedAudioURL
        )

        // Stage 2: remux the ORIGINAL (untouched) video stream together with
        // the freshly-mixed audio track by copying compressed samples
        // straight through -- zero additional video quality loss.
        try await remuxPassthrough(videoURL: videoURL, audioURL: mixedAudioURL, outputURL: outputURL)
        return outputURL
    }

    private static func mixAudioOnly(
        videoURL: URL,
        overlays: [AudioOverlay],
        keepOriginalAudio: Bool,
        outputURL: URL
    ) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: videoURL)
        let videoDuration = try await videoAsset.load(.duration)

        var mixParams: [AVMutableAudioMixInputParameters] = []

        if keepOriginalAudio, let originalAudioTrack = try await videoAsset.loadTracks(withMediaType: .audio).first {
            if let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: originalAudioTrack, at: .zero)
                let params = AVMutableAudioMixInputParameters(track: track)
                params.setVolume(1.0, at: .zero)
                mixParams.append(params)
            }
        }

        for overlay in overlays {
            let overlayAsset = AVURLAsset(url: overlay.url)
            guard let sourceTrack = try await overlayAsset.loadTracks(withMediaType: .audio).first else { continue }
            let assetDuration = try await overlayAsset.load(.duration)
            let trimStart = CMTime(seconds: overlay.trimStart, preferredTimescale: 600)
            let trimEnd = overlay.trimEnd.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? assetDuration
            guard trimStart < trimEnd else { continue }
            let range = CMTimeRange(start: trimStart, end: trimEnd)

            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let insertAt = CMTime(seconds: overlay.start, preferredTimescale: 600)
            try track.insertTimeRange(range, of: sourceTrack, at: insertAt)
            let params = AVMutableAudioMixInputParameters(track: track)
            params.setVolume(Float(overlay.volume), at: .zero)
            mixParams.append(params)
        }

        guard !mixParams.isEmpty else { throw MediaEngineError.noAudioToMux }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixParams

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        session.audioMix = audioMix
        try await runExport(session, outputURL: outputURL, fileType: .m4a)
    }

    private static func remuxPassthrough(videoURL: URL, audioURL: URL, outputURL: URL) async throws {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw MediaEngineError.noVideoTrack
        }
        guard let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw MediaEngineError.noAudioTrack
        }

        try? FileManager.default.removeItem(at: outputURL)

        let videoReader = try AVAssetReader(asset: videoAsset)
        let videoReaderOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil) // nil = passthrough
        videoReaderOutput.alwaysCopiesSampleData = false
        videoReader.add(videoReaderOutput)

        let audioReader = try AVAssetReader(asset: audioAsset)
        let audioReaderOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil) // nil = passthrough
        audioReaderOutput.alwaysCopiesSampleData = false
        audioReader.add(audioReaderOutput)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        let videoFormatHint = try await videoTrack.load(.formatDescriptions).first
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormatHint)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = try await videoTrack.load(.preferredTransform)
        guard writer.canAdd(videoInput) else { throw MediaEngineError.exportFailed("video input eklenemedi") }
        writer.add(videoInput)

        let audioFormatHint = try await audioTrack.load(.formatDescriptions).first
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormatHint)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else { throw MediaEngineError.exportFailed("audio input eklenemedi") }
        writer.add(audioInput)

        guard videoReader.startReading() else { throw videoReader.error ?? MediaEngineError.exportFailed("video reader başlatılamadı") }
        guard audioReader.startReading() else { throw audioReader.error ?? MediaEngineError.exportFailed("audio reader başlatılamadı") }
        guard writer.startWriting() else { throw writer.error ?? MediaEngineError.exportFailed("writer başlatılamadı") }
        writer.startSession(atSourceTime: .zero)

        try await copySamples(from: videoReaderOutput, to: videoInput)
        try await copySamples(from: audioReaderOutput, to: audioInput)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? MediaEngineError.exportFailed("remux tamamlanamadı")
        }
    }

    private static func copySamples(from output: AVAssetReaderTrackOutput, to input: AVAssetWriterInput) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "media-engine.mux.\(UUID().uuidString)")
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    if let sample = output.copyNextSampleBuffer() {
                        if !input.append(sample) {
                            input.markAsFinished()
                            continuation.resume()
                            return
                        }
                    } else {
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }
    }

    // MARK: - Export session helper

    private static func runExport(_ session: AVAssetExportSession, outputURL: URL, fileType: AVFileType) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        session.outputURL = outputURL
        session.outputFileType = fileType
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                switch session.status {
                case .completed:
                    continuation.resume()
                case .failed:
                    continuation.resume(throwing: session.error ?? MediaEngineError.exportFailed("bilinmeyen hata"))
                case .cancelled:
                    continuation.resume(throwing: MediaEngineError.exportFailed("iptal edildi"))
                default:
                    continuation.resume(throwing: MediaEngineError.exportFailed("beklenmeyen durum: \(session.status.rawValue)"))
                }
            }
        }
    }

    // MARK: - Waveform (for the timeline UI)

    static func generateWaveformPeaks(url: URL, numPeaks: Int = 400) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return Array(repeating: 0, count: numPeaks)
        }

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 22050,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { return Array(repeating: 0, count: numPeaks) }

        var samples: [Int16] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            var data = [UInt8](repeating: 0, count: length)
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: &data)
            data.withUnsafeBytes { raw in
                let int16Buffer = raw.bindMemory(to: Int16.self)
                samples.append(contentsOf: int16Buffer)
            }
        }

        guard !samples.isEmpty else { return Array(repeating: 0, count: numPeaks) }
        let chunk = max(1, samples.count / numPeaks)
        var peaks: [Float] = []
        peaks.reserveCapacity(numPeaks)
        var i = 0
        while i < samples.count && peaks.count < numPeaks {
            let end = min(i + chunk, samples.count)
            var maxAbs: Int32 = 0
            for j in i..<end {
                maxAbs = max(maxAbs, abs(Int32(samples[j])))
            }
            peaks.append(Float(maxAbs) / 32768.0)
            i += chunk
        }
        while peaks.count < numPeaks { peaks.append(0) }
        return peaks
    }

    // MARK: - Full project export (mirrors Python Project.export)

    static func export(project: EditorProject, mode: ExportMode, to outputURL: URL) async throws -> URL {
        guard !project.videoClips.isEmpty, let sourcePathString = project.sourcePath else {
            throw MediaEngineError.noVideoTrack
        }
        let sourceURL = URL(fileURLWithPath: sourcePathString)

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        var renderedClipURLs: [URL] = []
        for (index, clip) in project.videoClips.enumerated() {
            let clipOut = workDir.appendingPathComponent("clip_\(index)_\(clip.id).mp4")
            try await trim(sourceURL: sourceURL, start: clip.inPoint, end: clip.outPoint, outputURL: clipOut, mode: mode)
            renderedClipURLs.append(clipOut)
        }

        let videoStageURL = workDir.appendingPathComponent("stage.mp4")
        try await concat(clipURLs: renderedClipURLs, outputURL: videoStageURL, mode: mode)

        if project.audioClips.isEmpty {
            try? FileManager.default.removeItem(at: outputURL)
            try FileManager.default.copyItem(at: videoStageURL, to: outputURL)
        } else {
            let overlays = project.audioClips.map {
                AudioOverlay(
                    url: URL(fileURLWithPath: $0.sourcePath),
                    start: $0.timelineStart,
                    volume: $0.volume,
                    trimStart: $0.inPoint,
                    trimEnd: $0.outPoint
                )
            }
            try await muxAudioTracks(
                videoURL: videoStageURL, overlays: overlays, keepOriginalAudio: project.keepOriginalAudio, outputURL: outputURL
            )
        }
        return outputURL
    }
}
