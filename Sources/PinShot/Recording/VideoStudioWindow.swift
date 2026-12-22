import AVFoundation
import AVKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum VideoStudioTab: String, CaseIterable, Identifiable {
    case aiEdit = "AI 指令剪辑"
    case smartBlur = "敏感打码"
    case aiSummary = "总结与文字"

    var id: String { rawValue }
}

@MainActor
final class VideoStudioViewModel: ObservableObject {
    @Published var sourceURL: URL
    @Published var previewURL: URL
    @Published var exportedURL: URL?
    @Published var metadata: VideoMetadata?

    @Published var selectedTab: VideoStudioTab = .aiEdit
    @Published var editPlan = VideoEditPlan()

    // Tab 1: AI Instruction
    @Published var instructionText: String = ""
    @Published var isParsingInstruction: Bool = false
    @Published var aiPlanStatus: String?
    @Published var aiPlanError: String?

    // Tab 2: Smart Sensitive Blur
    @Published var customSensitiveKeywords: String = ""
    @Published var useAISemanticDetection: Bool = true
    @Published var isScanningSensitive: Bool = false
    @Published var sensitiveScanStatus: String?

    // Tab 3: AI Summary & OCR Timeline
    @Published var summaryText: String = ""
    @Published var summaryQuestion: String = ""
    @Published var isGeneratingSummary: Bool = false
    @Published var summaryStatus: String?
    @Published var copiedSummaryFeedback: Bool = false

    // Export state
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var exportStatusMessage: String?
    @Published var exportError: String?

    let player: AVPlayer

    var onOpenSettings: (() -> Void)?

    private var activeAITask: Task<Void, Never>?
    private var activeExportTask: Task<Void, Never>?

    init(videoURL: URL) {
        self.sourceURL = videoURL
        self.previewURL = videoURL
        self.player = AVPlayer(url: videoURL)
        reloadMetadata(for: videoURL)
    }

    func cleanup() {
        activeAITask?.cancel()
        activeExportTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func loadNewSourceVideo(_ url: URL) {
        activeAITask?.cancel()
        activeExportTask?.cancel()
        sourceURL = url
        previewURL = url
        exportedURL = nil
        editPlan = VideoEditPlan()
        aiPlanStatus = nil
        aiPlanError = nil
        sensitiveScanStatus = nil
        summaryText = ""
        summaryStatus = nil
        exportStatusMessage = nil
        exportError = nil
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        reloadMetadata(for: url)
    }

    func switchPreviewToSource() {
        previewURL = sourceURL
        player.replaceCurrentItem(with: AVPlayerItem(url: sourceURL))
    }

    func switchPreviewToExported() {
        guard let exportedURL else { return }
        previewURL = exportedURL
        player.replaceCurrentItem(with: AVPlayerItem(url: exportedURL))
        player.play()
    }

    private func reloadMetadata(for url: URL) {
        Task { @MainActor in
            if let meta = try? await VideoProcessorService.shared.loadMetadata(url: url) {
                self.metadata = meta
            }
        }
    }

    // MARK: - Tab 1: AI Natural Language Plan

    func applyNaturalLanguageInstruction(_ overrideText: String? = nil) {
        let promptText = (overrideText ?? instructionText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !promptText.isEmpty else { return }
        if overrideText != nil {
            instructionText = promptText
        }

        activeAITask?.cancel()
        isParsingInstruction = true
        aiPlanError = nil
        aiPlanStatus = "正在让大模型理解剪辑指令..."

        let currentMeta = metadata ?? VideoMetadata(url: sourceURL, duration: 10, naturalSize: CGSize(width: 1280, height: 720), hasAudio: true, fileSizeBytes: 0)
        let currentPlan = editPlan
        let url = sourceURL

        activeAITask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sampleTime = min(max(0, currentMeta.duration * 0.2), max(0, currentMeta.duration - 0.1))
                let frames = await VideoProcessorService.shared.extractSampleFrames(url: url, times: [sampleTime], maxDimension: 1024)
                let previewImage = frames.first.map {
                    NSImage(cgImage: $0.cgImage, size: NSSize(width: $0.cgImage.width, height: $0.cgImage.height))
                }

                let updatedPlan = try await VideoAIService.shared.parseNaturalLanguageInstruction(
                    instruction: promptText,
                    metadata: currentMeta,
                    currentPlan: currentPlan,
                    previewFrame: previewImage
                )
                self.editPlan = updatedPlan
                self.aiPlanStatus = updatedPlan.aiExplanation ?? "已生成剪辑计划，点击下方「渲染导出」即可生效"
            } catch {
                if LLMClient.isCancellationError(error) {
                    self.aiPlanStatus = nil
                } else {
                    self.aiPlanError = error.localizedDescription
                    self.aiPlanStatus = nil
                }
            }
            if !Task.isCancelled {
                self.isParsingInstruction = false
            }
        }
    }

