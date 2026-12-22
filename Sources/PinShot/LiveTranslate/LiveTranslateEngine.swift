import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

@MainActor
final class LiveTranslateEngine {
    private let audioTranslator = SystemAudioLiveTranslator()
    private var pollingTask: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?

    private var lastFingerprint: String = ""
    private var lastTranslatedSignature: String = ""
    private var translationCache: [String: String] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries = 300

    private var forceNextTick = false
    private var consecutiveEmptyOCRTicks = 0
    private var lastVisionThumbnail: [UInt8]?
    private var activeRegion: LiveTranslateWatchRegion?
    private weak var activeState: LiveTranslateState?

    func start(
        region: LiveTranslateWatchRegion,
        state: LiveTranslateState,
        excludedWindowIDsProvider: @escaping @MainActor () -> [CGWindowID]
    ) {
        stop()
        activeRegion = region
        activeState = state
        lastFingerprint = ""
        lastTranslatedSignature = ""
        forceNextTick = true
        consecutiveEmptyOCRTicks = 0
        lastVisionThumbnail = nil
        state.isListeningSystemAudio = false
        state.audioLevel = 0

        configureAudioCallbacks(state: state)

        if state.sourceMode == .systemAudioOnly {
            startSystemAudioListening(region: region, state: state)
        }

        pollingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled && state.isActive {
                if !state.isPaused {
                    switch state.sourceMode {
                    case .systemAudioOnly:
                        if !self.audioTranslator.isRunning {
                            self.startSystemAudioListening(region: region, state: state)
                        }
                    case .visionDirect:
                        if self.audioTranslator.isRunning {
                            self.stopSystemAudioListening(state: state)
                        }
                        let excludedIDs = excludedWindowIDsProvider()
                        await self.processVisionDirectTick(
                            region: region,
                            state: state,
                            excludedWindowIDs: excludedIDs
                        )
                    case .screenTextOnly:
                        if self.audioTranslator.isRunning {
                            self.stopSystemAudioListening(state: state)
                        }
                        let excludedIDs = excludedWindowIDsProvider()
                        await self.processSingleTick(
                            region: region,
                            state: state,
                            excludedWindowIDs: excludedIDs
                        )
                    case .autoFallbackAudio:
                        let excludedIDs = excludedWindowIDsProvider()
                        await self.processSingleTick(
                            region: region,
                            state: state,
                            excludedWindowIDs: excludedIDs
                        )
                    }
                }

                let sleepNs = UInt64(max(0.35, state.interval.rawValue) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    func handleSourceModeChanged(state: LiveTranslateState) {
        translationTask?.cancel()
        translationTask = nil
        state.isTranslating = false
        state.errorMessage = nil
        lastFingerprint = ""
        lastTranslatedSignature = ""
        lastVisionThumbnail = nil
        consecutiveEmptyOCRTicks = 0
        forceNextTick = true

        switch state.sourceMode {
        case .systemAudioOnly:
            syncAudioSettings(state: state)
        case .visionDirect, .screenTextOnly:
            if audioTranslator.isRunning {
                stopSystemAudioListening(state: state)
            }
            state.statusText = state.sourceMode == .visionDirect ? "看图直译 · 正在识别画面..." : "仅画面文字 · 正在识别..."
        case .autoFallbackAudio:
            if audioTranslator.isRunning {
                stopSystemAudioListening(state: state)
            }
            state.statusText = "自动模式 · 正在监听画面..."
        }
    }

    func syncAudioSettings(state: LiveTranslateState) {
        audioTranslator.updateParameters(
            targetLanguage: state.targetLanguage,
            speechLocale: state.audioLocale,
            interval: state.interval,
            isPaused: state.isPaused
        )
        guard let region = activeRegion else { return }
        if state.sourceMode == .systemAudioOnly && !state.isPaused && !audioTranslator.isRunning {
            startSystemAudioListening(region: region, state: state)
        } else if state.sourceMode == .screenTextOnly && audioTranslator.isRunning {
            stopSystemAudioListening(state: state)
        }
    }

    func requestImmediateRefresh() {
        forceNextTick = true
        lastFingerprint = ""
        lastVisionThumbnail = nil
    }

    func clearCacheForLanguageChange() {
        translationCache.removeAll()
        cacheOrder.removeAll()
        lastFingerprint = ""
        lastTranslatedSignature = ""
        lastVisionThumbnail = nil
        forceNextTick = true
        if let state = activeState {
            syncAudioSettings(state: state)
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        translationTask?.cancel()
        translationTask = nil
        audioTranslator.stop()
        if let state = activeState {
            state.isListeningSystemAudio = false
            state.audioLevel = 0
        }
        activeRegion = nil
        activeState = nil
    }

    private func configureAudioCallbacks(state: LiveTranslateState) {
        audioTranslator.onStatusUpdate = { [weak state] status in
            guard let state, state.isActive, state.isListeningSystemAudio else { return }
            state.statusText = status
        }
        audioTranslator.onAudioLevelUpdate = { [weak state] level in
            guard let state, state.isActive, state.isListeningSystemAudio else { return }
            state.audioLevel = level
        }
        audioTranslator.onTranslationResult = { [weak state] original, translated in
            guard let state, state.isActive, state.isListeningSystemAudio else { return }
            state.errorMessage = nil
            state.combinedOriginal = original
            state.combinedTranslation = translated
            // Provide a clean bottom-center overlay block so In-Place mode also renders audio subtitles!
            state.blocks = [
                LiveTextBlock(
                    id: 9999,
                    originalText: original,
                    translatedText: translated,
                    normalizedRect: CGRect(x: 0.08, y: 0.78, width: 0.84, height: 0.16)
                )
            ]
        }
        audioTranslator.onError = { [weak state] errMsg in
            guard let state, state.isActive, state.isListeningSystemAudio else { return }
            state.errorMessage = errMsg
        }
    }

    private func startSystemAudioListening(region: LiveTranslateWatchRegion, state: LiveTranslateState) {
        guard !audioTranslator.isRunning else { return }
        state.isListeningSystemAudio = true
        state.errorMessage = nil
        state.statusText = state.sourceMode == .autoFallbackAudio
            ? "🔊 未检测到画面字幕，已自动切换系统音频翻译..."
            : "🔊 正在监听电脑系统声音..."

        let lang = state.targetLanguage
        let loc = state.audioLocale
        let iv = state.interval
        let displayID = region.screen.displayID
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.audioTranslator.start(displayID: displayID, targetLanguage: lang, speechLocale: loc, interval: iv)
        }
    }

    private func stopSystemAudioListening(state: LiveTranslateState) {
        audioTranslator.stop()
        state.isListeningSystemAudio = false
        state.audioLevel = 0
    }

    // MARK: - Vision Direct Mode (Pixel-Diff Gated Multimodal LLM for Stylized/Variety Subtitles)

    private func processVisionDirectTick(
        region: LiveTranslateWatchRegion,
        state: LiveTranslateState,
        excludedWindowIDs: [CGWindowID]
    ) async {
        guard !state.isTranslating else { return }
        do {
            guard let cgImage = try await captureRegionFrame(region: region, excludedWindowIDs: excludedWindowIDs) else {
                return
            }
            if Task.isCancelled || !state.isActive || state.isPaused || state.sourceMode != .visionDirect {
                return
            }

            let thumb = Self.grayscaleThumbnail(from: cgImage, width: 48, height: 24)
            let shouldForce = forceNextTick
            forceNextTick = false

            if !shouldForce, let prev = lastVisionThumbnail {
                let diff = Self.meanPixelDifference(prev, thumb)
                if diff < 0.045 {
                    state.statusText = "看图直译监听中 · 画面无变化"
                    return
                }
            }
            lastVisionThumbnail = thumb

            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            let settings = AppSettings.shared
            let model = settings.visionModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? settings.textModel
                : settings.visionModel
            let config = LLMRequestConfig(baseURL: settings.baseURL, apiKey: settings.apiKey, model: model)
            let lang = state.targetLanguage

            let prompt = "识别并翻译图中的字幕或主要文字（含艺术花字/日韩英文字幕）。\(lang.promptInstruction) 只输出纯译文，不要时间戳、方括号、引号或解释；完全无文字只回 NONE"

            translationTask?.cancel()
            state.isTranslating = true
            state.errorMessage = nil
            state.statusText = "画面变化 · 视觉模型直译中..."

            translationTask = Task { @MainActor [weak self] in
                guard self != nil else { return }
                do {
                    var streamed = ""
                    let full = try await LLMClient.shared.streamVisionChat(
                        config: config,
                        image: nsImage,
                        prompt: prompt,
                        maxDimension: 1024,
                        disableThinking: true,
                        maxTokens: 220
                    ) { chunk in
                        streamed += chunk
                        if let clean = Self.sanitizeVisionSubtitle(streamed, isPartial: true) {
                            state.combinedOriginal = ""
                            state.combinedTranslation = clean
                        }
                    }
                    if Task.isCancelled || !state.isActive { return }
                    guard let cleaned = Self.sanitizeVisionSubtitle(full, isPartial: false) else {
                        state.statusText = "看图直译 · 未发现字幕"
                        if !Task.isCancelled {
                            state.isTranslating = false
                        }
                        return
                    }
                    state.combinedOriginal = ""
                    state.combinedTranslation = cleaned
                    state.blocks = [
                        LiveTextBlock(
                            id: 8888,
                            originalText: "",
                            translatedText: cleaned,
                            normalizedRect: CGRect(x: 0.05, y: 0.72, width: 0.90, height: 0.24)
                        )
                    ]
                    state.statusText = "看图直译已更新 · \(Self.currentTimeString())"
                } catch {
                    if Self.isCancellation(error) {
                        // Superseded by newer frame — never show "已取消" as an error
                    } else {
                        state.errorMessage = error.localizedDescription
                        state.statusText = "看图直译出错"
                    }
                }
                if !Task.isCancelled {
                    state.isTranslating = false
                }
            }
        } catch {
            if !Self.isCancellation(error) {
                state.errorMessage = error.localizedDescription
                state.statusText = "画面捕获异常"
            }
        }
    }

    private static func grayscaleThumbnail(from cgImage: CGImage, width: Int, height: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bytesPerRow: width,
                   space: colorSpace,
                   bitmapInfo: CGImageAlphaInfo.none.rawValue
               ) {
                ctx.interpolationQuality = .low
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        return bytes
    }

    private static func meanPixelDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 1.0 }
        var total = 0
        for i in 0..<n {
            total += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(total) / (Double(n) * 255.0)
    }

    // MARK: - Frame Capture + Vision OCR + Diff + Batched LLM Translate

    private func processSingleTick(
        region: LiveTranslateWatchRegion,
        state: LiveTranslateState,
        excludedWindowIDs: [CGWindowID]
    ) async {
        do {
            guard let cgImage = try await captureRegionFrame(region: region, excludedWindowIDs: excludedWindowIDs) else {
                return
            }
            if Task.isCancelled || !state.isActive || state.isPaused || state.sourceMode != .visionDirect {
                return
            }

            // Always use .accurate because Apple Vision .fast drops Japanese/Chinese/Korean characters!
            let rawLines = await Task.detached(priority: .userInitiated) {
                Self.recognizeTextBlocks(in: cgImage)
            }.value

            if Task.isCancelled || !state.isActive || state.isPaused || (state.sourceMode != .screenTextOnly && state.sourceMode != .autoFallbackAudio) {
                return
            }

            let grouped = Self.groupNearbyLines(rawLines)
            let targetLang = state.targetLanguage
            let filtered = grouped.filter { block in
                Self.isWorthTranslating(block.originalText, targetLanguage: targetLang)
            }

            if filtered.isEmpty {
                consecutiveEmptyOCRTicks += 1
                if state.sourceMode == .autoFallbackAudio {
                    // Auto-fallback to system audio if screen region has no subtitles for 2 consecutive ticks!
                    if consecutiveEmptyOCRTicks >= 2 {
                        if !audioTranslator.isRunning {
                            startSystemAudioListening(region: region, state: state)
                        }
                    } else if !state.isListeningSystemAudio {
                        state.statusText = "未检测到字幕，准备切换系统音频..."
                    }
                } else {
                    if !state.blocks.isEmpty {
                        state.blocks = []
                        state.combinedOriginal = ""
                        state.combinedTranslation = ""
                        lastFingerprint = ""
                    }
                    state.statusText = "监听中 · 未检测到文字"
                }
                return
            }

            // Screen subtitles/text detected -> switch back from audio fallback to OCR cleanly!
            consecutiveEmptyOCRTicks = 0
            if state.sourceMode == .autoFallbackAudio && audioTranslator.isRunning {
                stopSystemAudioListening(state: state)
                lastFingerprint = ""
            }

            let fingerprint = filtered.map { Self.normalizeForDiff($0.originalText) }.joined(separator: "\n")
            let shouldForce = forceNextTick
            forceNextTick = false

            if !shouldForce && Self.isNearlyIdentical(fingerprint, lastFingerprint) {
                if !state.isTranslating {
                    state.statusText = "监听中 · 画面无变化"
                }
                return
            }
            lastFingerprint = fingerprint

            let cachePrefix = targetLang.rawValue + "::"

            // Fill from instant LRU cache first
            var resolvedBlocks = filtered
            var missingIndices: [Int] = []
            for i in resolvedBlocks.indices {
                let key = cachePrefix + resolvedBlocks[i].originalText
                if let cached = translationCache[key] {
                    resolvedBlocks[i].translatedText = cached
                } else {
                    missingIndices.append(i)
                }
            }

            state.combinedOriginal = resolvedBlocks.map { $0.originalText }.joined(separator: "\n")

            // If 100% cache hit -> instant zero-token update!
            if missingIndices.isEmpty {
                state.blocks = resolvedBlocks
                state.combinedTranslation = resolvedBlocks.map { $0.translatedText }.joined(separator: "\n")
                state.errorMessage = nil
                state.statusText = "实时同步 · 本地缓存秒出"
                return
            }

            // Show cached blocks immediately while translating uncached ones
            if resolvedBlocks.contains(where: { !$0.translatedText.isEmpty }) {
                state.blocks = resolvedBlocks
            }

            let signature = cachePrefix + fingerprint
            if !shouldForce && signature == lastTranslatedSignature && state.isTranslating {
                return
            }
            lastTranslatedSignature = signature

            translationTask?.cancel()
            state.isTranslating = true
            state.errorMessage = nil
            state.statusText = "检测到变化 · 正在翻译..."

            let textsToTranslate = missingIndices.map { resolvedBlocks[$0].originalText }
            let capturedBlocks = resolvedBlocks
            let capturedMissing = missingIndices
            let capturedTargetLang = targetLang
            let isSubtitleMode = (state.displayMode == .subtitleWindow)

            translationTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let translatedList = try await self.translateBatch(
                        texts: textsToTranslate,
                        targetLanguage: capturedTargetLang,
                        streamToState: isSubtitleMode ? state : nil
                    )

                    if Task.isCancelled || !state.isActive { return }

                    var finalBlocks = capturedBlocks
                    for (offset, blockIdx) in capturedMissing.enumerated() {
                        let translated = offset < translatedList.count ? translatedList[offset] : textsToTranslate[offset]
                        finalBlocks[blockIdx].translatedText = translated
                        self.storeCache(key: cachePrefix + finalBlocks[blockIdx].originalText, value: translated)
                    }

                    state.blocks = finalBlocks
                    state.combinedTranslation = finalBlocks.map { $0.translatedText }.joined(separator: "\n")
                    state.statusText = "实时翻译已更新 · \(Self.currentTimeString())"
                    state.errorMessage = nil
                } catch {
                    if Self.isCancellation(error) {
                        // Superseded by newer screen text — ignore silently
                    } else {
                        state.errorMessage = error.localizedDescription
                        state.statusText = "翻译出错"
                    }
                }
                if !Task.isCancelled {
                    state.isTranslating = false
                }
            }
        } catch {
            if !Self.isCancellation(error) {
                state.errorMessage = error.localizedDescription
                state.statusText = "画面捕获异常"
            }
        }
    }

