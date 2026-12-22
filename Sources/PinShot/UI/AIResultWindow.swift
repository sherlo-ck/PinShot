import AppKit
import SwiftUI

enum AIResultMode: String, CaseIterable, Identifiable {
    case ocr = "OCR 识别"
    case translate = "AI 翻译"
    case ask = "看图问答"

    var id: String { rawValue }
}

@MainActor
final class AIResultViewModel: ObservableObject {
    let image: NSImage
    @Published var mode: AIResultMode
    @Published var ocrEngine: OCREngine
    @Published var translateMode: TranslateMode
    @Published var targetLanguage: TargetLanguage
    @Published var resultText: String = ""
    @Published var sourceOCRText: String = ""
    @Published var customQuestion: String = ""
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var statusBadge: String = ""
    @Published var copiedFeedback: Bool = false
    @Published var showPreview: Bool = true
    @Published var isAlwaysOnTop: Bool = true {
        didSet { onAlwaysOnTopChanged?(isAlwaysOnTop) }
    }

    var onOpenSettings: (() -> Void)?
    var onPinImage: ((NSImage) -> Void)?
    var onAlwaysOnTopChanged: ((Bool) -> Void)?

    private var activeTask: Task<Void, Never>?

    init(image: NSImage, initialMode: AIResultMode) {
        let settings = AppSettings.shared
        self.image = image
        self.mode = initialMode
        self.ocrEngine = settings.ocrEngine
        self.translateMode = settings.translateMode
        self.targetLanguage = settings.targetLanguage
    }

    func runCurrentMode() {
        activeTask?.cancel()
        errorMessage = nil
        resultText = ""
        sourceOCRText = ""
        isLoading = true

        let settings = AppSettings.shared
        let image = self.image

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                switch self.mode {
                case .ocr:
                    try await self.performOCR(image: image, settings: settings)
                    if settings.copyOCRAfterCapture, !self.resultText.isEmpty {
                        self.copyResult()
                    }
                case .translate:
                    try await self.performTranslate(image: image, settings: settings)
                case .ask:
                    try await self.performAsk(image: image, settings: settings)
                }
            } catch {
                if !LLMClient.isCancellationError(error) {
                    self.errorMessage = error.localizedDescription
                }
            }
            if !Task.isCancelled {
                self.isLoading = false
            }
        }
    }

    func submitCustomQuestion() {
        let q = customQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        mode = .ask
        runCurrentMode()
    }

    func cancel() {
        activeTask?.cancel()
        isLoading = false
    }

    func copyResult() {
        let text = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.copiedFeedback = false
        }
    }

    private func performOCR(image: NSImage, settings: AppSettings) async throws {
        switch ocrEngine {
        case .localVision:
            statusBadge = "本地 Vision"
            let text = try await LocalOCRService.shared.recognizeText(from: image)
            resultText = text

        case .llmVision:
            statusBadge = "视觉模型 · \(settings.visionModel)"
            let config = LLMRequestConfig(
                baseURL: settings.baseURL,
                apiKey: settings.apiKey,
                model: settings.visionModel
            )
            _ = try await LLMClient.shared.streamVisionChat(
                config: config,
                image: image,
                prompt: settings.ocrPrompt
            ) { [weak self] chunk in
                self?.resultText += chunk
            }
        }
    }

    private func performTranslate(image: NSImage, settings: AppSettings) async throws {
        let langInstruction = targetLanguage.promptInstruction
        switch translateMode {
        case .visionDirect:
            statusBadge = "看图直译 · \(settings.visionModel)"
            let prompt = "\(settings.translatePrompt)\n\n目标语言要求：\(langInstruction)"
            let config = LLMRequestConfig(
                baseURL: settings.baseURL,
                apiKey: settings.apiKey,
                model: settings.visionModel
            )
            _ = try await LLMClient.shared.streamVisionChat(
                config: config,
                image: image,
                prompt: prompt
            ) { [weak self] chunk in
                self?.resultText += chunk
            }

        case .ocrThenTextLLM:
            let model = LLMClient.effectiveTextModel(textModel: settings.textModel, visionModel: settings.visionModel)
            statusBadge = "Vision OCR → \(model)"
            let extracted = try await LocalOCRService.shared.recognizeText(from: image)
            sourceOCRText = extracted
            let systemPrompt = "你是一个专业、精准的翻译助手。\(langInstruction) 直接输出译文，保留原有换行和结构，不要添加多余解释。"
            let config = LLMRequestConfig(
                baseURL: settings.baseURL,
                apiKey: settings.apiKey,
                model: model
            )
            _ = try await LLMClient.shared.streamTextChat(
                config: config,
                systemPrompt: systemPrompt,
                userText: extracted
            ) { [weak self] chunk in
                self?.resultText += chunk
            }
        }
    }

    private func performAsk(image: NSImage, settings: AppSettings) async throws {
        let question = customQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrompt = question.isEmpty ? "请简要描述这张截图的核心内容并提炼重点。" : question
        statusBadge = "看图问答 · \(settings.visionModel)"
        let config = LLMRequestConfig(
            baseURL: settings.baseURL,
            apiKey: settings.apiKey,
            model: settings.visionModel
        )
        _ = try await LLMClient.shared.streamVisionChat(
            config: config,
            image: image,
            prompt: effectivePrompt
        ) { [weak self] chunk in
            self?.resultText += chunk
        }
    }
}

