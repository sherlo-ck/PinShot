import AVFoundation
import AppKit
import SwiftUI

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var showAPIKey = false
    @Published var isTesting = false
    @Published var isFetchingModels = false
    @Published var testStatusMessage: String?
    @Published var testSucceeded = false
    @Published var hasScreenPermission = ScreenCaptureService.shared.hasScreenCapturePermission()
    @Published var hasMicPermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @Published var recordingAction: GlobalHotkeyAction?
    @Published var hotkeyHintMessage: String?
    @Published var conflictedHotkeys: Set<GlobalHotkeyAction> = []

    private var keyMonitor: Any?

    func refreshPermission() {
        hasScreenPermission = ScreenCaptureService.shared.hasScreenCapturePermission()
        hasMicPermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        conflictedHotkeys = GlobalHotkeyManager.shared.failedActions
    }

    func requestMicPermission() {
        Task { @MainActor in
            _ = await ScreenRecorderEngine.requestMicrophonePermissionIfNeeded()
            refreshPermission()
        }
    }

    func startRecording(for action: GlobalHotkeyAction) {
        if recordingAction == action {
            stopRecording()
            return
        }
        stopRecording()
        recordingAction = action
        hotkeyHintMessage = "请按下想要的快捷键组合（例如 ⌘⇧A、⌥1 或 F1），按 ESC 取消"
        GlobalHotkeyManager.shared.setPaused(true)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // ESC cancels recording
            if event.keyCode == 53 {
                Task { @MainActor in
                    self.hotkeyHintMessage = nil
                    self.stopRecording()
                }
                return nil
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Backspace/Delete without modifiers clears the hotkey
            if (event.keyCode == 51 || event.keyCode == 117) && flags.isEmpty {
                Task { @MainActor in
                    if let target = self.recordingAction {
                        AppSettings.shared.setHotkey(nil, for: target)
                        self.hotkeyHintMessage = "已清除「\(target.title)」快捷键"
                    }
                    self.stopRecording()
                }
                return nil
            }

            if let binding = HotkeyBinding.from(event: event) {
                Task { @MainActor in
                    if let target = self.recordingAction {
                        AppSettings.shared.setHotkey(binding, for: target)
                        self.hotkeyHintMessage = "已设置「\(target.title)」为 \(binding.displayString)"
                    }
                    self.stopRecording()
                }
                return nil
            } else {
                // Ignore pure modifier press, warn for plain letter without modifier
                let modifierOnly: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
                if !modifierOnly.contains(event.keyCode) {
                    Task { @MainActor in
                        self.hotkeyHintMessage = "请搭配 ⌘ / ⌥ / ⌃ 修饰键（或直接按 F1~F12）"
                    }
                }
                return nil
            }
        }
    }

    func stopRecording() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if recordingAction != nil {
            recordingAction = nil
            GlobalHotkeyManager.shared.setPaused(false)
            conflictedHotkeys = GlobalHotkeyManager.shared.failedActions
        }
    }

    func fetchModels(settings: AppSettings) {
        isFetchingModels = true
        testStatusMessage = nil

        let baseURL = settings.baseURL
        let apiKey = settings.apiKey

        Task { @MainActor in
            do {
                let models = try await LLMClient.shared.fetchModels(baseURL: baseURL, apiKey: apiKey)
                settings.cachedModels = models
                testSucceeded = true
                testStatusMessage = "已拉取 \(models.count) 个可用模型，可在下方下拉选择"
            } catch {
                testSucceeded = false
                testStatusMessage = "拉取模型失败：\(error.localizedDescription)"
            }
            isFetchingModels = false
        }
    }

    func runConnectionTest(settings: AppSettings) {
        isTesting = true
        testStatusMessage = nil

        let modelToTest = LLMClient.effectiveTextModel(
            textModel: settings.textModel,
            visionModel: settings.visionModel
        )
        let config = LLMRequestConfig(
            baseURL: settings.baseURL,
            apiKey: settings.apiKey,
            model: modelToTest
        )
        let start = Date()

        Task { @MainActor in
            do {
                let reply = try await LLMClient.shared.testConnection(config: config)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                testSucceeded = true
                testStatusMessage = "连接成功 · \(modelToTest) (\(ms)ms)：\(reply.prefix(30))"
            } catch {
                testSucceeded = false
                testStatusMessage = error.localizedDescription
            }
            isTesting = false
        }
    }

    func recommendedVisionModels(from models: [String]) -> [String] {
        let keywords = ["vl", "vision", "4o", "4.1", "gpt-5", "gemini", "claude", "omni", "qvq", "glm-4v", "pixtral", "llava", "minicpm-v", "internvl"]
        return models.filter { id in
            let lower = id.lowercased()
            return keywords.contains(where: { lower.contains($0) })
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        TabView {
            llmConfigTab
                .tabItem {
                    Label("大模型 API", systemImage: "sparkles")
                }

            ocrAndTranslateTab
                .tabItem {
                    Label("OCR 与翻译", systemImage: "text.viewfinder")
                }

            hotkeyAndPermissionTab
                .tabItem {
                    Label("快捷键与权限", systemImage: "command")
                }
        }
        .padding(16)
        .frame(width: 600, height: 520)
        .onDisappear {
            viewModel.stopRecording()
        }
    }

    private var llmConfigTab: some View {
        Form {
            Section("快速套用常见服务商模板（OpenAI 兼容协议）") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(LLMProviderPreset.all) { preset in
                            Button(preset.name) {
                                settings.applyPreset(preset)
                                viewModel.testStatusMessage = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("接口与密钥配置") {
                TextField("Base URL", text: $settings.baseURL, prompt: Text("https://api.openai.com/v1"))
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 6) {
                    if viewModel.showAPIKey {
                        TextField("API Key", text: $settings.apiKey, prompt: Text("sk-..."))
                            .textFieldStyle(.roundedBorder)
                    } else {
                        SecureField("API Key", text: $settings.apiKey, prompt: Text("sk-..."))
                            .textFieldStyle(.roundedBorder)
                    }
                    Button("粘贴") {
                        if let text = NSPasteboard.general.string(forType: .string) {
                            settings.apiKey = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("从剪贴板粘贴 API Key")

                    Button(action: { viewModel.showAPIKey.toggle() }) {
                        Image(systemName: viewModel.showAPIKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(viewModel.showAPIKey ? "隐藏 API Key" : "显示 API Key")
                }

                // Vision Model with dropdown picker
                HStack(spacing: 6) {
                    TextField(
                        "视觉模型",
                        text: $settings.visionModel,
                        prompt: Text("看图 OCR / 直译 / 问答，如 gemini-2.5-flash")
                    )
                    .textFieldStyle(.roundedBorder)

                    modelPickerMenu(
                        title: "选择视觉模型",
                        preferVision: true,
                        selection: $settings.visionModel
                    )
                }

                // Text Model with dropdown picker
                HStack(spacing: 6) {
                    TextField(
                        "文本模型",
                        text: $settings.textModel,
                        prompt: Text("本地 OCR 后翻译，如 gemini-2.5-flash")
                    )
                    .textFieldStyle(.roundedBorder)

                    modelPickerMenu(
                        title: "选择文本模型",
                        preferVision: false,
                        selection: $settings.textModel
                    )
                }

                HStack(spacing: 10) {
                    Button(action: { viewModel.fetchModels(settings: settings) }) {
                        if viewModel.isFetchingModels {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 4)
                        }
                        Text(viewModel.isFetchingModels ? "正在拉取..." : "拉取模型列表")
                    }
                    .disabled(viewModel.isFetchingModels || viewModel.isTesting)

                    Button(action: { viewModel.runConnectionTest(settings: settings) }) {
                        if viewModel.isTesting {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 4)
                        }
                        Text(viewModel.isTesting ? "正在测试..." : "测试 API 连接")
                    }
                    .disabled(viewModel.isTesting || viewModel.isFetchingModels)

                    if !settings.cachedModels.isEmpty {
                        Text("已缓存 \(settings.cachedModels.count) 个模型")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.top, 4)

                if let msg = viewModel.testStatusMessage {
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundColor(viewModel.testSucceeded ? .green : .red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Text("支持拉取 /models 接口后直接下拉选模型，也可手填任意模型名。API Key 仅保存在本机 ~/Library/Application Support/PinShot/secrets.json（权限 0600）。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func modelPickerMenu(title: String, preferVision: Bool, selection: Binding<String>) -> some View {
        Menu {
            if settings.cachedModels.isEmpty {
                Button("立即拉取在线模型列表...") {
                    viewModel.fetchModels(settings: settings)
                }
                Divider()
                Text("常用参考模型")
                ForEach(LLMProviderPreset.all) { preset in
                    let model = preferVision ? preset.defaultVisionModel : preset.defaultTextModel
                    Button("\(model)  (\(preset.name))") {
                        selection.wrappedValue = model
                    }
                }
            } else {
                if preferVision {
                    let visionList = viewModel.recommendedVisionModels(from: settings.cachedModels)
                    if !visionList.isEmpty {
                        Section("推荐多模态 / 视觉模型 (\(visionList.count))") {
                            ForEach(visionList, id: \.self) { model in
                                Button(action: { selection.wrappedValue = model }) {
                                    if selection.wrappedValue == model {
                                        Label(model, systemImage: "checkmark")
                                    } else {
                                        Text(model)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("全部已拉取模型 (\(settings.cachedModels.count))") {
                    ForEach(settings.cachedModels, id: \.self) { model in
                        Button(action: { selection.wrappedValue = model }) {
                            if selection.wrappedValue == model {
                                Label(model, systemImage: "checkmark")
                            } else {
                                Text(model)
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.down.circle")
                .font(.system(size: 15))
                .foregroundColor(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 22)
        .help(title)
    }

    private var ocrAndTranslateTab: some View {
        Form {
            Section("默认识别与翻译策略") {
                Picker("OCR 识别引擎", selection: $settings.ocrEngine) {
                    ForEach(OCREngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }

                Picker("翻译模式", selection: $settings.translateMode) {
                    ForEach(TranslateMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("默认目标语言", selection: $settings.targetLanguage) {
                    ForEach(TargetLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }

                Toggle("OCR 识别完成后自动复制到剪贴板", isOn: $settings.copyOCRAfterCapture)
            }

            Section("自定义提示词（Prompt）") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("大模型 OCR Prompt")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Button("恢复默认") {
                            settings.ocrPrompt = AppSettings.defaultOCRPrompt
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                    }
                    TextEditor(text: $settings.ocrPrompt)
                        .font(.system(size: 12))
                        .frame(height: 62)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.25)))
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("大模型翻译 Prompt")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Button("恢复默认") {
                            settings.translatePrompt = AppSettings.defaultTranslatePrompt
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                    }
                    TextEditor(text: $settings.translatePrompt)
                        .font(.system(size: 12))
                        .frame(height: 56)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.25)))
                }
            }
        }
        .formStyle(.grouped)
    }

    private var hotkeyAndPermissionTab: some View {
        Form {
            Section("自定义全局快捷键（点击右侧按钮后直接按键录制）") {
                ForEach(GlobalHotkeyAction.allCases) { action in
                    hotkeyRow(for: action)
                }

                if let hint = viewModel.hotkeyHintMessage {
                    Text(hint)
                        .font(.system(size: 11.5))
                        .foregroundColor(.accentColor)
                }

                HStack(spacing: 8) {
                    Text("快捷预设：")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)

                    Button("⌥ A/O/T/P/V/R/L") {
                        viewModel.stopRecording()
                        settings.applyHotkeyPreset(.optionLetters)
                        viewModel.hotkeyHintMessage = "已应用预设：⌥A / ⌥O / ⌥T / ⌥P / ⌥V / ⌥R / ⌥L"
                        DispatchQueue.main.async { viewModel.refreshPermission() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("⌘⇧ 1~7") {
                        viewModel.stopRecording()
                        settings.applyHotkeyPreset(.commandShiftNumbers)
                        viewModel.hotkeyHintMessage = "已应用预设：⌘⇧1 ~ ⌘⇧7"
                        DispatchQueue.main.async { viewModel.refreshPermission() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("⌃⇧ A~L") {
                        viewModel.stopRecording()
                        settings.applyHotkeyPreset(.controlShiftLetters)
                        viewModel.hotkeyHintMessage = "已应用预设：⌃⇧A / ⌃⇧O / ⌃⇧T / ⌃⇧P / ⌃⇧V / ⌃⇧R / ⌃⇧L"
                        DispatchQueue.main.async { viewModel.refreshPermission() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)

                Text("截图内操作：Enter 复制 · ESC 取消 · ⌘Z 撤销 · ⌘S 保存 PNG。贴图操作：滚轮缩放 · ⇧+滚轮调透明度 · 双击/ESC 关闭。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Section("系统权限状态") {
                HStack {
                    Image(systemName: viewModel.hasScreenPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(viewModel.hasScreenPermission ? .green : .orange)
                    Text(viewModel.hasScreenPermission ? "「屏幕录制」权限已授予" : "尚未授予「屏幕录制」权限（截图/录屏必需）")
                    Spacer()
                    Button("刷新状态") {
                        viewModel.refreshPermission()
                    }
                    Button("打开系统设置") {
                        ScreenCaptureService.shared.openScreenRecordingSettings()
                    }
                }

                HStack {
                    Image(systemName: viewModel.hasMicPermission ? "checkmark.circle.fill" : "mic.slash.fill")
                        .foregroundColor(viewModel.hasMicPermission ? .green : .orange)
                    Text(viewModel.hasMicPermission ? "「麦克风」权限已授予（录屏人声）" : "尚未授予「麦克风」权限（录屏收录人声需要）")
                    Spacer()
                    if !viewModel.hasMicPermission {
                        Button("请求授权") {
                            viewModel.requestMicPermission()
                        }
                    }
                    Button("隐私设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            viewModel.refreshPermission()
        }
    }

    @ViewBuilder
    private func hotkeyRow(for action: GlobalHotkeyAction) -> some View {
        let isRecording = viewModel.recordingAction == action
        let binding = settings.hotkey(for: action)
        let hasConflict = !isRecording && binding != nil && viewModel.conflictedHotkeys.contains(action)

        HStack {
            Text(action.title)
            if hasConflict {
                Text("已被占用")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.orange.opacity(0.14))
                    .cornerRadius(4)
                    .help("该快捷键可能与系统或其他软件冲突，建议重新录制一个组合")
            }
            Spacer()

            Button(action: { viewModel.startRecording(for: action) }) {
                Text(isRecording ? "请按下快捷键..." : (binding?.displayString ?? "点击录制"))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(isRecording ? .white : (binding == nil ? .secondary : .primary))
                    .frame(minWidth: 118)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isRecording ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isRecording ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)

            Button(action: {
                viewModel.stopRecording()
                settings.setHotkey(nil, for: action)
                viewModel.hotkeyHintMessage = "已清除「\(action.title)」快捷键"
            }) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary.opacity(binding == nil ? 0.25 : 0.75))
            }
            .buttonStyle(.borderless)
            .disabled(binding == nil)
            .help("清除此快捷键")
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private let viewModel = SettingsViewModel()

    private override init() {
        super.init()
    }

    func show() {
        viewModel.refreshPermission()
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(viewModel: viewModel))
        let win = NSWindow(contentViewController: hosting)
        win.title = "PinShot 偏好设置"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        self.window = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.stopRecording()
    }
}