    func resetEditPlan() {
        editPlan = VideoEditPlan()
        aiPlanStatus = "已重置全部剪辑项"
        aiPlanError = nil
    }

    // MARK: - Tab 2: Smart Sensitive Blur

    func runSensitiveScan() {
        activeAITask?.cancel()
        isScanningSensitive = true
        sensitiveScanStatus = "准备扫描视频..."
        aiPlanError = nil

        let url = sourceURL
        let duration = metadata?.duration ?? 10
        let keywords = customSensitiveKeywords
            .components(separatedBy: CharacterSet(charactersIn: ",，\n;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let useAI = useAISemanticDetection

        activeAITask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let regions = try await VideoAIService.shared.detectSensitiveBlurRegions(
                    videoURL: url,
                    duration: duration,
                    customKeywords: keywords,
                    useAISemantic: useAI
                ) { [weak self] status in
                    self?.sensitiveScanStatus = status
                }
                if !regions.isEmpty {
                    self.editPlan.blurRegions.append(contentsOf: regions)
                }
            } catch {
                if LLMClient.isCancellationError(error) {
                    self.sensitiveScanStatus = "已取消扫描"
                } else {
                    self.sensitiveScanStatus = "扫描失败：\(error.localizedDescription)"
                }
            }
            if !Task.isCancelled {
                self.isScanningSensitive = false
            }
        }
    }

    func addPresetBlurRegion(label: String, x: Double, y: Double, w: Double, h: Double) {
        let region = VideoBlurRegion(label: label, x: x, y: y, width: w, height: h, startTime: nil, endTime: nil, intensity: 24)
        editPlan.blurRegions.append(region)
    }

    func removeBlurRegion(_ id: UUID) {
        editPlan.blurRegions.removeAll { $0.id == id }
    }

    // MARK: - Tab 3: AI Summary & OCR Timeline

