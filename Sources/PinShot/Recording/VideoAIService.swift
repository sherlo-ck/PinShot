import AppKit
import Foundation
import Vision

enum VideoAIError: LocalizedError {
    case invalidPlanJSON(String)
    case noFramesExtracted

    var errorDescription: String? {
        switch self {
        case .invalidPlanJSON(let raw):
            return "AI 返回的剪辑指令解析失败，请重试或换一种描述方式。\n原始回复：\(raw.prefix(200))"
        case .noFramesExtracted:
            return "未能从视频中提取到有效画面帧。"
        }
    }
}

struct VideoTextTimelineEntry: Identifiable {
    let id = UUID()
    let timeSeconds: Double
    let text: String

    var formattedTime: String {
        let total = max(0, Int(timeSeconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

final class VideoAIService {
    static let shared = VideoAIService()
    private init() {}

    // MARK: - 1. Natural Language Instruction -> Structured VideoEditPlan

    func parseNaturalLanguageInstruction(
        instruction: String,
        metadata: VideoMetadata,
        currentPlan: VideoEditPlan,
        previewFrame: NSImage?
    ) async throws -> VideoEditPlan {
        let settings = await MainActor.run { AppSettings.shared }
        let existingJSON: String
        if let data = try? JSONEncoder().encode(currentPlan),
           let str = String(data: data, encoding: .utf8) {
            existingJSON = str
        } else {
            existingJSON = "{}"
        }

        let prompt = """
你是一个 macOS 录屏后期剪辑助手。请将用户的自然语言指令解析为严格的 JSON 剪辑配置。

当前视频信息：
- 时长：\(String(format: "%.2f", metadata.duration)) 秒
- 分辨率：\(Int(metadata.naturalSize.width)) × \(Int(metadata.naturalSize.height))
- 是否有音轨：\(metadata.hasAudio ? "是" : "否")

当前已有的编辑计划（请在保留用户未要求修改的字段基础上增量更新；若用户要求清除/重置某项，则置为 null 或空数组）：
\(existingJSON)

用户指令：
\(instruction)

请严格只输出一个合法的 JSON 对象（不要输出任何 Markdown 代码块或多余文字），Schema 如下：
{
  "trimStart": number 或 null,
  "trimEnd": number 或 null,
  "speed": number (0.5 到 3.0，默认 1.0),
  "muteAudio": boolean,
  "watermark": {
    "text": string,
    "position": "top_left" | "top_right" | "bottom_left" | "bottom_right" | "center" | "tiled",
    "opacity": number (0.1 到 1.0，平铺建议 0.25~0.4，角落建议 0.7~0.85),
    "fontSize": number (16 到 64，默认 28),
    "colorHex": string (如 "#FFFFFF", "#FF3B30", "#000000")
  } 或 null,
  "blurRegions": [
    {
      "label": string (中文简短说明),
      "x": number (0~1，左上角归一化横坐标),
      "y": number (0~1，左上角归一化纵坐标),
      "width": number (0~1，归一化宽度),
      "height": number (0~1，归一化高度),
      "startTime": number 或 null,
      "endTime": number 或 null,
      "intensity": number (14~36，默认 22)
    }
  ],
  "outputFormat": "mp4" | "gif",
  "maxWidth": number 或 null (导出 GIF 建议 720，普通 MP4 为 null),
  "gifFPS": number (8 到 18，默认 12),
  "aiExplanation": string (用一句简短中文总结你即将执行的修改)
}

坐标参考提示：
- 若附带了视频画面截图，并且用户要求给某个具体元素（如头像、侧边栏、标题栏、二维码、底部通知等）打码，请直接根据截图画面估算出较准确的归一化坐标 (x, y, width, height)。
- 若用户说“剪掉前2秒”，则 trimStart = 2.0；若说“剪掉最后3秒”，则 trimEnd = \(String(format: "%.2f", max(0.5, metadata.duration - 3.0)))。
"""

        let rawReply: String
        let visionModel = await MainActor.run { settings.visionModel.trimmingCharacters(in: .whitespacesAndNewlines) }
        let textModel = await MainActor.run { settings.textModel.trimmingCharacters(in: .whitespacesAndNewlines) }
        let baseURL = await MainActor.run { settings.baseURL }
        let apiKey = await MainActor.run { settings.apiKey }

        let effectiveText = LLMClient.effectiveTextModel(textModel: textModel, visionModel: visionModel)

        if let frame = previewFrame, !visionModel.isEmpty, !LLMClient.isDeepSeekBaseURL(baseURL) {
            let config = LLMRequestConfig(baseURL: baseURL, apiKey: apiKey, model: visionModel)
            do {
                rawReply = try await LLMClient.shared.streamVisionChat(
                    config: config,
                    image: frame,
                    prompt: prompt,
                    onChunk: { _ in }
                )
            } catch {
                if LLMClient.isCancellationError(error) { throw error }
                // Fallback to text model if vision model fails on image input
                let fallbackConfig = LLMRequestConfig(baseURL: baseURL, apiKey: apiKey, model: effectiveText)
                rawReply = try await LLMClient.shared.streamTextChat(
                    config: fallbackConfig,
                    userText: prompt,
                    onChunk: { _ in }
                )
            }
        } else {
            let config = LLMRequestConfig(baseURL: baseURL, apiKey: apiKey, model: effectiveText)
            rawReply = try await LLMClient.shared.streamTextChat(
                config: config,
                userText: prompt,
                onChunk: { _ in }
            )
        }

        return try decodeEditPlan(from: rawReply, duration: metadata.duration)
    }

    private func decodeEditPlan(from rawText: String, duration: Double) throws -> VideoEditPlan {
        let jsonStr = extractJSONObjectString(from: rawText)
        guard let data = jsonStr.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoAIError.invalidPlanJSON(rawText)
        }

        var plan = VideoEditPlan()

        if let ts = dict["trimStart"] as? Double, ts > 0.01, ts < duration {
            plan.trimStart = ts
        } else if let ts = dict["trimStart"] as? Int, Double(ts) > 0.01, Double(ts) < duration {
            plan.trimStart = Double(ts)
        }

        if let te = dict["trimEnd"] as? Double, te > 0.1, te < duration - 0.05 {
            plan.trimEnd = te
        } else if let te = dict["trimEnd"] as? Int, Double(te) > 0.1, Double(te) < duration - 0.05 {
            plan.trimEnd = Double(te)
        }

        if let spd = (dict["speed"] as? NSNumber)?.doubleValue {
            plan.speed = min(max(0.5, spd), 3.0)
        }
        if let mute = dict["muteAudio"] as? Bool {
            plan.muteAudio = mute
        }
        if let fmtRaw = dict["outputFormat"] as? String, let fmt = VideoExportFormat(rawValue: fmtRaw.lowercased()) {
            plan.outputFormat = fmt
        }
        if let mw = (dict["maxWidth"] as? NSNumber)?.intValue, mw >= 160 {
            plan.maxWidth = mw
        }
        if let fps = (dict["gifFPS"] as? NSNumber)?.intValue {
            plan.gifFPS = min(max(5, fps), 20)
        }
        plan.aiExplanation = dict["aiExplanation"] as? String

        if let wmDict = dict["watermark"] as? [String: Any],
           let text = wmDict["text"] as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let pos = WatermarkPosition(rawValue: (wmDict["position"] as? String ?? "bottom_right").lowercased()) ?? .bottomRight
            let opacity = (wmDict["opacity"] as? NSNumber)?.doubleValue ?? (pos == .tiled ? 0.3 : 0.78)
            let fontSize = (wmDict["fontSize"] as? NSNumber)?.doubleValue ?? 28
            let colorHex = (wmDict["colorHex"] as? String) ?? "#FFFFFF"
            plan.watermark = WatermarkSpec(
                text: text,
                position: pos,
                opacity: min(max(0.08, opacity), 1.0),
                fontSize: min(max(14, fontSize), 72),
                colorHex: colorHex
            )
        }

        if let blurList = dict["blurRegions"] as? [[String: Any]] {
            var regions: [VideoBlurRegion] = []
            for item in blurList {
                guard let x = (item["x"] as? NSNumber)?.doubleValue,
                      let y = (item["y"] as? NSNumber)?.doubleValue,
                      let w = (item["width"] as? NSNumber)?.doubleValue,
                      let h = (item["height"] as? NSNumber)?.doubleValue else {
                    continue
                }
                let label = (item["label"] as? String) ?? "打码区域"
                let startT = (item["startTime"] as? NSNumber)?.doubleValue
                let endT = (item["endTime"] as? NSNumber)?.doubleValue
                let intensity = (item["intensity"] as? NSNumber)?.doubleValue ?? 22
                regions.append(
                    VideoBlurRegion(
                        label: label,
                        x: x,
                        y: y,
                        width: w,
                        height: h,
                        startTime: startT,
                        endTime: endT,
                        intensity: min(max(10, intensity), 45)
                    )
                )
            }
            plan.blurRegions = regions
        }

        return plan
    }

    // MARK: - 2. Sensitive Info Auto-Blur (Vision OCR + Regex + Optional LLM Semantic)

    private struct ObservedTextBox {
        let time: Double
        let text: String
        /// Top-left normalized rect [0, 1]
        let rect: CGRect
    }

    func detectSensitiveBlurRegions(
        videoURL: URL,
        duration: Double,
        customKeywords: [String],
        useAISemantic: Bool,
        onProgress: @escaping @MainActor (String) -> Void
    ) async throws -> [VideoBlurRegion] {
        let step = max(0.6, duration / 32.0)
        var sampleTimes: [Double] = []
        var t = 0.0
        while t < duration {
            sampleTimes.append(t)
            t += step
            if sampleTimes.count >= 36 { break }
        }
        if sampleTimes.isEmpty { sampleTimes = [0] }

        await onProgress("正在抽帧扫描画面 (\(sampleTimes.count) 帧)...")
        let frames = await VideoProcessorService.shared.extractSampleFrames(
            url: videoURL,
            times: sampleTimes,
            maxDimension: 1440
        )
        guard !frames.isEmpty else {
            throw VideoAIError.noFramesExtracted
        }

        await onProgress("正在使用本地 Vision OCR 定位文字坐标...")
        var observations: [ObservedTextBox] = []
        for (idx, frame) in frames.enumerated() {
            if Task.isCancelled { break }
            if idx % 4 == 0 {
                await onProgress("正在识别第 \(idx + 1)/\(frames.count) 帧文字...")
            }
            let boxes = recognizeTextBoxes(in: frame.cgImage)
            for box in boxes {
                observations.append(ObservedTextBox(time: frame.time, text: box.text, rect: box.rect))
            }
        }

        var aiFlaggedStrings: Set<String> = []
        if useAISemantic && !observations.isEmpty {
            let uniqueTexts = Array(Set(observations.map { $0.text })).sorted()
            let limited = Array(uniqueTexts.prefix(120))
            await onProgress("正在调用大模型语义识别敏感隐私文本...")
            if let flagged = try? await classifySensitiveTextsWithLLM(texts: limited) {
                aiFlaggedStrings = flagged
            }
        }

        var rawMatches: [(label: String, time: Double, rect: CGRect)] = []
        let cleanedKeywords = customKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for obs in observations {
            if let reason = matchSensitiveRule(text: obs.text, customKeywords: cleanedKeywords, aiFlagged: aiFlaggedStrings) {
                let padded = padRect(obs.rect, dx: 0.008, dy: 0.008)
                rawMatches.append((reason, obs.time, padded))
            }
        }

        let merged = mergeMatchesAcrossTime(rawMatches, step: step, totalDuration: duration)
        await onProgress(merged.isEmpty ? "扫描完成，未检测到敏感信息" : "扫描完成，发现 \(merged.count) 处敏感区域")
        return merged
    }

    private func recognizeTextBoxes(in cgImage: CGImage) -> [(text: String, rect: CGRect)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "en-US", "ja-JP", "ko-KR"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil,
              let results = request.results else {
            return []
        }

        return results.compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let str = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !str.isEmpty else { return nil }
            // Vision boundingBox is bottom-left normalized -> convert to top-left normalized
            let bb = obs.boundingBox
            let topLeftRect = CGRect(
                x: bb.origin.x,
                y: 1.0 - bb.origin.y - bb.height,
                width: bb.width,
                height: bb.height
            )
            return (str, topLeftRect)
        }
    }

    private func matchSensitiveRule(text: String, customKeywords: [String], aiFlagged: Set<String>) -> String? {
        // 1. Custom keywords
        for kw in customKeywords {
            if text.localizedCaseInsensitiveContains(kw) {
                return "关键词「\(kw)」"
            }
        }

        // 2. Built-in high-precision regexes
        let patterns: [(label: String, pattern: String)] = [
            ("API Key / Token", #"(sk-[A-Za-z0-9_\-]{16,}|AIza[0-9A-Za-z_\-]{25,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|Bearer\s+[A-Za-z0-9\._\-]{16,})"#),
            ("邮箱", #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#),
            ("手机号", #"(?<!\d)(?:\+?86[\-\s]?)?1[3-9]\d{9}(?!\d)"#),
            ("身份证号", #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#),
            ("银行卡号", #"(?<!\d)(?:62|4\d|5[1-5])\d{14,17}(?!\d)"#),
            ("IP 地址", #"(?<!\d)(?:(?:25[0-5]|2[0-4]\d|[01]?\d\d?)\.){3}(?:25[0-5]|2[0-4]\d|[01]?\d\d?)(?!\d)"#)
        ]

        for (label, pattern) in patterns {
            if text.range(of: pattern, options: .regularExpression) != nil {
                return label
            }
        }

        // 3. AI semantic flagged strings
        if aiFlagged.contains(text) {
            return "AI 识别隐私"
        }

        return nil
    }

    private func classifySensitiveTextsWithLLM(texts: [String]) async throws -> Set<String> {
        let settings = await MainActor.run { AppSettings.shared }
        let apiKey = await MainActor.run { settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
        let baseURL = await MainActor.run { settings.baseURL }
        guard !apiKey.isEmpty || LLMClient.isLocalBaseURL(baseURL) else { return [] }

        let model = await MainActor.run {
            LLMClient.effectiveTextModel(textModel: settings.textModel, visionModel: settings.visionModel)
        }
        let config = LLMRequestConfig(baseURL: baseURL, apiKey: apiKey, model: model)

        let numbered = texts.enumerated().map { "\($0.offset): \($0.element)" }.joined(separator: "\n")
        let prompt = """
以下是从录屏画面中 OCR 提取出的文字行。请找出其中属于个人隐私或敏感机密信息的行号（例如：密码、密钥、Token、私人手机号、邮箱、真实家庭地址、身份证/银行卡号、私密账号、敏感金额等；普通的软件界面菜单、按钮、通用代码关键字不算敏感信息）。

\(numbered)

请只返回一个 JSON 数组，包含需要打码的行号整数（如果没有敏感信息返回 []），例如：[2, 5, 11]。不要输出任何其他解释文字。
"""
        let reply = try await LLMClient.shared.streamTextChat(config: config, userText: prompt, onChunk: { _ in })
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let startIdx = trimmed.firstIndex(of: "["),
              let endIdx = trimmed.lastIndex(of: "]"),
              startIdx <= endIdx else {
            return []
        }
        let arrayStr = String(trimmed[startIdx...endIdx])
        guard let data = arrayStr.data(using: .utf8),
              let indices = try? JSONSerialization.jsonObject(with: data) as? [Int] else {
            return []
        }
        var flagged: Set<String> = []
        for idx in indices where idx >= 0 && idx < texts.count {
            flagged.insert(texts[idx])
        }
        return flagged
    }

    private func padRect(_ rect: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        let x = max(0, rect.minX - dx)
        let y = max(0, rect.minY - dy)
        let maxX = min(1, rect.maxX + dx)
        let maxY = min(1, rect.maxY + dy)
        return CGRect(x: x, y: y, width: max(0.01, maxX - x), height: max(0.01, maxY - y))
    }

    private func mergeMatchesAcrossTime(
        _ matches: [(label: String, time: Double, rect: CGRect)],
        step: Double,
        totalDuration: Double
    ) -> [VideoBlurRegion] {
        var clusters: [(label: String, rect: CGRect, startTime: Double, endTime: Double)] = []
        let sorted = matches.sorted { $0.time < $1.time }

        for item in sorted {
            var mergedIdx: Int?
            for i in clusters.indices {
                let c = clusters[i]
                let timeGap = item.time - c.endTime
                if timeGap <= step * 1.8 && rectsOverlapOrClose(c.rect, item.rect) {
                    mergedIdx = i
                    break
                }
            }
            if let idx = mergedIdx {
                clusters[idx].rect = clusters[idx].rect.union(item.rect)
                clusters[idx].endTime = max(clusters[idx].endTime, item.time + step)
            } else {
                clusters.append((
                    label: item.label,
                    rect: item.rect,
                    startTime: max(0, item.time - step * 0.4),
                    endTime: min(totalDuration, item.time + step)
                ))
            }
        }

        return clusters.map { c in
            let isFullDuration = c.startTime <= 0.6 && c.endTime >= totalDuration - 0.6
            return VideoBlurRegion(
                label: c.label,
                x: Double(c.rect.minX),
                y: Double(c.rect.minY),
                width: Double(c.rect.width),
                height: Double(c.rect.height),
                startTime: isFullDuration ? nil : c.startTime,
                endTime: isFullDuration ? nil : c.endTime,
                intensity: 24
            )
        }
    }

    private func rectsOverlapOrClose(_ a: CGRect, _ b: CGRect) -> Bool {
        let expanded = a.insetBy(dx: -0.025, dy: -0.02)
        return expanded.intersects(b)
    }

    // MARK: - 3. Video Text Extraction & AI Summary

    func extractVideoTextTimeline(
        videoURL: URL,
        duration: Double,
        onProgress: @escaping @MainActor (String) -> Void
    ) async throws -> [VideoTextTimelineEntry] {
        let count = min(20, max(3, Int(ceil(duration / 1.5))))
        let times = (0..<count).map { i -> Double in
            if count == 1 { return 0 }
            return duration * Double(i) / Double(count)
        }

        await onProgress("正在抽取关键帧 (\(times.count) 帧)...")
        let frames = await VideoProcessorService.shared.extractSampleFrames(url: videoURL, times: times, maxDimension: 1280)
        guard !frames.isEmpty else { throw VideoAIError.noFramesExtracted }

        var entries: [VideoTextTimelineEntry] = []
        var lastSnapshot = ""

        for (idx, frame) in frames.enumerated() {
            if Task.isCancelled { break }
            await onProgress("正在提取画面文字 (\(idx + 1)/\(frames.count))...")
            let lines = recognizeTextBoxes(in: frame.cgImage).map { $0.text }
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else { continue }
            if joined != lastSnapshot {
                entries.append(VideoTextTimelineEntry(timeSeconds: frame.time, text: joined))
                lastSnapshot = joined
            }
        }

        return entries
    }

    func streamVideoSummary(
        videoURL: URL,
        metadata: VideoMetadata,
        customPrompt: String? = nil,
        onProgress: @escaping @MainActor (String) -> Void,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let settings = await MainActor.run { AppSettings.shared }
        let baseURL = await MainActor.run { settings.baseURL }
        let apiKey = await MainActor.run { settings.apiKey }
        let visionModel = await MainActor.run { settings.visionModel.trimmingCharacters(in: .whitespacesAndNewlines) }
        let textModel = await MainActor.run { settings.textModel.trimmingCharacters(in: .whitespacesAndNewlines) }

        let keyframeCount = min(6, max(2, Int(ceil(metadata.duration / 4.0))))
        let times = (0..<keyframeCount).map { i -> Double in
            if keyframeCount == 1 { return 0 }
            return min(max(0, metadata.duration - 0.1), metadata.duration * Double(i) / Double(keyframeCount - 1))
        }

        await onProgress("正在抽取 \(times.count) 张关键画面...")
        let frames = await VideoProcessorService.shared.extractSampleFrames(url: videoURL, times: times, maxDimension: 1024)
        guard !frames.isEmpty else { throw VideoAIError.noFramesExtracted }

        let images = frames.map { NSImage(cgImage: $0.cgImage, size: NSSize(width: $0.cgImage.width, height: $0.cgImage.height)) }
        let timeLabels = frames.map { String(format: "%.1fs", $0.time) }.joined(separator: ", ")

        let userInstruction = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if let userInstruction, !userInstruction.isEmpty {
            prompt = "这是一段时长 \(metadata.formattedDuration) 的录屏按时间顺序抽取的关键帧（时间点：\(timeLabels)）。请结合画面回答：\(userInstruction)"
        } else {
            prompt = """
这是一段时长 \(metadata.formattedDuration) 的 macOS 录屏按时间顺序抽取的 \(frames.count) 张关键画面（时间点：\(timeLabels)）。
请用清晰的中文输出：
1. **视频主题**：一句话概括这段录屏在做什么；
2. **关键步骤 / 画面要点**：按时间顺序列出核心操作、界面信息或重点内容；
3. **关键文本 / 报错 / 结论**（如有）：提炼画面中的重要文字、数据或结论。
"""
        }

        if !visionModel.isEmpty && !LLMClient.isDeepSeekBaseURL(baseURL) {
            await onProgress("正在调用视觉模型 \(visionModel) 分析视频画面...")
            let config = LLMRequestConfig(baseURL: baseURL, apiKey: apiKey, model: visionModel)
            return try await LLMClient.shared.streamMultiImageVisionChat(
                config: config,
                images: images,
                prompt: prompt,
                onChunk: onChunk
            )
        } else {
            let effectiveText = LLMClient.effectiveTextModel(textModel: textModel, visionModel: visionModel)
            await onProgress("正在用本地 OCR 提取文字并交给 \(effectiveText) 总结...")
            let timeline = try await extractVideoTextTimeline(videoURL: videoURL, duration: metadata.duration, onProgress: onProgress)
            let timelineText = timeline.map { "[\($0.formattedTime)]\n\($0.text)" }.joined(separator: "\n\n")
            let config = LLMRequestConfig(baseURL: baseURL, apiKey: apiKey, model: effectiveText)
            return try await LLMClient.shared.streamTextChat(
                config: config,
                userText: "\(prompt)\n\n以下是视频时间轴文字：\n\(timelineText)",
                onChunk: onChunk
            )
        }
    }

    private func extractJSONObjectString(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start <= end else {
            return trimmed
        }
        return String(trimmed[start...end])
    }
}