struct AIResultView: View {
    @ObservedObject var viewModel: AIResultViewModel

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                Picker("", selection: $viewModel.mode) {
                    ForEach(AIResultMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 230)
                .onChange(of: viewModel.mode) { _, newValue in
                    if newValue != .ask || !viewModel.customQuestion.isEmpty {
                        viewModel.runCurrentMode()
                    }
                }

                Spacer()

                if !viewModel.statusBadge.isEmpty {
                    Text(viewModel.statusBadge)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Button(action: { viewModel.showPreview.toggle() }) {
                    Image(systemName: viewModel.showPreview ? "photo.fill" : "photo")
                }
                .buttonStyle(.borderless)
                .help("显示/隐藏截图预览")

                Button(action: { viewModel.isAlwaysOnTop.toggle() }) {
                    Image(systemName: viewModel.isAlwaysOnTop ? "pin.fill" : "pin")
                        .foregroundColor(viewModel.isAlwaysOnTop ? .accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .help(viewModel.isAlwaysOnTop ? "取消置顶" : "窗口置顶")

                Button(action: { viewModel.onOpenSettings?() }) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("大模型与偏好设置")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Context sub-controls
            HStack(spacing: 10) {
                if viewModel.mode == .ocr {
                    Picker("引擎", selection: $viewModel.ocrEngine) {
                        ForEach(OCREngine.allCases) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .onChange(of: viewModel.ocrEngine) { _, _ in
                        viewModel.runCurrentMode()
                    }
                } else if viewModel.mode == .translate {
                    Picker("目标语言", selection: $viewModel.targetLanguage) {
                        ForEach(TargetLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 135)
                    .onChange(of: viewModel.targetLanguage) { _, _ in
                        viewModel.runCurrentMode()
                    }

                    Picker("翻译方式", selection: $viewModel.translateMode) {
                        Text("看图直译").tag(TranslateMode.visionDirect)
                        Text("OCR + 文本模型").tag(TranslateMode.ocrThenTextLLM)
                    }
                    .labelsHidden()
                    .frame(width: 145)
                    .onChange(of: viewModel.translateMode) { _, _ in
                        viewModel.runCurrentMode()
                    }
                } else {
                    Text("针对当前截图向多模态大模型自由提问")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button(action: { viewModel.onPinImage?(viewModel.image) }) {
                    Label("贴图", systemImage: "pin")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(action: { viewModel.runCurrentMode() }) {
                    Label("重新生成", systemImage: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isLoading)

                Button(action: { viewModel.copyResult() }) {
                    Label(viewModel.copiedFeedback ? "已复制" : "复制结果", systemImage: viewModel.copiedFeedback ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(viewModel.resultText.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            // Main content area
            HSplitView {
                if viewModel.showPreview {
                    VStack(spacing: 8) {
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: viewModel.image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 260, maxHeight: 340)
                                .cornerRadius(6)
                                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                                .padding(10)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minWidth: 160, idealWidth: 210, maxWidth: 290)
                    .background(Color(nsColor: .underPageBackgroundColor))
                }

                VStack(alignment: .leading, spacing: 8) {
                    if let error = viewModel.errorMessage {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.orange)
                                Text(error)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.primary)
                                    .textSelection(.enabled)
                            }
                            HStack(spacing: 8) {
                                Button("打开 API 设置") {
                                    viewModel.onOpenSettings?()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("重试") {
                                    viewModel.runCurrentMode()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12))
                        .cornerRadius(8)
                        .padding(12)
                    }

                    if !viewModel.sourceOCRText.isEmpty && viewModel.mode == .translate {
                        DisclosureGroup("本地 OCR 原文") {
                            ScrollView {
                                Text(viewModel.sourceOCRText)
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 90)
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $viewModel.resultText)
                            .font(.system(size: 13.5))
                            .scrollContentBackground(.hidden)
                            .padding(8)

                        if viewModel.resultText.isEmpty && viewModel.isLoading {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在识别与生成中...")
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                            .padding(16)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
            }

            Divider()

            // Bottom quick AI follow-up input
            HStack(spacing: 8) {
                TextField("对这张截图继续向大模型提问（如：转 Markdown 表格 / 解释报错）...", text: $viewModel.customQuestion)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        viewModel.submitCustomQuestion()
                    }

                if viewModel.isLoading {
                    Button("停止") {
                        viewModel.cancel()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("发送") {
                        viewModel.submitCustomQuestion()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.customQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 580, minHeight: 400)
    }
}

@MainActor
final class AIResultWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel: AIResultViewModel

    var onClosed: (() -> Void)?

    init(
        image: NSImage,
        initialMode: AIResultMode,
        onOpenSettings: @escaping () -> Void,
        onPinImage: @escaping (NSImage) -> Void
    ) {
        self.viewModel = AIResultViewModel(image: image, initialMode: initialMode)
        super.init()
        viewModel.onOpenSettings = onOpenSettings
        viewModel.onPinImage = onPinImage
        viewModel.onAlwaysOnTopChanged = { [weak self] onTop in
            self?.window?.level = onTop ? .floating : .normal
        }
    }

    func showAndRun() {
        let rootView = AIResultView(viewModel: viewModel)
        let hosting = NSHostingController(rootView: rootView)

        let win = NSWindow(contentViewController: hosting)
        win.title = "PinShot · AI 识别与翻译"
        win.setContentSize(NSSize(width: 680, height: 460))
        win.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        win.level = .floating
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false

        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        viewModel.runCurrentMode()
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.cancel()
        let closed = onClosed
        onClosed = nil
        DispatchQueue.main.async {
            closed?()
        }
    }
}
