import AVFoundation
import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

enum ScreenRecorderError: LocalizedError {
    case permissionDenied
    case displayNotFound
    case writerSetupFailed(String)
    case recordingFailed(String)
    case notRecording
    case emptyRecording

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未授予「屏幕录制」权限。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中开启 PinShot，然后重启应用。"
        case .displayNotFound:
            return "未找到要录制的显示器。"
        case .writerSetupFailed(let msg):
            return "无法初始化视频写入器：\(msg)"
        case .recordingFailed(let msg):
            return "录屏出错：\(msg)"
        case .notRecording:
            return "当前没有正在进行的录屏。"
        case .emptyRecording:
            return "录屏时长过短，未捕获到有效视频帧。"
        }
    }
}

final class ScreenRecorderEngine: NSObject, @unchecked Sendable {
    private let writerQueue = DispatchQueue(label: "com.local.pinshot.recorder.writer")
    private let videoSampleQueue = DispatchQueue(label: "com.local.pinshot.recorder.video")
    private let audioSampleQueue = DispatchQueue(label: "com.local.pinshot.recorder.audio")

    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?

    private var outputURL: URL?
    private var sessionStarted = false
    private var sessionStartPTS: CMTime = .invalid
    private var isStopping = false

    private var isPausedFlag = false
    private var pauseStartPTS: CMTime = .invalid
    private var totalPausedDuration: CMTime = .zero
    private var lastVideoPTS: CMTime = .invalid

    private var systemAudioMutedFlag = false
    private var micMutedFlag = false

    private var videoFrameCount = 0
    private var systemAudioSampleCount = 0
    private var micAudioSampleCount = 0

    private var activeRecordingSystemAudio = false
    private var activeRecordingMic = false

    var onStreamError: (@Sendable (Error) -> Void)?

    var isPaused: Bool {
        get { writerQueue.sync { isPausedFlag } }
        set {
            writerQueue.async {
                guard self.isPausedFlag != newValue else { return }
                self.isPausedFlag = newValue
                if newValue {
                    self.pauseStartPTS = self.lastVideoPTS
                } else {
                    // Resumed: actual offset will be computed on the next arriving video frame
                }
            }
        }
    }

    var isSystemAudioMuted: Bool {
        get { writerQueue.sync { systemAudioMutedFlag } }
        set { writerQueue.async { self.systemAudioMutedFlag = newValue } }
    }

    var isMicrophoneMuted: Bool {
        get { writerQueue.sync { micMutedFlag } }
        set { writerQueue.async { self.micMutedFlag = newValue } }
    }

