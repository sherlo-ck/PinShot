import AppKit
import Foundation

enum LiveTranslateDisplayMode: String, CaseIterable, Codable, Identifiable {
    case subtitleWindow = "subtitle"
    case inPlaceOverlay = "inplace"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .subtitleWindow: return "悬浮字幕窗"
        case .inPlaceOverlay: return "原地覆盖"
        }
    }

    var shortName: String {
        switch self {
        case .subtitleWindow: return "字幕窗"
        case .inPlaceOverlay: return "原地覆盖"
        }
    }
}

enum LiveTranslateSourceMode: String, CaseIterable, Codable, Identifiable {
    case autoFallbackAudio = "auto"
    case visionDirect = "vision_direct"
    case systemAudioOnly = "audio_only"
    case screenTextOnly = "screen_only"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .autoFallbackAudio: return "自动（有字幕OCR / 无字幕听声音）"
        case .visionDirect: return "看图直译（专治花字/综艺日韩字幕）"
        case .systemAudioOnly: return "仅系统声音（无字幕同声传译）"
        case .screenTextOnly: return "仅画面文字（本地OCR）"
        }
    }

    var shortName: String {
        switch self {
        case .autoFallbackAudio: return "自动+听音"
        case .visionDirect: return "看图直译"
        case .systemAudioOnly: return "听系统音"
        case .screenTextOnly: return "仅OCR"
        }
    }
}

enum AudioSpeechLocale: String, CaseIterable, Codable, Identifiable {
    case enUS = "en-US"
    case jaJP = "ja-JP"
    case koKR = "ko-KR"
    case zhCN = "zh-CN"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .enUS: return "英语"
        case .jaJP: return "日语"
        case .koKR: return "韩语"
        case .zhCN: return "中文"
        }
    }
}

enum LiveTranslateInterval: Double, CaseIterable, Identifiable {
    case fast = 0.6
    case balanced = 1.2
    case relaxed = 2.5

    var id: Double { rawValue }

    var displayName: String {
        switch self {
        case .fast: return "极速 0.6s"
        case .balanced: return "均衡 1.2s"
        case .relaxed: return "省流 2.5s"
        }
    }
}

struct LiveTranslateWatchRegion {
    let screen: NSScreen
    /// Top-left point coordinates relative to `screen`, or `nil` for full screen.
    let cropRect: CGRect?

    var effectiveTopLeftRect: CGRect {
        cropRect?.standardized ?? CGRect(origin: .zero, size: screen.frame.size)
    }

    /// Global AppKit bottom-left screen coordinates for placing overlay windows.
    var globalAppKitFrame: CGRect {
        let local = effectiveTopLeftRect
        let sf = screen.frame
        return CGRect(
            x: sf.minX + local.minX,
            y: sf.maxY - local.maxY,
            width: local.width,
            height: local.height
        )
    }
}

struct LiveTextBlock: Identifiable, Equatable {
    let id: Int
    let originalText: String
    var translatedText: String
    /// Normalized [0, 1] top-left coordinates within the watched region
    let normalizedRect: CGRect
}

@MainActor
final class LiveTranslateState: ObservableObject {
    @Published var isActive: Bool = false
    @Published var isPaused: Bool = false
    @Published var isTranslating: Bool = false
    @Published var isListeningSystemAudio: Bool = false
    @Published var audioLevel: Double = 0.0

    @Published var displayMode: LiveTranslateDisplayMode = .subtitleWindow
    @Published var sourceMode: LiveTranslateSourceMode = .autoFallbackAudio
    @Published var audioLocale: AudioSpeechLocale = .enUS
    @Published var targetLanguage: TargetLanguage = AppSettings.shared.targetLanguage
    @Published var interval: LiveTranslateInterval = .balanced
    @Published var showOriginalText: Bool = true
    @Published var fontSize: CGFloat = 17
    @Published var overlayOpacity: Double = 0.88

    @Published var blocks: [LiveTextBlock] = []
    @Published var combinedOriginal: String = ""
    @Published var combinedTranslation: String = ""
    @Published var statusText: String = "监听画面变化中..."
    @Published var errorMessage: String?
    @Published var copiedFeedback: Bool = false

    var onSwitchDisplayMode: ((LiveTranslateDisplayMode) -> Void)?
    var onTogglePause: (() -> Void)?
    var onForceRefresh: (() -> Void)?
    var onReselectRegion: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onStop: (() -> Void)?

    func copyTranslation() {
        let text = combinedTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
            self?.copiedFeedback = false
        }
    }
}