    private func captureRegionFrame(
        region: LiveTranslateWatchRegion,
        excludedWindowIDs: [CGWindowID]
    ) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayID = region.screen.displayID
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            return nil
        }

        let excludedSet = Set(excludedWindowIDs)
        let excludedWindows = content.windows.filter { excludedSet.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)

        let sourceRect = region.effectiveTopLeftRect
        let scale = min(2.0, region.screen.backingScaleFactor)
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(16, Int(round(sourceRect.width * scale)))
        config.height = max(16, Int(round(sourceRect.height * scale)))
        config.showsCursor = false
        config.capturesAudio = false

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    // MARK: - Batched LLM Translation

    private func translateBatch(
        texts: [String],
        targetLanguage: TargetLanguage,
        streamToState: LiveTranslateState?
    ) async throws -> [String] {
        let settings = AppSettings.shared
        // Avoid sending pure-text translation to OCR-only models like qwen3.5-ocr
        let model = LLMClient.effectiveTextModel(
            textModel: settings.textModel,
            visionModel: settings.visionModel
        )
        let config = LLMRequestConfig(
            baseURL: settings.baseURL,
            apiKey: settings.apiKey,
            model: model
        )

        if texts.count == 1 {
            let sysPrompt = "你是一个极速精准的实时屏幕翻译器。\(targetLanguage.promptInstruction) 只输出最终译文，不要任何解释、引号或前缀。"
            if let state = streamToState {
                state.combinedTranslation = ""
                let full = try await LLMClient.shared.streamTextChat(
                    config: config,
                    systemPrompt: sysPrompt,
                    userText: texts[0],
                    disableThinking: true
                ) { chunk in
                    state.combinedTranslation += chunk
                }
                return [full.trimmingCharacters(in: .whitespacesAndNewlines)]
            } else {
                let full = try await LLMClient.shared.streamTextChat(
                    config: config,
                    systemPrompt: sysPrompt,
                    userText: texts[0],
                    disableThinking: true,
                    onChunk: { _ in }
                )
                return [full.trimmingCharacters(in: .whitespacesAndNewlines)]
            }
        }

        // Multiple blocks -> numbered lines for accurate 1-to-1 coordinate mapping!
        let numberedInput = texts.enumerated()
            .map { "[\($0.offset + 1)] \($0.element.replacingOccurrences(of: "\n", with: " "))" }
            .joined(separator: "\n")

        let sysPrompt = """
你是实时屏幕翻译引擎。\(targetLanguage.promptInstruction)
输入包含 \(texts.count) 条带编号 [1]..[\(texts.count)] 的屏幕文本块。
请严格按相同编号逐条输出译文，每条一行，格式为：
[1] 译文1
[2] 译文2
要求：简洁自然、忠实原意，绝对不要合并或遗漏编号，不要输出多余说明。
"""

        var liveStreamBuffer = ""
        let rawReply = try await LLMClient.shared.streamTextChat(
            config: config,
            systemPrompt: sysPrompt,
            userText: numberedInput,
            disableThinking: true
        ) { chunk in
            guard let state = streamToState else { return }
            liveStreamBuffer += chunk
            // Stream cleaned lines immediately into subtitle window without waiting for full batch
            let cleanedLines = liveStreamBuffer
                .components(separatedBy: .newlines)
                .map { line -> String in
                    let t = line.trimmingCharacters(in: .whitespaces)
                    if let r = t.range(of: #"^\[?\d+\]?[\.\:\)\s]+"#, options: .regularExpression) {
                        return String(t[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                    }
                    return t
                }
                .filter { !$0.isEmpty }
            if !cleanedLines.isEmpty {
                state.combinedTranslation = cleanedLines.joined(separator: "\n")
            }
        }

        return Self.parseNumberedTranslations(rawReply, expectedCount: texts.count, fallbacks: texts)
    }

    private static func parseNumberedTranslations(_ reply: String, expectedCount: Int, fallbacks: [String]) -> [String] {
        var result = fallbacks
        let lines = reply.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var matchedAny = false
        for line in lines {
            if let range = line.range(of: #"^\[?(\d+)\]?[\.\:\)\s]+"#, options: .regularExpression) {
                let prefix = String(line[range])
                let digits = prefix.filter { $0.isNumber }
                if let idx = Int(digits), idx >= 1, idx <= expectedCount {
                    let translated = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !translated.isEmpty {
                        result[idx - 1] = translated
                        matchedAny = true
                    }
                }
            }
        }

        if !matchedAny && lines.count == expectedCount {
            return lines
        }
        return result
    }

    // MARK: - Vision OCR & Smart Block Grouping

    nonisolated private static func recognizeTextBlocks(in cgImage: CGImage) -> [LiveTextBlock] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["ja-JP", "zh-Hans", "zh-Hant", "en-US", "ko-KR", "fr-FR", "de-DE", "es-ES"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results else {
            return []
        }

        var blocks: [LiveTextBlock] = []
        for (idx, obs) in observations.enumerated() {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let bb = obs.boundingBox
            let topLeftRect = CGRect(
                x: bb.origin.x,
                y: 1.0 - bb.origin.y - bb.height,
                width: bb.width,
                height: bb.height
            )
            blocks.append(LiveTextBlock(id: idx, originalText: text, translatedText: "", normalizedRect: topLeftRect))
        }

        // Sort top-to-bottom, left-to-right
        return blocks.sorted {
            if abs($0.normalizedRect.minY - $1.normalizedRect.minY) > 0.018 {
                return $0.normalizedRect.minY < $1.normalizedRect.minY
            }
            return $0.normalizedRect.minX < $1.normalizedRect.minX
        }
    }

    /// Merges adjacent OCR lines belonging to the same paragraph or multi-line subtitle into coherent blocks.
    private static func groupNearbyLines(_ lines: [LiveTextBlock]) -> [LiveTextBlock] {
        guard !lines.isEmpty else { return [] }
        var groups: [(texts: [String], rect: CGRect)] = []

        for line in lines {
            var mergedIndex: Int?
            for i in groups.indices {
                let g = groups[i]
                let vGap = line.normalizedRect.minY - g.rect.maxY
                let avgH = max(line.normalizedRect.height, 0.015)
                let horizontalOverlap = min(g.rect.maxX, line.normalizedRect.maxX) - max(g.rect.minX, line.normalizedRect.minX)
                let leftAligned = abs(g.rect.minX - line.normalizedRect.minX) < 0.08
                let centerAligned = abs(g.rect.midX - line.normalizedRect.midX) < 0.08

                if vGap >= -avgH * 0.45 && vGap <= avgH * 1.15 && (horizontalOverlap > 0 || leftAligned || centerAligned) {
                    // Prevent merging overly huge full-screen blocks
                    if g.texts.count < 5 && (g.rect.union(line.normalizedRect).height < 0.32) {
                        mergedIndex = i
                        break
                    }
                }
            }

            if let idx = mergedIndex {
                groups[idx].texts.append(line.originalText)
                groups[idx].rect = groups[idx].rect.union(line.normalizedRect)
            } else {
                groups.append(([line.originalText], line.normalizedRect))
            }
        }

        // Cap to top 18 most meaningful blocks for crisp real-time overlay
        return groups.prefix(18).enumerated().map { idx, g in
            LiveTextBlock(
                id: idx,
                originalText: g.texts.joined(separator: " "),
                translatedText: "",
                normalizedRect: g.rect
            )
        }
    }

    private static func isWorthTranslating(_ text: String, targetLanguage: TargetLanguage) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return false }
        let hasLetter = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        guard hasLetter else { return false }

        // If target is Simplified Chinese, skip text that is already purely Chinese (no kana/hangul/latin words)
        if targetLanguage == .zhCN {
            var hanCount = 0
            var foreignCount = 0
            for scalar in trimmed.unicodeScalars {
                let v = scalar.value
                // Hiragana / Katakana / Hangul / ASCII letters
                if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                    foreignCount += 1
                } else if (0x4E00...0x9FFF).contains(v) {
                    hanCount += 1
                }
            }
            if hanCount > 0 && foreignCount == 0 {
                return false
            }
        }
        return true
    }

    private static func normalizeForDiff(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    /// Treats tiny 1-2 char OCR jitter on long text as unchanged to avoid unnecessary LLM calls and flicker.
    private static func isNearlyIdentical(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard !a.isEmpty, !b.isEmpty else { return false }
        let lenDiff = abs(a.count - b.count)
        let maxLen = max(a.count, b.count)
        if maxLen < 12 { return false }
        if Double(lenDiff) / Double(maxLen) > 0.08 { return false }

        // Fast prefix + suffix + character overlap check
        let setA = Set(a)
        let setB = Set(b)
        let shared = setA.intersection(setB).count
        let unionCount = max(1, setA.union(setB).count)
        let jaccard = Double(shared) / Double(unionCount)
        if jaccard < 0.92 { return false }

        let aChars = Array(a)
        let bChars = Array(b)
        let minLen = min(aChars.count, bChars.count)
        var samePositions = 0
        for i in 0..<minLen where aChars[i] == bChars[i] {
            samePositions += 1
        }
        return Double(samePositions) / Double(maxLen) >= 0.93
    }

    private func storeCache(key: String, value: String) {
        if translationCache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > maxCacheEntries {
                let oldest = cacheOrder.removeFirst()
                translationCache.removeValue(forKey: oldest)
            }
        }
        translationCache[key] = value
    }

    private static func sanitizeVisionSubtitle(_ raw: String, isPartial: Bool) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if isPartial {
            if let first = text.first, "[(（【".contains(first) {
                let hasClosing = text.contains("]") || text.contains(")") || text.contains("）") || text.contains("】")
                if !hasClosing && text.count < 16 {
                    return nil
                }
            }
            let letters = text.uppercased().filter { $0.isLetter }
            if !letters.isEmpty && "NONE".hasPrefix(letters) {
                return nil
            }
        }

        text = text.replacingOccurrences(
            of: #"[\[\(（【]?\s*NONE\s*[\]\)）】]?"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let compact = text.uppercased().filter { !$0.isWhitespace && !"[]()（）【】。.,!！".contains($0) }
        if compact.isEmpty || compact == "NONE" || compact == "无" || compact == "无文字" || compact == "无字幕" {
            return nil
        }
        return text
    }

    private static func isCancellation(_ error: Error) -> Bool {
        LLMClient.isCancellationError(error)
    }

    private static func currentTimeString() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: Date())
    }
}