    static func recordingsDirectory() -> URL {
        let fm = FileManager.default
        if let movies = fm.urls(for: .moviesDirectory, in: .userDomainMask).first {
            let dir = movies.appendingPathComponent("PinShot", isDirectory: true)
            if (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil {
                return dir
            }
        }
        let fallback = fm.temporaryDirectory.appendingPathComponent("PinShotRecordings", isDirectory: true)
        try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    static func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Starts screen recording and returns whether microphone capture is actually active (false if permission denied or OS < 15).
    func startRecording(
        config: RecordingConfig,
        excludedWindowNumbers: [CGWindowID]
    ) async throws -> (url: URL, micActive: Bool) {
        let hasPermission = await MainActor.run {
            ScreenCaptureService.shared.hasScreenCapturePermission()
        }
        if !hasPermission {
            _ = await MainActor.run {
                ScreenCaptureService.shared.requestScreenCapturePermission()
            }
            throw ScreenRecorderError.permissionDenied
        }

        var micActive = false
        if config.recordMicrophone {
            if #available(macOS 15.0, *) {
                micActive = await Self.requestMicrophonePermissionIfNeeded()
            }
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenRecorderError.recordingFailed(error.localizedDescription)
        }

        let displayID = await MainActor.run { config.screen.displayID }
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw ScreenRecorderError.displayNotFound
        }

        let excludedSet = Set(excludedWindowNumbers)
        let excludedWindows = content.windows.filter { excludedSet.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)

        let screenSize = await MainActor.run { config.screen.frame.size }
        let scale = await MainActor.run { config.screen.backingScaleFactor }
        let sourceRect = config.cropRect?.standardized ?? CGRect(origin: .zero, size: screenSize)

        var pixelWidth = max(16, Int(round(sourceRect.width * scale)))
        var pixelHeight = max(16, Int(round(sourceRect.height * scale)))

        // Cap longest dimension to 3840px for reliable H.264 encoding
        let maxDim = 3840
        if max(pixelWidth, pixelHeight) > maxDim {
            let ratio = Double(maxDim) / Double(max(pixelWidth, pixelHeight))
            pixelWidth = Int(round(Double(pixelWidth) * ratio))
            pixelHeight = Int(round(Double(pixelHeight) * ratio))
        }
        // H.264 requires even dimensions
        pixelWidth = max(16, (pixelWidth / 2) * 2)
        pixelHeight = max(16, (pixelHeight / 2) * 2)

        let streamConfig = SCStreamConfiguration()
        streamConfig.sourceRect = sourceRect
        streamConfig.width = pixelWidth
        streamConfig.height = pixelHeight
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, config.fps)))
        streamConfig.showsCursor = true
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.queueDepth = 6
        streamConfig.capturesAudio = config.recordSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.sampleRate = 48000
        streamConfig.channelCount = 2

        if #available(macOS 15.0, *), micActive {
            streamConfig.captureMicrophone = true
        }

        // Prepare output file URL
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "PinShot_\(formatter.string(from: Date())).mp4"
        let fileURL = Self.recordingsDirectory().appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }

        // Setup AVAssetWriter
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: fileURL, fileType: .mp4)
        } catch {
            throw ScreenRecorderError.writerSetupFailed(error.localizedDescription)
        }

        let bitRate = max(4_000_000, min(18_000_000, pixelWidth * pixelHeight * 5))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: pixelWidth,
            AVVideoHeightKey: pixelHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: config.fps,
                AVVideoMaxKeyFrameIntervalKey: config.fps * 2
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw ScreenRecorderError.writerSetupFailed("无法添加视频轨道")
        }
        writer.add(vInput)

        var sysAudioIn: AVAssetWriterInput?
        if config.recordSystemAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                sysAudioIn = input
            }
        }

        var micAudioIn: AVAssetWriterInput?
        if micActive {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                micAudioIn = input
            }
        }

        guard writer.startWriting() else {
            throw ScreenRecorderError.writerSetupFailed(writer.error?.localizedDescription ?? "startWriting 失败")
        }

        writerQueue.sync {
            self.assetWriter = writer
            self.videoInput = vInput
            self.systemAudioInput = sysAudioIn
            self.micAudioInput = micAudioIn
            self.outputURL = fileURL
            self.sessionStarted = false
            self.sessionStartPTS = .invalid
            self.isStopping = false
            self.isPausedFlag = false
            self.pauseStartPTS = .invalid
            self.totalPausedDuration = .zero
            self.lastVideoPTS = .invalid
            self.systemAudioMutedFlag = false
            self.micMutedFlag = false
            self.videoFrameCount = 0
            self.systemAudioSampleCount = 0
            self.micAudioSampleCount = 0
            self.activeRecordingSystemAudio = (sysAudioIn != nil)
            self.activeRecordingMic = (micAudioIn != nil)
        }

        let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoSampleQueue)
            if config.recordSystemAudio {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioSampleQueue)
            }
            if #available(macOS 15.0, *), micActive {
                try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioSampleQueue)
            }
            self.stream = scStream
            try await scStream.startCapture()
        } catch {
            self.stream = nil
            writerQueue.sync {
                writer.cancelWriting()
                self.clearWriterStateLocked()
            }
            try? FileManager.default.removeItem(at: fileURL)
            throw ScreenRecorderError.recordingFailed(error.localizedDescription)
        }

        return (fileURL, micActive)
    }

    func stopRecording(discard: Bool = false) async throws -> URL? {
        let currentStream = self.stream
        self.stream = nil

        if let currentStream {
            try? await currentStream.stopCapture()
        }

        let (writer, fileURL, frames, needsMixdown): (AVAssetWriter?, URL?, Int, Bool) = await withCheckedContinuation { continuation in
            writerQueue.async {
                self.isStopping = true
                let w = self.assetWriter
                let url = self.outputURL
                let count = self.videoFrameCount
                let mix = (self.systemAudioSampleCount > 0 && self.micAudioSampleCount > 0)

                if discard || !self.sessionStarted || count == 0 {
                    w?.cancelWriting()
                    self.clearWriterStateLocked()
                    continuation.resume(returning: (nil, url, count, false))
                    return
                }

                guard let w else {
                    self.clearWriterStateLocked()
                    continuation.resume(returning: (nil, url, 0, false))
                    return
                }

                guard w.status == .writing else {
                    if w.status == .unknown {
                        w.cancelWriting()
                    }
                    self.clearWriterStateLocked()
                    continuation.resume(returning: (w, url, count, false))
                    return
                }

                self.videoInput?.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micAudioInput?.markAsFinished()

                w.finishWriting {
                    self.writerQueue.async {
                        self.clearWriterStateLocked()
                        continuation.resume(returning: (w, url, count, mix))
                    }
                }
            }
        }

        if discard {
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return nil
        }

        guard let fileURL, frames > 0 else {
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            throw ScreenRecorderError.emptyRecording
        }

        if let writer, writer.status == .failed {
            throw ScreenRecorderError.recordingFailed(writer.error?.localizedDescription ?? "写入失败")
        }

        if needsMixdown {
            let mixedURL = fileURL.deletingLastPathComponent()
                .appendingPathComponent("." + fileURL.deletingPathExtension().lastPathComponent + "_mixed.mp4")
            do {
                try await Self.mixAudioTracksPreservingVideo(inputURL: fileURL, outputURL: mixedURL)
                _ = try? FileManager.default.replaceItemAt(fileURL, withItemAt: mixedURL)
            } catch {
                // Keep original two-track recording if mixdown fails
                try? FileManager.default.removeItem(at: mixedURL)
            }
        }

        return fileURL
    }

    private func clearWriterStateLocked() {
        assetWriter = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
        outputURL = nil
        sessionStarted = false
        sessionStartPTS = .invalid
    }

    /// Mixes multiple audio tracks (system audio + mic) into a single stereo AAC track while copying video frames directly (passthrough).
    private static func mixAudioTracksPreservingVideo(inputURL: URL, outputURL: URL) async throws {
        let asset = AVURLAsset(url: inputURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        guard let videoTrack = videoTracks.first, audioTracks.count > 1 else {
            return
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        // Passthrough video
        let videoReaderOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoReaderOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoReaderOutput) else { return }
        reader.add(videoReaderOutput)

        let formatDescs = try await videoTrack.load(.formatDescriptions)
        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatDescs.first)
        videoWriterInput.expectsMediaDataInRealTime = false
        videoWriterInput.transform = try await videoTrack.load(.preferredTransform)
        guard writer.canAdd(videoWriterInput) else { return }
        writer.add(videoWriterInput)

        // Mixed stereo PCM -> AAC
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let audioReaderOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcmSettings)
        audioReaderOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(audioReaderOutput) else { return }
        reader.add(audioReaderOutput)

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000
        ]
        let audioWriterInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        audioWriterInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioWriterInput) else { return }
        writer.add(audioWriterInput)

        guard reader.startReading(), writer.startWriting() else {
            throw ScreenRecorderError.recordingFailed("混音初始化失败")
        }
        writer.startSession(atSourceTime: .zero)

        let videoQueue = DispatchQueue(label: "com.local.pinshot.mix.video")
        let audioQueue = DispatchQueue(label: "com.local.pinshot.mix.audio")

        final class MixTransferBox: @unchecked Sendable {
            let reader: AVAssetReader
            let writer: AVAssetWriter
            let videoReaderOutput: AVAssetReaderTrackOutput
            let videoWriterInput: AVAssetWriterInput
            let audioReaderOutput: AVAssetReaderAudioMixOutput
            let audioWriterInput: AVAssetWriterInput
            var videoFinished = false
            var audioFinished = false

            init(
                reader: AVAssetReader,
                writer: AVAssetWriter,
                videoReaderOutput: AVAssetReaderTrackOutput,
                videoWriterInput: AVAssetWriterInput,
                audioReaderOutput: AVAssetReaderAudioMixOutput,
                audioWriterInput: AVAssetWriterInput
            ) {
                self.reader = reader
                self.writer = writer
                self.videoReaderOutput = videoReaderOutput
                self.videoWriterInput = videoWriterInput
                self.audioReaderOutput = audioReaderOutput
                self.audioWriterInput = audioWriterInput
            }
        }

        let box = MixTransferBox(
            reader: reader,
            writer: writer,
            videoReaderOutput: videoReaderOutput,
            videoWriterInput: videoWriterInput,
            audioReaderOutput: audioReaderOutput,
            audioWriterInput: audioWriterInput
        )

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()

            group.enter()
            box.videoWriterInput.requestMediaDataWhenReady(on: videoQueue) {
                guard !box.videoFinished else { return }
                while box.videoWriterInput.isReadyForMoreMediaData {
                    if box.reader.status == .reading,
                       box.writer.status == .writing,
                       let sample = box.videoReaderOutput.copyNextSampleBuffer() {
                        if !box.videoWriterInput.append(sample) {
                            box.videoFinished = true
                            box.videoWriterInput.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        box.videoFinished = true
                        box.videoWriterInput.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }

            group.enter()
            box.audioWriterInput.requestMediaDataWhenReady(on: audioQueue) {
                guard !box.audioFinished else { return }
                while box.audioWriterInput.isReadyForMoreMediaData {
                    if box.reader.status == .reading,
                       box.writer.status == .writing,
                       let sample = box.audioReaderOutput.copyNextSampleBuffer() {
                        if !box.audioWriterInput.append(sample) {
                            box.audioFinished = true
                            box.audioWriterInput.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        box.audioFinished = true
                        box.audioWriterInput.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                box.writer.finishWriting {
                    if box.writer.status == .completed {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: box.writer.error ?? ScreenRecorderError.recordingFailed("混音导出失败"))
                    }
                }
            }
        }
    }

    // MARK: - Sample Buffer Helpers

    private func adjustedSampleBuffer(_ sampleBuffer: CMSampleBuffer, subtracting offset: CMTime) -> CMSampleBuffer? {
        guard offset > .zero else { return sampleBuffer }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else {
            return sampleBuffer
        }

        var timingInfo = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timingInfo, entriesNeededOut: &count) == noErr else {
            return sampleBuffer
        }

        for i in 0..<count {
            if timingInfo[i].presentationTimeStamp.isValid {
                timingInfo[i].presentationTimeStamp = CMTimeSubtract(timingInfo[i].presentationTimeStamp, offset)
            }
            if timingInfo[i].decodeTimeStamp.isValid {
                timingInfo[i].decodeTimeStamp = CMTimeSubtract(timingInfo[i].decodeTimeStamp, offset)
            }
        }

        var outBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &outBuffer
        )
        return status == noErr ? outBuffer : nil
    }

    private func silencedAudioBuffer(from sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        let dataLength = CMBlockBufferGetDataLength(blockBuffer)
        guard dataLength > 0 else { return nil }

        var zeroBlock: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLength,
            flags: 0,
            blockBufferOut: &zeroBlock
        )
        guard status == noErr, let zeroBlock else { return nil }
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: zeroBlock, offsetIntoDestination: 0, dataLength: dataLength)

        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sampleBuffer),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            decodeTimeStamp: .invalid
        )
        var outSample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: zeroBlock,
            formatDescription: formatDesc,
            sampleCount: numSamples,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &outSample
        )
        return sampleStatus == noErr ? outSample : nil
    }
}