    func runAISummary(customQuestion: String? = nil) {
        activeAITask?.cancel()
        isGeneratingSummary = true
        summaryText = ""
        summaryStatus = "正在准备关键帧..."

        let url = sourceURL
        let meta = metadata ?? VideoMetadata(url: url, duration: 10, naturalSize: CGSize(width: 1280, height: 720), hasAudio: true, fileSizeBytes: 0)
        let q = customQuestion ?? summaryQuestion

        activeAITask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await VideoAIService.shared.streamVideoSummary(
                    videoURL: url,
                    metadata: meta,
                    customPrompt: q.isEmpty ? nil : q,
                    onProgress: { [weak self] status in
                        self?.summaryStatus = status
                    },
                    onChunk: { [weak self] chunk in
                        self?.summaryText += chunk
                    }
                )
                self.summaryStatus = "分析完成"
            } catch {
                if LLMClient.isCancellationError(error) {
                    self.summaryStatus = "已停止"
                } else {
                    self.summaryStatus = "出错：\(error.localizedDescription)"
                }
            }
            if !Task.isCancelled {
                self.isGeneratingSummary = false
            }
        }
    }

    func runLocalOCRExtraction() {
        activeAITask?.cancel()
        isGeneratingSummary = true
        summaryText = ""
        summaryStatus = "正在离线提取屏幕文字..."

        let url = sourceURL
        let duration = metadata?.duration ?? 10

        activeAITask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let entries = try await VideoAIService.shared.extractVideoTextTimeline(
                    videoURL: url,
                    duration: duration
                ) { [weak self] status in
                    self?.summaryStatus = status
                }
                if entries.isEmpty {
                    self.summaryText = "未在视频画面中识别到文字内容。"
                } else {
                    self.summaryText = entries.map { "[\($0.formattedTime)]\n\($0.text)" }.joined(separator: "\n\n---\n\n")
                }
                self.summaryStatus = "共提取 \(entries.count) 个时间节点文字（本地 Vision 免费离线）"
            } catch {
                if LLMClient.isCancellationError(error) {
                    self.summaryStatus = "已停止"
                } else {
                    self.summaryStatus = "提取失败：\(error.localizedDescription)"
                }
            }
            if !Task.isCancelled {
                self.isGeneratingSummary = false
            }
        }
    }

    func copySummaryText() {
        let text = summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedSummaryFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.copiedSummaryFeedback = false
        }
    }

    func cancelActiveAI() {
        activeAITask?.cancel()
        isParsingInstruction = false
        isScanningSensitive = false
        isGeneratingSummary = false
    }

    // MARK: - Export

    func renderAndExport(formatOverride: VideoExportFormat? = nil) {
        activeExportTask?.cancel()
        var planToRun = editPlan
        if let formatOverride {
            planToRun.outputFormat = formatOverride
            editPlan.outputFormat = formatOverride
        }

        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let formatter = DateFormatter()
        formatter.dateFormat = "HHmmss"
        let suffix = planToRun.hasAnyVisualOrAudioEdits ? "_ai_\(formatter.string(from: Date()))" : "_out_\(formatter.string(from: Date()))"
        let outURL = ScreenRecorderEngine.recordingsDirectory()
            .appendingPathComponent("\(baseName)\(suffix).\(planToRun.outputFormat.fileExtension)")

        isExporting = true
        exportProgress = 0.02
        exportError = nil
        exportStatusMessage = planToRun.outputFormat == .gif ? "正在渲染 GIF 动图..." : "正在渲染 MP4 视频..."

        let src = sourceURL
        activeExportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let finalURL = try await VideoProcessorService.shared.exportVideo(
                    sourceURL: src,
                    plan: planToRun,
                    outputURL: outURL
                ) { [weak self] p in
                    self?.exportProgress = p
                }
                self.exportedURL = finalURL
                let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path)
                let sizeStr = ByteCountFormatter.string(fromByteCount: (attrs?[.size] as? NSNumber)?.int64Value ?? 0, countStyle: .file)
                self.exportStatusMessage = "导出成功：\(finalURL.lastPathComponent) (\(sizeStr))"
                if planToRun.outputFormat == .mp4 {
                    self.switchPreviewToExported()
                }
            } catch {
                if LLMClient.isCancellationError(error) || (error as? VideoProcessError)?.errorDescription == VideoProcessError.cancelled.errorDescription {
                    self.exportStatusMessage = "已取消导出"
                } else {
                    self.exportError = error.localizedDescription
                    self.exportStatusMessage = nil
                }
            }
            if !Task.isCancelled {
                self.isExporting = false
            }
        }
    }

    func saveCurrentFileAs(window: NSWindow?) {
        let activeFile = exportedURL ?? sourceURL
        let ext = activeFile.pathExtension.lowercased()
        let panel = NSSavePanel()
        panel.allowedContentTypes = ext == "gif" ? [.gif] : [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = activeFile.lastPathComponent

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let dest = panel.url else { return }
            // Critical guard: never delete source file when user saves over the exact same path!
            if dest.standardizedFileURL == activeFile.standardizedFileURL {
                self?.exportStatusMessage = "文件已位于目标路径：\(dest.lastPathComponent)"
                return
            }
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: activeFile, to: dest)
                self?.exportStatusMessage = "已另存为：\(dest.lastPathComponent)"
                self?.exportError = nil
            } catch {
                self?.exportError = "另存为失败：\(error.localizedDescription)"
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            completion(panel.runModal())
        }
    }

    func revealCurrentFileInFinder() {
        let activeFile = exportedURL ?? sourceURL
        NSWorkspace.shared.activateFileViewerSelecting([activeFile])
    }

    func copyCurrentFileToPasteboard() {
        let activeFile = exportedURL ?? sourceURL
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([activeFile as NSURL])
        exportStatusMessage = "已复制文件到剪贴板，可直接粘贴发送"
    }

    func openLocalVideoPicker() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            loadNewSourceVideo(url)
        }
    }
}

// MARK: - AVPlayerView Wrapper

private struct NativeVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

// MARK: - Studio View

struct VideoStudioView: View {
    @ObservedObject var viewModel: VideoStudioViewModel
    weak var hostWindow: NSWindow?

    var body: some View {
        HSplitView {
            leftPlayerPane
                .frame(minWidth: 440, idealWidth: 540, maxWidth: .infinity, maxHeight: .infinity)

            rightAIPane
                .frame(minWidth: 360, idealWidth: 400, maxWidth: 480, maxHeight: .infinity)
        }
        .frame(minWidth: 860, minHeight: 580)
    }

