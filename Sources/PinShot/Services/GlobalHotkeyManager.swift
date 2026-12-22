import Carbon
import Foundation

enum GlobalHotkeyAction: UInt32, CaseIterable, Identifiable {
    case capture = 1
    case ocr = 2
    case translate = 3
    case pin = 4
    case pinClipboard = 5
    case recordScreen = 6
    case liveTranslate = 7

    var id: UInt32 { rawValue }

    var title: String {
        switch self {
        case .capture: return "区域截图与标注"
        case .ocr: return "快捷截图 OCR"
        case .translate: return "快捷截图翻译"
        case .pin: return "快捷截图贴图"
        case .pinClipboard: return "贴图剪贴板内容（图片/文字）"
        case .recordScreen: return "录制屏幕（区域/全屏）"
        case .liveTranslate: return "实时屏幕翻译（区域/全屏）"
        }
    }
}

@MainActor
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    var onTrigger: ((GlobalHotkeyAction) -> Void)?

    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var eventHandlerRef: EventHandlerRef?
    private static let signature: OSType = 0x50534854 // 'PSHT'
    private var isPaused: Bool = false
    private(set) var failedActions: Set<GlobalHotkeyAction> = []

    private init() {}

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            unregisterAll()
        } else {
            register(from: AppSettings.shared)
        }
    }

    func register(from settings: AppSettings) {
        unregisterAll()
        guard !isPaused else { return }
        installHandlerIfNeeded()

        for action in GlobalHotkeyAction.allCases {
            if let binding = settings.hotkey(for: action) {
                registerKey(id: action, keyCode: binding.keyCode, modifiers: binding.carbonModifiers)
            }
        }
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            if let ref {
                UnregisterEventHotKey(ref)
            }
        }
        hotKeyRefs.removeAll()
        failedActions.removeAll()
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr,
               hotKeyID.signature == GlobalHotkeyManager.signature,
               let action = GlobalHotkeyAction(rawValue: hotKeyID.id) {
                DispatchQueue.main.async {
                    GlobalHotkeyManager.shared.onTrigger?(action)
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }

    private func registerKey(id: GlobalHotkeyAction, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id.rawValue)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRefs.append(ref)
        } else {
            failedActions.insert(id)
        }
    }
}