extension ScreenRecorderEngine: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }

        writerQueue.async {
            guard !self.isStopping,
                  let writer = self.assetWriter,
                  writer.status == .writing else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }

            switch type {
            case .screen:
                // Only process complete frames with actual pixel buffers
                guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                      let attachments = attachmentsArray.first,
                      let statusRaw = attachments[.status] as? Int,
                      let frameStatus = SCFrameStatus(rawValue: statusRaw),
                      frameStatus == .complete,
                      CMSampleBufferGetImageBuffer(sampleBuffer) != nil else {
                    return
                }

                if self.isPausedFlag {
                    if !self.pauseStartPTS.isValid {
                        self.pauseStartPTS = pts
                    }
                    return
                }

                if self.pauseStartPTS.isValid {
                    let delta = CMTimeSubtract(pts, self.pauseStartPTS)
                    if delta > .zero {
                        self.totalPausedDuration = CMTimeAdd(self.totalPausedDuration, delta)
                    }
                    self.pauseStartPTS = .invalid
                }

                self.lastVideoPTS = pts

                if !self.sessionStarted {
                    writer.startSession(atSourceTime: pts)
                    self.sessionStartPTS = pts
                    self.sessionStarted = true
                }

                guard let vInput = self.videoInput, vInput.isReadyForMoreMediaData else { return }
                if let adjusted = self.adjustedSampleBuffer(sampleBuffer, subtracting: self.totalPausedDuration) {
                    if vInput.append(adjusted) {
                        self.videoFrameCount += 1
                    }
                }

            case .audio:
                guard self.sessionStarted, !self.isPausedFlag, pts >= self.sessionStartPTS else { return }
                guard let aInput = self.systemAudioInput, aInput.isReadyForMoreMediaData else { return }
                let sourceBuf = self.systemAudioMutedFlag ? (self.silencedAudioBuffer(from: sampleBuffer) ?? sampleBuffer) : sampleBuffer
                if let adjusted = self.adjustedSampleBuffer(sourceBuf, subtracting: self.totalPausedDuration) {
                    if aInput.append(adjusted) {
                        self.systemAudioSampleCount += 1
                    }
                }

            case .microphone:
                guard self.sessionStarted, !self.isPausedFlag, pts >= self.sessionStartPTS else { return }
                guard let mInput = self.micAudioInput, mInput.isReadyForMoreMediaData else { return }
                let sourceBuf = self.micMutedFlag ? (self.silencedAudioBuffer(from: sampleBuffer) ?? sampleBuffer) : sampleBuffer
                if let adjusted = self.adjustedSampleBuffer(sourceBuf, subtracting: self.totalPausedDuration) {
                    if mInput.append(adjusted) {
                        self.micAudioSampleCount += 1
                    }
                }

            @unknown default:
                break
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }
}
