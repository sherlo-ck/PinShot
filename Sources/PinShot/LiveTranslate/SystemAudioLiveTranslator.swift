import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import Speech

/// Captures macOS system audio via ScreenCaptureKit and translates speech into target language in real time.
/// Supports two engines automatically:
/// 1. Direct multimodal audio LLM (`input_audio` WAV — supports any language on Gemini / Qwen-Omni / GPT-4o-audio)
/// 2. Apple `SFSpeechRecognizer` + Text LLM translation (compatible with all text models like DeepSeek / Qwen / Ollama)
final class SystemAudioLiveTranslator: NSObject, @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.local.pinshot.livetranslate.audio")

    private var stream: SCStream?
    private var isRunningFlag = false
    private var isPausedFlag = false
    private var sessionToken: Int = 0
    private var activeAudioTasks: [UUID: Task<Void, Never>] = [:]

    // Shared audio config
    private var useDirectAudioLLM = false
    private var resolvedAudioModel: String = ""
    private var targetLanguage: TargetLanguage = .zhCN
    private var speechLocale: AudioSpeechLocale = .enUS
    private var speedInterval: LiveTranslateInterval = .balanced

    // Direct Audio LLM WAV accumulator (16kHz 16-bit mono)
    private var pcm16kBuffer: [Int16] = []
    private var hasSpeechInBuffer = false
    private var lastSpeechTimestamp: TimeInterval = 0
    private var chunkStartTimestamp: TimeInterval = 0
    private var inFlightCount = 0
    private var chunkGeneration: Int = 0
    private var latestDisplayedGeneration: Int = 0
    private var recentAudioTranslations: [String] = []

    // Apple SFSpeechRecognizer state
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var sessionStartedAt: TimeInterval = 0
    private var lastRecognizedTranscript: String = ""
    private var lastTranslatedTranscript: String = ""
    private var speechDebounceTask: Task<Void, Never>?
    private var textTranslateTask: Task<Void, Never>?

    // Callbacks (always delivered on MainActor)
    var onStatusUpdate: (@MainActor (String) -> Void)?
    var onAudioLevelUpdate: (@MainActor (Double) -> Void)?
    var onTranslationResult: (@MainActor (_ original: String, _ translated: String) -> Void)?
    var onError: (@MainActor (String) -> Void)?

    var isRunning: Bool {
        audioQueue.sync { isRunningFlag }
    }

    func updateParameters(
        targetLanguage: TargetLanguage,
        speechLocale: AudioSpeechLocale,
        interval: LiveTranslateInterval,
        isPaused: Bool
    ) {
        let shouldRestartAppleSpeech: Bool = audioQueue.sync {
            let changed = self.speechLocale != speechLocale
            self.targetLanguage = targetLanguage
            self.speechLocale = speechLocale
            self.speedInterval = interval
            self.isPausedFlag = isPaused
            return changed && self.isRunningFlag && !self.useDirectAudioLLM
        }
        if shouldRestartAppleSpeech {
            audioQueue.async {
                self.restartAppleSpeechSessionLocked()
            }
        }
    }

    func start(
        displayID: CGDirectDisplayID,
        targetLanguage: TargetLanguage,
        speechLocale: AudioSpeechLocale,
        interval: LiveTranslateInterval
    ) async {
        stop()

        let token = audioQueue.sync { () -> Int in
            self.sessionToken += 1
            return self.sessionToken
        }

        let settings = await MainActor.run { AppSettings.shared }
        let visionModel = await MainActor.run { settings.visionModel.trimmingCharacters(in: .whitespacesAndNewlines) }
        let baseURL = await MainActor.run { settings.baseURL }
        let cachedModels = await MainActor.run { settings.cachedModels }

        let directModel = Self.resolveDirectAudioModel(visionModel: visionModel, baseURL: baseURL, cachedModels: cachedModels)
        let preferDirectAudio = (directModel != nil)

        let stillValidBeforeAuth = audioQueue.sync { () -> Bool in
            guard self.sessionToken == token else { return false }
            self.isRunningFlag = true
            self.isPausedFlag = false
            self.targetLanguage = targetLanguage
            self.speechLocale = speechLocale
            self.speedInterval = interval
            self.useDirectAudioLLM = preferDirectAudio
            self.resolvedAudioModel = directModel ?? visionModel
            self.pcm16kBuffer.removeAll(keepingCapacity: true)
            self.hasSpeechInBuffer = false
            self.inFlightCount = 0
            self.chunkGeneration = 0
            self.latestDisplayedGeneration = 0
            self.recentAudioTranslations.removeAll()
            self.lastRecognizedTranscript = ""
            self.lastTranslatedTranscript = ""
            return true
        }
        guard stillValidBeforeAuth else { return }

        if !preferDirectAudio {
            let authorized = await Self.requestSpeechAuthorization()
            guard audioQueue.sync(execute: { self.sessionToken == token }) else { return }
            if !authorized {
                await emitError("未授予「语音识别」权限。请在 系统设置 → 隐私与安全性 → 语音识别 中允许 PinShot，或切换为支持音频的模型（如 qwen3.8-omni-flash / gemini-2.5-flash）。")
                stop()
                return
            }
            audioQueue.async {
                guard self.sessionToken == token else { return }
                self.restartAppleSpeechSessionLocked()
            }
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard audioQueue.sync(execute: { self.sessionToken == token }) else { return }

            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                await emitError("未找到显示器，无法启动系统音频采集。")
                stop()
                return
            }

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            // Minimal dummy video stream + full system audio (attaching .screen output prevents SCStream audio stall)
            config.width = 64
            config.height = 64
            config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
            config.showsCursor = false
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48000
            config.channelCount = 2

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: audioQueue)
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)

            let accepted = audioQueue.sync { () -> Bool in
                guard self.sessionToken == token else { return false }
                self.stream = scStream
                return true
            }
            guard accepted else { return }

            try await scStream.startCapture()

            // If stop() was called while startCapture() was awaiting, immediately tear down the stream!
            let stillActive = audioQueue.sync { self.sessionToken == token && self.isRunningFlag }
            if !stillActive {
                try? await scStream.stopCapture()
                return
            }

            let modeLabel = preferDirectAudio
                ? "🔊 系统音频同传 · \(directModel ?? visionModel)（等待声音）"
                : "🔊 系统音频同传 · 系统语音 (\(speechLocale.displayName))"
            await emitStatus(modeLabel)
        } catch {
            guard audioQueue.sync(execute: { self.sessionToken == token }) else { return }
            await emitError("无法启动系统音频监听：\(error.localizedDescription)")
            stop()
        }
    }

    func stop() {
        let (activeStream, tasksToCancel): (SCStream?, [Task<Void, Never>]) = audioQueue.sync {
            self.sessionToken += 1
            self.isRunningFlag = false
            let s = self.stream
            self.stream = nil
            let tasks = Array(self.activeAudioTasks.values)
            self.activeAudioTasks.removeAll()
            self.pcm16kBuffer.removeAll(keepingCapacity: false)
            self.hasSpeechInBuffer = false
            self.inFlightCount = 0
            self.stopAppleSpeechSessionLocked()
            return (s, tasks)
        }

        for t in tasksToCancel {
            t.cancel()
        }

        if let activeStream {
            Task {
                try? await activeStream.stopCapture()
            }
        }

        speechDebounceTask?.cancel()
        speechDebounceTask = nil
        textTranslateTask?.cancel()
        textTranslateTask = nil
    }

    // MARK: - Engine Detection

    private static func resolveDirectAudioModel(visionModel: String, baseURL: String, cachedModels: [String]) -> String? {
        let lower = visionModel.lowercased()
        if LLMClient.isGeminiBaseURL(baseURL) && lower.contains("gemini") {
            return visionModel
        }
        if (lower.contains("omni") || lower.contains("audio")) && !lower.contains("realtime") {
            return visionModel
        }
        // Automatically pick an available Qwen-Omni model on DashScope so users get multilingual audio translation out of the box!
        if LLMClient.isDashScopeBaseURL(baseURL) {
            let preferredOrder = [
                "qwen3.8-omni-flash",
                "qwen3.5-omni-flash",
                "qwen3.5-omni-plus",
                "qwen3-omni-flash",
                "qwen-omni-turbo"
            ]
            for candidate in preferredOrder {
                if cachedModels.contains(candidate) {
                    return candidate
                }
            }
            if let anyOmni = cachedModels.first(where: {
                let m = $0.lowercased()
                return m.contains("omni") && !m.contains("realtime")
            }) {
                return anyOmni
            }
        }
        return nil
    }

    private static func requestSpeechAuthorization() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { newStatus in
                continuation.resume(returning: newStatus == .authorized)
            }
        }
    }

    // MARK: - Audio Buffer Handling

    private func handleIncomingAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isRunningFlag, !isPausedFlag else { return }
        guard let extracted = Self.extractMonoFloat32(from: sampleBuffer), !extracted.samples.isEmpty else {
            return
        }

        // Compute RMS level for VAD & live indicator
        var sumSq: Float = 0
        for s in extracted.samples {
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(extracted.samples.count))
        let level = min(1.0, Double(rms) * 8.0)

        let now = Date().timeIntervalSinceReferenceDate
        Task { @MainActor [weak self] in
            self?.onAudioLevelUpdate?(level)
        }

        if useDirectAudioLLM {
            processForDirectAudioLLMLocked(samples: extracted.samples, sampleRate: extracted.sampleRate, rms: rms, now: now)
        } else {
            processForAppleSpeechLocked(samples: extracted.samples, sampleRate: extracted.sampleRate, now: now)
        }
    }

    // MARK: - Path A: Direct Audio LLM (`input_audio` WAV)

    private func processForDirectAudioLLMLocked(samples: [Float], sampleRate: Double, rms: Float, now: TimeInterval) {
        let speechThreshold: Float = 0.0018
        let isSpeaking = rms > speechThreshold

        if isSpeaking {
            if !hasSpeechInBuffer {
                hasSpeechInBuffer = true
                chunkStartTimestamp = now
                // Keep at most 0.25s of pre-roll audio
                let maxPreRoll = 4000
                if pcm16kBuffer.count > maxPreRoll {
                    pcm16kBuffer.removeFirst(pcm16kBuffer.count - maxPreRoll)
                }
            }
            lastSpeechTimestamp = now
        }

        // Resample to 16kHz Int16 mono (supports both downsampling e.g. 48kHz and upsampling e.g. 8kHz Bluetooth HFP)
        let ratio = sampleRate > 0 ? (sampleRate / 16000.0) : 3.0
        let outCount = ratio > 0 ? Int(Double(samples.count) / ratio) : 0
        if outCount > 0 {
            pcm16kBuffer.reserveCapacity(pcm16kBuffer.count + outCount)
            for i in 0..<outCount {
                let srcIdx = min(samples.count - 1, max(0, Int(Double(i) * ratio)))
                let clamped = max(-1.0, min(1.0, samples[srcIdx]))
                pcm16kBuffer.append(Int16(clamped * 32767.0))
            }
        }

        // Keep idle rolling buffer small (0.3s) when silent
        if !hasSpeechInBuffer {
            let maxIdle = 4800
            if pcm16kBuffer.count > maxIdle {
                pcm16kBuffer.removeFirst(pcm16kBuffer.count - maxIdle)
            }
            return
        }

        let bufferedSec = Double(pcm16kBuffer.count) / 16000.0
        let silenceSec = now - lastSpeechTimestamp

        // Responsive low-latency chunk sizing tied to user's speed preset
        let (minPauseChunk, pauseGap, maxChunk): (Double, Double, Double)
        switch speedInterval {
        case .fast:
            (minPauseChunk, pauseGap, maxChunk) = (1.1, 0.28, 2.2)
        case .balanced:
            (minPauseChunk, pauseGap, maxChunk) = (1.5, 0.36, 3.0)
        case .relaxed:
            (minPauseChunk, pauseGap, maxChunk) = (2.1, 0.45, 4.2)
        }

        let shouldFlush = (bufferedSec >= minPauseChunk && silenceSec >= pauseGap) || bufferedSec >= maxChunk

        // Pipeline up to 2 overlapping requests so the next 2.2s audio window never stalls waiting for the previous one!
        guard shouldFlush, inFlightCount < 2 else {
            if pcm16kBuffer.count > 16000 * 5 {
                pcm16kBuffer.removeFirst(pcm16kBuffer.count - 16000 * 3)
            }
            return
        }

        let pcmToSend = pcm16kBuffer
        // Keep tiny 0.15s overlap tail so words at chunk boundaries don't get sliced mid-syllable
        let overlapSamples = min(pcm16kBuffer.count, 2400)
        pcm16kBuffer = overlapSamples > 0 ? Array(pcm16kBuffer.suffix(overlapSamples)) : []
        hasSpeechInBuffer = false
        inFlightCount += 1
        chunkGeneration += 1
        let gen = chunkGeneration
        let lang = targetLanguage
        let contextHint = recentAudioTranslations.last.map { String($0.suffix(36)) } ?? ""

        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.audioQueue.async {
                    self.activeAudioTasks.removeValue(forKey: taskID)
                    self.inFlightCount = max(0, self.inFlightCount - 1)
                }
            }
            let wavData = Self.makeWAVData(pcm16kMono: pcmToSend, sampleRate: 16000)
            await self.sendWAVToAudioLLM(wavData: wavData, generation: gen, targetLanguage: lang, recentContext: contextHint)
        }
        activeAudioTasks[taskID] = task
    }

    private func sendWAVToAudioLLM(wavData: Data, generation: Int, targetLanguage: TargetLanguage, recentContext: String) async {
        let settings = await MainActor.run { AppSettings.shared }
        let activeAudioModel = audioQueue.sync { self.resolvedAudioModel }
        let model = activeAudioModel.isEmpty
            ? await MainActor.run { settings.visionModel }
            : activeAudioModel
        let config = await MainActor.run {
            LLMRequestConfig(baseURL: settings.baseURL, apiKey: settings.apiKey, model: model)
        }

        let ctxSuffix = recentContext.isEmpty ? "" : "（上句参考：\(recentContext)，勿重复）"
        let prompt = "听音同传：\(targetLanguage.promptInstruction) 只输出纯文字译文，严禁输出时间戳、数字编号、方括号或解释；无人声或只有杂音请只回复 SILENCE\(ctxSuffix)"

        await emitStatus("🔊 同传中 · \(model)")
        do {
            var streamed = ""
            let reply = try await LLMClient.shared.streamAudioChat(
                config: config,
                wavData: wavData,
                prompt: prompt,
                disableThinking: true,
                maxTokens: 160
            ) { [weak self] chunk in
                guard let self else { return }
                streamed += chunk
                guard let cleanText = Self.sanitizeAudioSubtitle(streamed, isPartial: true) else {
                    return
                }
                let shouldShow = self.audioQueue.sync { () -> Bool in
                    if generation >= self.latestDisplayedGeneration {
                        self.latestDisplayedGeneration = generation
                        return true
                    }
                    return false
                }
                if shouldShow {
                    self.onTranslationResult?("", cleanText)
                }
            }

            guard let cleaned = Self.sanitizeAudioSubtitle(reply, isPartial: false) else {
                await emitStatus("🔊 监听中（等待人声）")
                return
            }

            let isNewest = audioQueue.sync { () -> Bool in
                self.recentAudioTranslations.append(cleaned)
                if self.recentAudioTranslations.count > 3 {
                    self.recentAudioTranslations.removeFirst()
                }
                if generation >= self.latestDisplayedGeneration {
                    self.latestDisplayedGeneration = generation
                    return true
                }
                return false
            }

            if isNewest {
                await MainActor.run { [weak self] in
                    self?.onTranslationResult?("", cleaned)
                    self?.onStatusUpdate?("🔊 已更新 · \(Self.timeStamp())")
                }
            }
        } catch let llmErr as LLMError {
            // If current model rejects input_audio (HTTP 400/404/422), automatically fall back to Apple Speech!
            if case .httpError(let code, _) = llmErr, (code == 400 || code == 404 || code == 422) {
                await fallbackToAppleSpeechEngine()
            } else {
                await emitError(llmErr.localizedDescription)
            }
        } catch {
            if LLMClient.isCancellationError(error) {
                return
            }
            await emitError(error.localizedDescription)
        }
    }

    private func fallbackToAppleSpeechEngine() async {
        let authorized = await Self.requestSpeechAuthorization()
        if authorized {
            audioQueue.sync {
                guard self.isRunningFlag else { return }
                self.useDirectAudioLLM = false
                self.pcm16kBuffer.removeAll()
                self.hasSpeechInBuffer = false
                self.restartAppleSpeechSessionLocked()
            }
            await emitStatus("当前模型不支持直传音频，已自动切至系统语音识别")
        } else {
            await emitError("当前模型不支持音频直传，且未授予 macOS「语音识别」权限。建议切换为 qwen3.8-omni-flash / gemini-2.5-flash，或在系统设置中开启语音识别。")
        }
    }

    // MARK: - Path B: Apple SFSpeechRecognizer + Text LLM

    private func processForAppleSpeechLocked(samples: [Float], sampleRate: Double, now: TimeInterval) {
        if recognitionRequest == nil || (now - sessionStartedAt) > 45.0 {
            restartAppleSpeechSessionLocked()
        }
        guard let request = recognitionRequest,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let pcmBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        pcmBuf.frameLength = AVAudioFrameCount(samples.count)
        if let channelData = pcmBuf.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    channelData.update(from: base, count: samples.count)
                }
            }
            request.append(pcmBuf)
        }
    }

    private func restartAppleSpeechSessionLocked() {
        stopAppleSpeechSessionLocked()
        guard isRunningFlag else { return }

        let targetLoc = Locale(identifier: speechLocale.rawValue)
        var recognizer = SFSpeechRecognizer(locale: targetLoc)
        if recognizer == nil || !(recognizer?.isAvailable ?? false) {
            // Fall back to en-US if requested locale asset isn't installed on macOS
            recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        }
        guard let recognizer, recognizer.isAvailable else {
            Task { @MainActor [weak self] in
                self?.onError?("系统语音识别暂不可用（当前语言未下载系统听写资源）。建议切换到 gemini-2.5-flash 使用大模型听音直译，或在 系统设置 → 键盘 → 听写 中启用语言。")
            }
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        self.speechRecognizer = recognizer
        self.recognitionRequest = request
        self.sessionStartedAt = Date().timeIntervalSinceReferenceDate
        self.lastRecognizedTranscript = ""
        self.lastTranslatedTranscript = ""

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let transcript = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                let isFinal = result.isFinal
                self.handleRecognizedTranscript(transcript, isFinal: isFinal)
            }
            if error != nil {
                self.audioQueue.asyncAfter(deadline: .now() + 0.6) {
                    if self.isRunningFlag && !self.useDirectAudioLLM {
                        self.restartAppleSpeechSessionLocked()
                    }
                }
            }
        }
    }

    private func stopAppleSpeechSessionLocked() {
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        speechRecognizer = nil
    }

    private func handleRecognizedTranscript(_ transcript: String, isFinal: Bool) {
        guard !transcript.isEmpty else { return }
        // Keep only the latest sentence/segment so the subtitle always shows just the newest speech
        let recentText = Self.extractLatestSentence(from: transcript, maxChars: 110)

        let shouldSchedule: Bool = audioQueue.sync {
            guard self.isRunningFlag, !self.isPausedFlag else { return false }
            if recentText == self.lastRecognizedTranscript && !isFinal { return false }
            self.lastRecognizedTranscript = recentText
            return true
        }
        guard shouldSchedule else { return }

        speechDebounceTask?.cancel()
        let delayNs: UInt64 = isFinal ? 50_000_000 : 750_000_000
        let lang = audioQueue.sync { self.targetLanguage }

        speechDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self, !Task.isCancelled else { return }
            let alreadyDone = self.audioQueue.sync { () -> Bool in
                if recentText == self.lastTranslatedTranscript { return true }
                self.lastTranslatedTranscript = recentText
                return false
            }
            if alreadyDone { return }
            await self.translateRecognizedSpeechText(recentText, targetLanguage: lang)
        }
    }

    private func translateRecognizedSpeechText(_ text: String, targetLanguage: TargetLanguage) async {
        textTranslateTask?.cancel()
        textTranslateTask = Task { [weak self] in
            guard let self else { return }
            let settings = await MainActor.run { AppSettings.shared }
            let model = await MainActor.run {
                LLMClient.effectiveTextModel(textModel: settings.textModel, visionModel: settings.visionModel)
            }
            let config = await MainActor.run {
                LLMRequestConfig(baseURL: settings.baseURL, apiKey: settings.apiKey, model: model)
            }
            let sysPrompt = "你是实时系统音频同声传译字幕器。\(targetLanguage.promptInstruction) 请流畅自然地修正口语断句并只输出最终译文，不要加任何说明。"

            await emitStatus("🔊 识别到语音，正在翻译...")
            do {
                var accumulated = ""
                _ = try await LLMClient.shared.streamTextChat(
                    config: config,
                    systemPrompt: sysPrompt,
                    userText: text,
                    disableThinking: true
                ) { [weak self] chunk in
                    accumulated += chunk
                    self?.onTranslationResult?("🔊 \(text)", accumulated)
                }
                await emitStatus("🔊 音频同传已更新 · \(Self.timeStamp())")
            } catch {
                if LLMClient.isCancellationError(error) {
                    return
                }
                await emitError(error.localizedDescription)
            }
        }
    }

    // MARK: - Low-level PCM & WAV Utilities

    private static func extractMonoFloat32(from sampleBuffer: CMSampleBuffer) -> (samples: [Float], sampleRate: Double)? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000.0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var blockBuffer: CMBlockBuffer?
        var neededSize: Int = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, neededSize > 0 else { return nil }
        let listSize = max(MemoryLayout<AudioBufferList>.size, neededSize)
        let rawListPtr = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawListPtr.deallocate() }
        let audioBufferListPtr = rawListPtr.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: audioBufferListPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferListPtr)
        guard !buffers.isEmpty else { return nil }

        if isFloat {
            if isNonInterleaved {
                guard buffers[0].mData != nil else { return nil }
                let frameCount = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                guard frameCount > 0 else { return nil }
                var mono = [Float](repeating: 0, count: frameCount)
                let bufCount = buffers.count
                for b in 0..<bufCount {
                    guard let ptr = buffers[b].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let n = min(frameCount, Int(buffers[b].mDataByteSize) / MemoryLayout<Float>.size)
                    for i in 0..<n {
                        mono[i] += ptr[i]
                    }
                }
                let inv = 1.0 / Float(max(1, bufCount))
                for i in 0..<frameCount { mono[i] *= inv }
                return (mono, sampleRate)
            } else {
                guard let data = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return nil }
                let totalFloats = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let frameCount = totalFloats / channels
                guard frameCount > 0 else { return nil }
                var mono = [Float](repeating: 0, count: frameCount)
                let inv = 1.0 / Float(channels)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += data[i * channels + c]
                    }
                    mono[i] = sum * inv
                }
                return (mono, sampleRate)
            }
        } else if asbd.mBitsPerChannel == 16 {
            guard let data = buffers[0].mData?.assumingMemoryBound(to: Int16.self) else { return nil }
            let totalSamples = Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size
            let frameCount = isNonInterleaved ? totalSamples : (totalSamples / channels)
            guard frameCount > 0 else { return nil }
            var mono = [Float](repeating: 0, count: frameCount)
            for i in 0..<frameCount {
                if isNonInterleaved {
                    mono[i] = Float(data[i]) / 32768.0
                } else {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += Float(data[i * channels + c]) / 32768.0
                    }
                    mono[i] = sum / Float(channels)
                }
            }
            return (mono, sampleRate)
        }

        return nil
    }

    private static func makeWAVData(pcm16kMono: [Int16], sampleRate: UInt32) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = UInt32(pcm16kMono.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var data = Data(capacity: 44 + Int(dataSize))
        data.append("RIFF".data(using: .ascii)!)
        data.append(littleEndian: chunkSize)
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        data.append(littleEndian: UInt32(16))
        data.append(littleEndian: UInt16(1)) // PCM
        data.append(littleEndian: numChannels)
        data.append(littleEndian: sampleRate)
        data.append(littleEndian: byteRate)
        data.append(littleEndian: blockAlign)
        data.append(littleEndian: bitsPerSample)
        data.append("data".data(using: .ascii)!)
        data.append(littleEndian: dataSize)

        pcm16kMono.withUnsafeBytes { rawBuf in
            data.append(rawBuf.bindMemory(to: UInt8.self))
        }
        return data
    }

    private func emitStatus(_ text: String) async {
        await MainActor.run { [weak self] in
            self?.onStatusUpdate?(text)
        }
    }

    private func emitError(_ text: String) async {
        await MainActor.run { [weak self] in
            self?.onError?(text)
        }
    }

    /// Strips model-emitted timestamp brackets like `[0.32, 1.76]` and filters out silence markers like `[ SILENCE ]`.
    private static func sanitizeAudioSubtitle(_ raw: String, isPartial: Bool) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // While streaming, hold off if we are still inside an opening bracket tag (e.g. "[0.32," or "[ SIL")
        if isPartial {
            if let first = text.first, "[(（【".contains(first) {
                let hasClosing = text.contains("]") || text.contains(")") || text.contains("）") || text.contains("】")
                if !hasClosing && text.count < 24 {
                    return nil
                }
            }
            let compactPrefix = text.uppercased().filter { $0.isLetter }
            if !compactPrefix.isEmpty && "SILENCE".hasPrefix(compactPrefix) {
                return nil
            }
        }

        // Remove timestamp brackets like [0.32, 1.76], [00:01 - 00:03], (0.5s-2.1s)
        text = text.replacingOccurrences(
            of: #"[\[\(（【]\s*\d+(?:[:\.]\d+)*(?:\s*s)?(?:\s*[-,~～到]\s*\d+(?:[:\.]\d+)*(?:\s*s)?)?\s*[\]\)）】]\s*"#,
            with: "",
            options: .regularExpression
        )
        // Remove any [ SILENCE ] / 【SILENCE】 / (silence) tags
        text = text.replacingOccurrences(
            of: #"[\[\(（【]?\s*SILENCE\s*[\]\)）】]?"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let compact = text.uppercased().filter { !$0.isWhitespace && !"[]()（）【】。.,!！".contains($0) }
        if compact.isEmpty || compact == "SILENCE" || compact == "无" || compact == "无人声" || compact == "静音" {
            return nil
        }
        return text
    }

    private static func extractLatestSentence(from text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        let tail = String(trimmed.suffix(maxChars))
        if let idx = tail.firstIndex(where: { ".!?。！？\n".contains($0) }) {
            let after = tail[tail.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if after.count >= 12 {
                return after
            }
        }
        return tail
    }

    private static func timeStamp() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: Date())
    }
}

extension SystemAudioLiveTranslator: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }
        handleIncomingAudioSampleBuffer(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.onError?("系统音频采集中断：\(error.localizedDescription)")
        }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { raw in
            append(raw.bindMemory(to: UInt8.self))
        }
    }
}
