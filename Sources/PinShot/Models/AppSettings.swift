import AppKit
import Carbon
import Foundation

enum OCREngine: String, CaseIterable, Codable, Identifiable {
    case localVision = "local_vision"
    case llmVision = "llm_vision"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localVision:
            return "本地 Vision（离线免费·极速）"
        case .llmVision:
            return "大模型视觉（高精度·支持表格公式）"
        }
    }
}

enum TranslateMode: String, CaseIterable, Codable, Identifiable {
    case visionDirect = "vision_direct"
    case ocrThenTextLLM = "ocr_then_text"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .visionDirect:
            return "视觉大模型看图直译（保留语境排版）"
        case .ocrThenTextLLM:
            return "本地 OCR + 文本大模型翻译（省 Token·兼容纯文本模型）"
        }
    }
}

enum TargetLanguage: String, CaseIterable, Codable, Identifiable {
    case autoZhEn = "auto_zh_en"
    case zhCN = "zh_cn"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .autoZhEn: return "自动中英互译"
        case .zhCN: return "简体中文"
        case .english: return "English"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        }
    }

    var promptInstruction: String {
        switch self {
        case .autoZhEn:
            return "如果原文主要是中文，请翻译为自然地道的英文；如果原文主要是外文（如英文、日文、韩文等），请翻译为自然流畅的简体中文。"
        case .zhCN:
            return "请翻译为自然流畅的简体中文。"
        case .english:
            return "Translate into natural, idiomatic English."
        case .japanese:
            return "自然な日本語に翻訳してください。"
        case .korean:
            return "자연스러운 한국어로 번역해 주세요."
        }
    }
}

enum HotkeyPreset: String, CaseIterable, Codable, Identifiable {
    case optionLetters = "option_letters"
    case commandShiftNumbers = "cmd_shift_numbers"
    case controlShiftLetters = "ctrl_shift_letters"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .optionLetters:
            return "⌥A 截图 / ⌥O OCR / ⌥T 翻译 / ⌥P 贴图"
        case .commandShiftNumbers:
            return "⌘⇧1 截图 / ⌘⇧2 OCR / ⌘⇧3 翻译 / ⌘⇧4 贴图"
        case .controlShiftLetters:
            return "⌃⇧A 截图 / ⌃⇧O OCR / ⌃⇧T 翻译 / ⌃⇧P 贴图"
        }
    }

    var captureHint: String {
        switch self {
        case .optionLetters: return "⌥A"
        case .commandShiftNumbers: return "⌘⇧1"
        case .controlShiftLetters: return "⌃⇧A"
        }
    }

    var ocrHint: String {
        switch self {
        case .optionLetters: return "⌥O"
        case .commandShiftNumbers: return "⌘⇧2"
        case .controlShiftLetters: return "⌃⇧O"
        }
    }

    var translateHint: String {
        switch self {
        case .optionLetters: return "⌥T"
        case .commandShiftNumbers: return "⌘⇧3"
        case .controlShiftLetters: return "⌃⇧T"
        }
    }

    var pinHint: String {
        switch self {
        case .optionLetters: return "⌥P"
        case .commandShiftNumbers: return "⌘⇧4"
        case .controlShiftLetters: return "⌃⇧P"
        }
    }
}

struct LLMProviderPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let baseURL: String
    let defaultVisionModel: String
    let defaultTextModel: String
    let supportsVision: Bool

    static let all: [LLMProviderPreset] = [
        LLMProviderPreset(
            id: "openai",
            name: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultVisionModel: "gpt-4o-mini",
            defaultTextModel: "gpt-4o-mini",
            supportsVision: true
        ),
        LLMProviderPreset(
            id: "gemini",
            name: "Google Gemini (OpenAI 兼容)",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            defaultVisionModel: "gemini-2.5-flash",
            defaultTextModel: "gemini-2.5-flash",
            supportsVision: true
        ),
        LLMProviderPreset(
            id: "qwen",
            name: "通义千问 (DashScope)",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            defaultVisionModel: "qwen3.8-flash",
            defaultTextModel: "qwen-plus",
            supportsVision: true
        ),
        LLMProviderPreset(
            id: "deepseek",
            name: "DeepSeek（纯文本）",
            baseURL: "https://api.deepseek.com/v1",
            defaultVisionModel: "deepseek-chat",
            defaultTextModel: "deepseek-chat",
            supportsVision: false
        ),
        LLMProviderPreset(
            id: "zhipu",
            name: "智谱清言 (BigModel)",
            baseURL: "https://open.bigmodel.cn/api/paas/v4",
            defaultVisionModel: "glm-4v-flash",
            defaultTextModel: "glm-4-flash",
            supportsVision: true
        ),
        LLMProviderPreset(
            id: "openrouter",
            name: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            defaultVisionModel: "google/gemini-2.5-flash",
            defaultTextModel: "google/gemini-2.5-flash",
            supportsVision: true
        ),
        LLMProviderPreset(
            id: "ollama",
            name: "Ollama（本机）",
            baseURL: "http://localhost:11434/v1",
            defaultVisionModel: "qwen2.5vl",
            defaultTextModel: "qwen2.5",
            supportsVision: true
        )
    ]
}