    private var leftPlayerPane: some View {
        VStack(spacing: 0) {
            // Top info bar
            HStack(spacing: 10) {
                Image(systemName: "film")
                    .foregroundColor(.accentColor)
                Text(viewModel.previewURL.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                if let meta = viewModel.metadata {
                    Text("\(meta.formattedDuration) · \(meta.formattedResolution) · \(meta.formattedFileSize)")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    if meta.hasAudio {
                        Label("含音频", systemImage: "waveform")
                            .font(.system(size: 11))
                            .foregroundColor(.green)
                    }
                }

                Spacer()

                if viewModel.exportedURL != nil {
                    Button(viewModel.previewURL == viewModel.sourceURL ? "预览导出版" : "切换回原视频") {
                        if viewModel.previewURL == viewModel.sourceURL {
                            viewModel.switchPreviewToExported()
                        } else {
                            viewModel.switchPreviewToSource()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("导入视频...") {
                    viewModel.openLocalVideoPicker()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Video Player
            ZStack(alignment: .topLeading) {
                NativeVideoPlayerView(player: viewModel.player)
                    .background(Color.black)

                if viewModel.editPlan.hasAnyVisualOrAudioEdits && viewModel.previewURL == viewModel.sourceURL {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                        Text("已有待渲染的 AI 处理项（导出后生效）")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.85))
                    .cornerRadius(6)
                    .padding(10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Bottom Export & File Bar
            VStack(alignment: .leading, spacing: 8) {
                if viewModel.isExporting {
                    HStack(spacing: 8) {
                        ProgressView(value: viewModel.exportProgress)
                        Text("\(Int(round(viewModel.exportProgress * 100)))%")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 36)
                    }
                }

                if let msg = viewModel.exportStatusMessage {
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundColor(.green)
                        .lineLimit(2)
                }
                if let err = viewModel.exportError {
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundColor(.red)
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    Button(action: { viewModel.renderAndExport(formatOverride: .mp4) }) {
                        Label("导出 MP4", systemImage: "film.stack")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isExporting)

                    Button(action: { viewModel.renderAndExport(formatOverride: .gif) }) {
                        Label("导出 GIF", systemImage: "photo.on.rectangle.angled")
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.isExporting)

                    Spacer()

                    Button(action: { viewModel.copyCurrentFileToPasteboard() }) {
                        Label("复制文件", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    Button(action: { viewModel.saveCurrentFileAs(window: hostWindow) }) {
                        Label("另存为", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)

                    Button(action: { viewModel.revealCurrentFileInFinder() }) {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.bordered)
                    .help("在访达中显示")
                }
            }
            .padding(12)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var rightAIPane: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $viewModel.selectedTab) {
                    ForEach(VideoStudioTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                Button(action: { viewModel.onOpenSettings?() }) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("大模型 API 设置")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            switch viewModel.selectedTab {
            case .aiEdit:
                aiEditTabContent
            case .smartBlur:
                smartBlurTabContent
            case .aiSummary:
                aiSummaryTabContent
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    // MARK: - Tab 1: AI Natural Language Edit

    private var aiEditTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("用一句话告诉 AI 如何处理这段视频")
                    .font(.system(size: 12.5, weight: .semibold))

                TextEditor(text: $viewModel.instructionText)
                    .font(.system(size: 13))
                    .frame(height: 76)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor))
                    .cornerRadius(6)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.28)))

                HStack(spacing: 8) {
                    Button(action: { viewModel.applyNaturalLanguageInstruction() }) {
                        if viewModel.isParsingInstruction {
                            ProgressView().controlSize(.small).padding(.trailing, 4)
                        }
                        Text(viewModel.isParsingInstruction ? "AI 解析中..." : "让 AI 生成处理方案")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isParsingInstruction || viewModel.instructionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("清空方案") {
                        viewModel.resetEditPlan()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!viewModel.editPlan.hasAnyVisualOrAudioEdits)
                }

                // Quick example chips
                VStack(alignment: .leading, spacing: 6) {
                    Text("快捷示例（点一下直接让 AI 执行）：")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    let examples = [
                        "右下角加半透明白色水印 PinShot",
                        "全屏斜向平铺水印 内部资料 禁止外传",
                        "把顶部状态栏打马赛克，1.5倍速导出",
                        "剪掉前2秒并静音，导出 720p GIF"
                    ]
                    ForEach(examples, id: \.self) { ex in
                        Button(action: { viewModel.applyNaturalLanguageInstruction(ex) }) {
                            HStack {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.accentColor)
                                Text(ex)
                                    .font(.system(size: 11.5))
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.85))
                            .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.isParsingInstruction)
                    }
                }

                if let status = viewModel.aiPlanStatus {
                    Text(status)
                        .font(.system(size: 12))
                        .foregroundColor(.accentColor)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.1))
                        .cornerRadius(6)
                }

                if let err = viewModel.aiPlanError {
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1))
                        .cornerRadius(6)
                }

                Divider()

                // Active Edit Plan Summary
                VStack(alignment: .leading, spacing: 8) {
                    Text("当前生效的处理计划")
                        .font(.system(size: 12.5, weight: .semibold))

                    if !viewModel.editPlan.hasAnyVisualOrAudioEdits {
                        Text("暂无处理项。输入指令或切换到「敏感打码」添加马赛克与水印。")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    } else {
                        if let wm = viewModel.editPlan.watermark, !wm.text.isEmpty {
                            planCard(
                                icon: "textformat.abc",
                                title: "水印：\(wm.text)",
                                detail: "\(wm.position.displayName) · 字号 \(Int(wm.fontSize)) · 透明度 \(Int(wm.opacity * 100))%"
                            ) {
                                viewModel.editPlan.watermark = nil
                            }
                        }

                        if viewModel.editPlan.trimStart != nil || viewModel.editPlan.trimEnd != nil {
                            let s = String(format: "%.1fs", viewModel.editPlan.trimStart ?? 0)
                            let e = viewModel.editPlan.trimEnd.map { String(format: "%.1fs", $0) } ?? "结尾"
                            planCard(icon: "scissors", title: "时间裁剪", detail: "\(s) → \(e)") {
                                viewModel.editPlan.trimStart = nil
                                viewModel.editPlan.trimEnd = nil
                            }
                        }

                        if abs(viewModel.editPlan.speed - 1.0) > 0.01 {
                            planCard(icon: "gauge.with.needle", title: "播放倍速", detail: String(format: "%.2fx", viewModel.editPlan.speed)) {
                                viewModel.editPlan.speed = 1.0
                            }
                        }

                        if viewModel.editPlan.muteAudio {
                            planCard(icon: "speaker.slash", title: "音频静音", detail: "导出时移除音频轨道") {
                                viewModel.editPlan.muteAudio = false
                            }
                        }

                        if !viewModel.editPlan.blurRegions.isEmpty {
                            planCard(icon: "checkerboard.rectangle", title: "马赛克打码", detail: "共 \(viewModel.editPlan.blurRegions.count) 处区域（可在「敏感打码」页细查）") {
                                viewModel.editPlan.blurRegions.removeAll()
                            }
                        }

                        if viewModel.editPlan.outputFormat == .gif {
                            planCard(icon: "photo.on.rectangle.angled", title: "目标格式：GIF 动图", detail: "\(viewModel.editPlan.gifFPS) FPS · 宽度上限 \(viewModel.editPlan.maxWidth ?? 720)px") {
                                viewModel.editPlan.outputFormat = .mp4
                                viewModel.editPlan.maxWidth = nil
                            }
                        }

                        Button(action: { viewModel.renderAndExport() }) {
                            Label("按当前计划立即渲染导出 (\(viewModel.editPlan.outputFormat.displayName))", systemImage: "play.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isExporting)
                        .padding(.top, 4)
                    }
                }
            }
            .padding(14)
        }
    }

    private func planCard(icon: String, title: String, detail: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .background(Color(nsColor: .textBackgroundColor))
        .cornerRadius(7)
    }

    // MARK: - Tab 2: Smart Sensitive Auto-Blur

    private var smartBlurTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("自动识别视频中的手机号、邮箱、API Key、身份证、IP 等敏感信息并精准打马赛克")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)

                TextField("额外敏感关键词（逗号分隔，如：张三, 密码, 内网地址）", text: $viewModel.customSensitiveKeywords)
                    .textFieldStyle(.roundedBorder)

                Toggle("同时使用大模型语义识别隐私（姓名 / 住址 / 密码 / 金额）", isOn: $viewModel.useAISemanticDetection)
                    .font(.system(size: 12))

                HStack(spacing: 8) {
                    Button(action: { viewModel.runSensitiveScan() }) {
                        if viewModel.isScanningSensitive {
                            ProgressView().controlSize(.small).padding(.trailing, 4)
                        }
                        Text(viewModel.isScanningSensitive ? "正在扫描画面..." : "一键扫描敏感信息并打码")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isScanningSensitive)

                    if viewModel.isScanningSensitive {
                        Button("停止") { viewModel.cancelActiveAI() }
                            .buttonStyle(.bordered)
                    }
                }

                if let status = viewModel.sensitiveScanStatus {
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundColor(.accentColor)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("快捷添加常用遮挡区域：")
                        .font(.system(size: 11.5, weight: .medium))
                    HStack(spacing: 6) {
                        Button("顶部菜单/地址栏") {
                            viewModel.addPresetBlurRegion(label: "顶部栏", x: 0, y: 0, w: 1.0, h: 0.08)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("左侧边栏") {
                            viewModel.addPresetBlurRegion(label: "左侧边栏", x: 0, y: 0, w: 0.22, h: 1.0)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("底部任务栏") {
                            viewModel.addPresetBlurRegion(label: "底部区域", x: 0, y: 0.90, w: 1.0, h: 0.10)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Divider()

                HStack {
                    Text("当前马赛克列表 (\(viewModel.editPlan.blurRegions.count))")
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    if !viewModel.editPlan.blurRegions.isEmpty {
                        Button("全部清除") {
                            viewModel.editPlan.blurRegions.removeAll()
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                    }
                }

                if viewModel.editPlan.blurRegions.isEmpty {
                    Text("尚未添加打码区域。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                } else {
                    ForEach(viewModel.editPlan.blurRegions) { region in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(region.label)
                                    .font(.system(size: 12, weight: .medium))
                                Text("\(region.timeRangeDisplay) · 位置 (\(Int(region.x * 100))%, \(Int(region.y * 100))%) 大小 \(Int(region.width * 100))%×\(Int(region.height * 100))%")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button(action: { viewModel.removeBlurRegion(region.id) }) {
                                Image(systemName: "trash")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(8)
                        .background(Color(nsColor: .textBackgroundColor))
                        .cornerRadius(6)
                    }
                }
            }
            .padding(14)
        }
    }

    // MARK: - Tab 3: AI Summary & Video OCR

    private var aiSummaryTabContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button(action: { viewModel.runAISummary(customQuestion: "") }) {
                    Label("AI 画面总结", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isGeneratingSummary)

                Button(action: { viewModel.runLocalOCRExtraction() }) {
                    Label("提取画面文字", systemImage: "text.viewfinder")
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isGeneratingSummary)

                Spacer()

                Button(action: { viewModel.copySummaryText() }) {
                    Label(viewModel.copiedSummaryFeedback ? "已复制" : "复制", systemImage: viewModel.copiedSummaryFeedback ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.summaryText.isEmpty)
            }

            if let status = viewModel.summaryStatus {
                HStack(spacing: 6) {
                    if viewModel.isGeneratingSummary {
                        ProgressView().controlSize(.small)
                    }
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
            }

            TextEditor(text: $viewModel.summaryText)
                .font(.system(size: 13))
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 6) {
                TextField("针对这段视频提问（如：整理成步骤文档 / 翻译文字）...", text: $viewModel.summaryQuestion)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if !viewModel.summaryQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            viewModel.runAISummary()
                        }
                    }

                if viewModel.isGeneratingSummary {
                    Button("停止") { viewModel.cancelActiveAI() }
                        .buttonStyle(.bordered)
                } else {
                    Button("发送") { viewModel.runAISummary() }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.summaryQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(14)
    }
}

// MARK: - Window Controller

@MainActor
final class VideoStudioWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel: VideoStudioViewModel
    var onClosed: (() -> Void)?

    init(videoURL: URL, onOpenSettings: @escaping () -> Void) {
        self.viewModel = VideoStudioViewModel(videoURL: videoURL)
        super.init()
        viewModel.onOpenSettings = onOpenSettings
    }

    func show() {
        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "PinShot · 录屏与视频 AI 工坊"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()

        let rootView = VideoStudioView(viewModel: viewModel, hostWindow: win)
        win.contentViewController = NSHostingController(rootView: rootView)

        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.cleanup()
        let closed = onClosed
        onClosed = nil
        DispatchQueue.main.async {
            closed?()
        }
    }
}