final class SecretStore {
    static let shared = SecretStore()

    private let dirURL: URL
    private let fileURL: URL

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("PinShot", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        self.dirURL = dir
        self.fileURL = dir.appendingPathComponent("secrets.json")
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    func loadAPIKey() -> String {
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return ""
        }
        return dict["apiKey"] ?? ""
    }

    func saveAPIKey(_ key: String) {
        let dict = ["apiKey": key]
        guard let data = try? JSONEncoder().encode(dict) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)

        // Create temporary file with 0o600 upfront so credentials are never world-readable on disk (avoids TOCTOU)
        let tmpURL = dirURL.appendingPathComponent(".secrets_\(UUID().uuidString).tmp")
        let created = fm.createFile(atPath: tmpURL.path, contents: data, attributes: [.posixPermissions: 0o600])
        if created {
            if fm.fileExists(atPath: fileURL.path) {
                if (try? fm.replaceItemAt(fileURL, withItemAt: tmpURL)) == nil {
                    try? fm.removeItem(at: tmpURL)
                }
            } else {
                if (try? fm.moveItem(at: tmpURL, to: fileURL)) == nil {
                    try? fm.removeItem(at: tmpURL)
                }
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard
    private var isBatchUpdatingHotkeys = false

    @Published var baseURL: String {
        didSet { defaults.set(baseURL, forKey: "llm.baseURL") }
    }
    @Published var apiKey: String {
        didSet { SecretStore.shared.saveAPIKey(apiKey) }
    }
    @Published var visionModel: String {
        didSet { defaults.set(visionModel, forKey: "llm.visionModel") }
    }
    @Published var textModel: String {
        didSet { defaults.set(textModel, forKey: "llm.textModel") }
    }
    @Published var ocrEngine: OCREngine {
        didSet { defaults.set(ocrEngine.rawValue, forKey: "ocr.engine") }
    }
    @Published var translateMode: TranslateMode {
        didSet { defaults.set(translateMode.rawValue, forKey: "translate.mode") }
    }
    @Published var targetLanguage: TargetLanguage {
        didSet { defaults.set(targetLanguage.rawValue, forKey: "translate.targetLanguage") }
    }
    @Published var ocrPrompt: String {
        didSet { defaults.set(ocrPrompt, forKey: "llm.ocrPrompt") }
    }
    @Published var translatePrompt: String {
        didSet { defaults.set(translatePrompt, forKey: "llm.translatePrompt") }
    }
    @Published var captureHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(captureHotkey, forKey: "hotkey.capture")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var ocrHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(ocrHotkey, forKey: "hotkey.ocr")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var translateHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(translateHotkey, forKey: "hotkey.translate")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var pinHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(pinHotkey, forKey: "hotkey.pin")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var pinClipboardHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(pinClipboardHotkey, forKey: "hotkey.pinClipboard")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var recordScreenHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(recordScreenHotkey, forKey: "hotkey.recordScreen")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var liveTranslateHotkey: HotkeyBinding? {
        didSet {
            saveHotkey(liveTranslateHotkey, forKey: "hotkey.liveTranslate")
            notifyHotkeysChangedIfNeeded()
        }
    }
    @Published var copyOCRAfterCapture: Bool {
        didSet { defaults.set(copyOCRAfterCapture, forKey: "ocr.autoCopy") }
    }
    @Published var recordSystemAudio: Bool {
        didSet { defaults.set(recordSystemAudio, forKey: "recording.systemAudio") }
    }
    @Published var recordMicrophone: Bool {
        didSet { defaults.set(recordMicrophone, forKey: "recording.microphone") }
    }
    @Published var liveTranslateMode: LiveTranslateDisplayMode {
        didSet { defaults.set(liveTranslateMode.rawValue, forKey: "liveTranslate.mode") }
    }
    @Published var liveTranslateSourceMode: LiveTranslateSourceMode {
        didSet { defaults.set(liveTranslateSourceMode.rawValue, forKey: "liveTranslate.sourceMode") }
    }
    @Published var liveTranslateAudioLocale: AudioSpeechLocale {
        didSet { defaults.set(liveTranslateAudioLocale.rawValue, forKey: "liveTranslate.audioLocale") }
    }
    @Published var cachedModels: [String] {
        didSet { defaults.set(cachedModels, forKey: "llm.cachedModels") }
    }

    static let defaultOCRPrompt = """
请精确识别图片中的所有文字内容。要求：
1. 尽量保留原有的段落换行、列表和缩进结构；
2. 若包含表格请转为 Markdown 表格，若包含代码请使用代码块，若包含数学公式请使用 LaTeX；
3. 直接输出识别到的内容，不要添加多余的开场白或解释。
"""

    static let defaultTranslatePrompt = """
请将图片中的文字内容进行高质量翻译。要求：
1. 保持原有信息结构清晰易读，保留专有名词/代码片段的准确性；
2. 直接输出翻译结果，无需啰嗦的开场白。
"""

    private init() {
        self.baseURL = defaults.string(forKey: "llm.baseURL") ?? "https://api.openai.com/v1"
        self.apiKey = SecretStore.shared.loadAPIKey()
        self.visionModel = defaults.string(forKey: "llm.visionModel") ?? "gpt-4o-mini"
        self.textModel = defaults.string(forKey: "llm.textModel") ?? "gpt-4o-mini"
        self.ocrEngine = OCREngine(rawValue: defaults.string(forKey: "ocr.engine") ?? "") ?? .localVision
        self.translateMode = TranslateMode(rawValue: defaults.string(forKey: "translate.mode") ?? "") ?? .visionDirect
        self.targetLanguage = TargetLanguage(rawValue: defaults.string(forKey: "translate.targetLanguage") ?? "") ?? .autoZhEn
        self.ocrPrompt = defaults.string(forKey: "llm.ocrPrompt") ?? Self.defaultOCRPrompt
        self.translatePrompt = defaults.string(forKey: "llm.translatePrompt") ?? Self.defaultTranslatePrompt
        self.captureHotkey = Self.loadHotkey(from: defaults, key: "hotkey.capture", defaultValue: .defaultCapture)
        self.ocrHotkey = Self.loadHotkey(from: defaults, key: "hotkey.ocr", defaultValue: .defaultOCR)
        self.translateHotkey = Self.loadHotkey(from: defaults, key: "hotkey.translate", defaultValue: .defaultTranslate)
        self.pinHotkey = Self.loadHotkey(from: defaults, key: "hotkey.pin", defaultValue: .defaultPin)
        self.pinClipboardHotkey = Self.loadHotkey(from: defaults, key: "hotkey.pinClipboard", defaultValue: .defaultPinClipboard)
        self.recordScreenHotkey = Self.loadHotkey(from: defaults, key: "hotkey.recordScreen", defaultValue: .defaultRecordScreen)
        self.liveTranslateHotkey = Self.loadHotkey(from: defaults, key: "hotkey.liveTranslate", defaultValue: .defaultLiveTranslate)
        self.copyOCRAfterCapture = defaults.object(forKey: "ocr.autoCopy") as? Bool ?? false
        self.recordSystemAudio = defaults.object(forKey: "recording.systemAudio") as? Bool ?? true
        self.recordMicrophone = defaults.object(forKey: "recording.microphone") as? Bool ?? true
        self.liveTranslateMode = LiveTranslateDisplayMode(rawValue: defaults.string(forKey: "liveTranslate.mode") ?? "") ?? .subtitleWindow
        self.liveTranslateSourceMode = LiveTranslateSourceMode(rawValue: defaults.string(forKey: "liveTranslate.sourceMode") ?? "") ?? .autoFallbackAudio
        self.liveTranslateAudioLocale = AudioSpeechLocale(rawValue: defaults.string(forKey: "liveTranslate.audioLocale") ?? "") ?? .enUS
        self.cachedModels = defaults.stringArray(forKey: "llm.cachedModels") ?? []
    }

    private func saveHotkey(_ binding: HotkeyBinding?, forKey key: String) {
        if let binding, let data = try? JSONEncoder().encode(binding) {
            defaults.set(data, forKey: key)
            defaults.set(false, forKey: key + ".disabled")
        } else {
            defaults.removeObject(forKey: key)
            defaults.set(true, forKey: key + ".disabled")
        }
    }

    private static func loadHotkey(from defaults: UserDefaults, key: String, defaultValue: HotkeyBinding) -> HotkeyBinding? {
        if defaults.bool(forKey: key + ".disabled") {
            return nil
        }
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(HotkeyBinding.self, from: data) {
            return decoded
        }
        return defaultValue
    }

    private func notifyHotkeysChangedIfNeeded() {
        guard !isBatchUpdatingHotkeys else { return }
        NotificationCenter.default.post(name: .pinShotHotkeysDidChange, object: nil)
    }

    func applyHotkeyPreset(_ preset: HotkeyPreset) {
        isBatchUpdatingHotkeys = true
        defer {
            isBatchUpdatingHotkeys = false
            NotificationCenter.default.post(name: .pinShotHotkeysDidChange, object: nil)
        }
        switch preset {
        case .optionLetters:
            captureHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(optionKey))
            ocrHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_O), carbonModifiers: UInt32(optionKey))
            translateHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: UInt32(optionKey))
            pinHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(optionKey))
            pinClipboardHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: UInt32(optionKey))
            recordScreenHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_R), carbonModifiers: UInt32(optionKey))
            liveTranslateHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: UInt32(optionKey))
        case .commandShiftNumbers:
            let mods = UInt32(cmdKey | shiftKey)
            captureHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_1), carbonModifiers: mods)
            ocrHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_2), carbonModifiers: mods)
            translateHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_3), carbonModifiers: mods)
            pinHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_4), carbonModifiers: mods)
            pinClipboardHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_5), carbonModifiers: mods)
            recordScreenHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_6), carbonModifiers: mods)
            liveTranslateHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_7), carbonModifiers: mods)
        case .controlShiftLetters:
            let mods = UInt32(controlKey | shiftKey)
            captureHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: mods)
            ocrHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_O), carbonModifiers: mods)
            translateHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: mods)
            pinHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: mods)
            pinClipboardHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: mods)
            recordScreenHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_R), carbonModifiers: mods)
            liveTranslateHotkey = HotkeyBinding(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: mods)
        }
    }

    func setHotkey(_ binding: HotkeyBinding?, for action: GlobalHotkeyAction) {
        isBatchUpdatingHotkeys = true
        defer {
            isBatchUpdatingHotkeys = false
            NotificationCenter.default.post(name: .pinShotHotkeysDidChange, object: nil)
        }
        // Clear duplicate binding on other actions to prevent conflict
        if let binding {
            if action != .capture && captureHotkey == binding { captureHotkey = nil }
            if action != .ocr && ocrHotkey == binding { ocrHotkey = nil }
            if action != .translate && translateHotkey == binding { translateHotkey = nil }
            if action != .pin && pinHotkey == binding { pinHotkey = nil }
            if action != .pinClipboard && pinClipboardHotkey == binding { pinClipboardHotkey = nil }
            if action != .recordScreen && recordScreenHotkey == binding { recordScreenHotkey = nil }
            if action != .liveTranslate && liveTranslateHotkey == binding { liveTranslateHotkey = nil }
        }
        switch action {
        case .capture: captureHotkey = binding
        case .ocr: ocrHotkey = binding
        case .translate: translateHotkey = binding
        case .pin: pinHotkey = binding
        case .pinClipboard: pinClipboardHotkey = binding
        case .recordScreen: recordScreenHotkey = binding
        case .liveTranslate: liveTranslateHotkey = binding
        }
    }

    func hotkey(for action: GlobalHotkeyAction) -> HotkeyBinding? {
        switch action {
        case .capture: return captureHotkey
        case .ocr: return ocrHotkey
        case .translate: return translateHotkey
        case .pin: return pinHotkey
        case .pinClipboard: return pinClipboardHotkey
        case .recordScreen: return recordScreenHotkey
        case .liveTranslate: return liveTranslateHotkey
        }
    }

    func applyPreset(_ preset: LLMProviderPreset) {
        baseURL = preset.baseURL
        visionModel = preset.defaultVisionModel
        textModel = preset.defaultTextModel
        cachedModels = []
        if !preset.supportsVision {
            ocrEngine = .localVision
            translateMode = .ocrThenTextLLM
        }
    }
}

extension Notification.Name {
    static let pinShotHotkeysDidChange = Notification.Name("PinShotHotkeysDidChange")
}
