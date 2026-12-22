import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class LiveTranslateSetupState: ObservableObject {
    @Published var displayMode: LiveTranslateDisplayMode {
        didSet { AppSettings.shared.liveTranslateMode = displayMode }
    }
    @Published var sourceMode: LiveTranslateSourceMode {
        didSet { AppSettings.shared.liveTranslateSourceMode = sourceMode }
    }
    @Published var audioLocale: AudioSpeechLocale {
        didSet { AppSettings.shared.liveTranslateAudioLocale = audioLocale }
    }
    @Published var targetLanguage: TargetLanguage {
        didSet { AppSettings.shared.targetLanguage = targetLanguage }
    }
    @Published var interval: LiveTranslateInterval = .balanced
    @Published var isFullScreen: Bool = false
    @Published var selectionSizeText: String = ""

    var onSelectFullScreen: (() -> Void)?
    var onStart: (() -> Void)?
    var onCancel: (() -> Void)?

    init() {
        self.displayMode = AppSettings.shared.liveTranslateMode
        self.sourceMode = AppSettings.shared.liveTranslateSourceMode
        self.audioLocale = AppSettings.shared.liveTranslateAudioLocale
        self.targetLanguage = AppSettings.shared.targetLanguage
    }
}

@MainActor
final class LiveTranslateCoordinator {
    static let shared = LiveTranslateCoordinator()

    private let engine = LiveTranslateEngine()
    let state = LiveTranslateState()

    private var selectionWindow: NSWindow?
    private var selectionCanvas: LiveTranslateSelectionCanvasView?
    private var watchBorderWindow: NSWindow?
    private var subtitlePanel: NSPanel?
    private var inPlaceWindow: NSWindow?
    private var miniControlPanel: NSPanel?

    private var currentRegion: LiveTranslateWatchRegion?
    private var cancellables: Set<AnyCancellable> = []

    var isRunning: Bool { state.isActive }
    var onActiveStateChanged: ((Bool, LiveTranslateDisplayMode) -> Void)?
    var onOpenSettings: (() -> Void)?

    private init() {
        observeStateChanges()
    }

    private func observeStateChanges() {
        state.$targetLanguage
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] newLang in
                AppSettings.shared.targetLanguage = newLang
                guard let self, self.state.isActive else { return }
                self.engine.clearCacheForLanguageChange()
            }
            .store(in: &cancellables)

        state.$sourceMode
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] newMode in
                AppSettings.shared.liveTranslateSourceMode = newMode
                guard let self, self.state.isActive else { return }
                self.engine.handleSourceModeChanged(state: self.state)
            }
            .store(in: &cancellables)

        state.$audioLocale
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] newLoc in
                AppSettings.shared.liveTranslateAudioLocale = newLoc
                guard let self, self.state.isActive else { return }
                self.engine.syncAudioSettings(state: self.state)
            }
            .store(in: &cancellables)

        state.$interval
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.state.isActive else { return }
                self.engine.syncAudioSettings(state: self.state)
            }
            .store(in: &cancellables)

        state.$overlayOpacity
            .receive(on: RunLoop.main)
            .sink { [weak self] opacity in
                self?.subtitlePanel?.alphaValue = CGFloat(opacity)
            }
            .store(in: &cancellables)
    }

    /// Starts live system audio-to-Chinese subtitle translation directly without needing region selection.
    func startDirectSystemAudioTranslation() {
        stop()
        cancelSelection()

        guard ScreenCaptureService.shared.hasScreenCapturePermission() else {
            ScreenCaptureService.shared.requestScreenCapturePermission()
            showAlert(
                title: "需要「屏幕录制」权限",
                message: "系统音频实时同传依赖 ScreenCaptureKit 权限。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中开启 PinShot，然后重启应用。",
                openSettings: true
            )
            return
        }

        guard let screen = ScreenCaptureService.shared.activeScreenForMouse() else {
            showAlert(title: "无法启动实时音频翻译", message: "未检测到可用显示器。")
            return
        }

        let region = LiveTranslateWatchRegion(screen: screen, cropRect: nil)
        let lang = AppSettings.shared.targetLanguage
        startLiveTranslation(
            region: region,
            mode: .subtitleWindow,
            sourceMode: .systemAudioOnly,
            audioLocale: AppSettings.shared.liveTranslateAudioLocale,
            language: lang,
            interval: .fast
        )
    }

    func beginSelection(startFullScreen: Bool = false) {
        stop()
        cancelSelection()

        guard ScreenCaptureService.shared.hasScreenCapturePermission() else {
            ScreenCaptureService.shared.requestScreenCapturePermission()
            showAlert(
                title: "需要「屏幕录制」权限",
                message: "实时翻译需要读取您框选区域的屏幕画面。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中开启 PinShot，然后重启应用。",
                openSettings: true
            )
            return
        }

        guard let screen = ScreenCaptureService.shared.activeScreenForMouse() else {
            showAlert(title: "无法启动实时翻译", message: "未检测到可用显示器。")
            return
        }

        let win = LiveSelectPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.setFrame(screen.frame, display: true)
        win.isReleasedWhenClosed = false
        // Strictly above Telegram video viewer, PiP, and full-screen overlays without deactivating underlying apps
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 50)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.hidesOnDeactivate = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.acceptsMouseMovedEvents = true

        let canvas = LiveTranslateSelectionCanvasView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen,
            initialFullScreen: startFullScreen
        )
        canvas.onStart = { [weak self] region, mode, sourceMode, audioLocale, lang, interval in
            self?.cancelSelection()
            DispatchQueue.main.async {
                self?.startLiveTranslation(
                    region: region,
                    mode: mode,
                    sourceMode: sourceMode,
                    audioLocale: audioLocale,
                    language: lang,
                    interval: interval
                )
            }
        }
        canvas.onCancel = { [weak self] in
            self?.cancelSelection()
        }

        win.contentView = canvas
        self.selectionWindow = win
        self.selectionCanvas = canvas

        win.orderFrontRegardless()
        win.makeKey()
        win.makeFirstResponder(canvas)
    }

    func cancelSelection() {
        let oldWin = selectionWindow
        let oldCanvas = selectionCanvas
        selectionWindow = nil
        selectionCanvas = nil
        oldCanvas?.onStart = nil
        oldCanvas?.onCancel = nil
        oldWin?.orderOut(nil)
        DispatchQueue.main.async {
            oldWin?.contentView = nil
            oldWin?.close()
        }
    }

    func switchDisplayMode(to newMode: LiveTranslateDisplayMode) {
        guard state.isActive, let region = currentRegion else { return }
        state.displayMode = newMode
        AppSettings.shared.liveTranslateMode = newMode

        teardownModeWindowsOnly()
        presentModeWindows(for: region, mode: newMode)
        onActiveStateChanged?(true, newMode)
    }

    func toggleDisplayMode() {
        let next: LiveTranslateDisplayMode = state.displayMode == .subtitleWindow ? .inPlaceOverlay : .subtitleWindow
        switchDisplayMode(to: next)
    }

    func stop() {
        engine.stop()
        state.isActive = false
        state.isPaused = false
        state.isTranslating = false
        currentRegion = nil

        let oldBorder = watchBorderWindow
        watchBorderWindow = nil
        oldBorder?.orderOut(nil)
        DispatchQueue.main.async {
            oldBorder?.close()
        }

        teardownModeWindowsOnly()
        onActiveStateChanged?(false, state.displayMode)
    }

    // MARK: - Start & Windows

    private func startLiveTranslation(
        region: LiveTranslateWatchRegion,
        mode: LiveTranslateDisplayMode,
        sourceMode: LiveTranslateSourceMode,
        audioLocale: AudioSpeechLocale,
        language: TargetLanguage,
        interval: LiveTranslateInterval
    ) {
        currentRegion = region
        state.isActive = true
        state.isPaused = false
        state.isTranslating = false
        state.isListeningSystemAudio = (sourceMode == .systemAudioOnly)
        state.displayMode = mode
        state.sourceMode = sourceMode
        state.audioLocale = audioLocale
        state.targetLanguage = language
        state.interval = interval
        state.blocks = []
        state.combinedOriginal = ""
        state.combinedTranslation = ""
        state.errorMessage = nil
        state.statusText = sourceMode == .systemAudioOnly ? "🔊 正在监听电脑系统声音..." : "正在识别画面..."

        state.onSwitchDisplayMode = { [weak self] targetMode in
            self?.switchDisplayMode(to: targetMode)
        }
        state.onTogglePause = { [weak self] in
            guard let self else { return }
            self.state.isPaused.toggle()
            self.engine.syncAudioSettings(state: self.state)
            self.state.statusText = self.state.isPaused ? "已暂停实时翻译" : "继续监听中..."
            if !self.state.isPaused {
                self.engine.requestImmediateRefresh()
            }
        }
        state.onForceRefresh = { [weak self] in
            self?.engine.requestImmediateRefresh()
        }
        state.onReselectRegion = { [weak self] in
            self?.beginSelection(startFullScreen: false)
        }
        state.onOpenSettings = { [weak self] in
            self?.onOpenSettings?()
        }
        state.onStop = { [weak self] in
            self?.stop()
        }

        if let cropRect = region.cropRect {
            let border = makeWatchBorderWindow(screen: region.screen, topLeftCropRect: cropRect)
            border.orderFrontRegardless()
            self.watchBorderWindow = border
        }

        presentModeWindows(for: region, mode: mode)
        onActiveStateChanged?(true, mode)

        engine.start(region: region, state: state) { [weak self] in
            self?.activeExcludedWindowIDs() ?? []
        }
    }

    private func presentModeWindows(for region: LiveTranslateWatchRegion, mode: LiveTranslateDisplayMode) {
        switch mode {
        case .subtitleWindow:
            let panel = makeSubtitlePanel(for: region)
            panel.orderFrontRegardless()
            self.subtitlePanel = panel

        case .inPlaceOverlay:
            let overlay = makeInPlaceOverlayWindow(for: region)
            overlay.orderFrontRegardless()
            self.inPlaceWindow = overlay

            let mini = makeMiniControlPanel(for: region)
            mini.orderFrontRegardless()
            self.miniControlPanel = mini
        }
    }

    private func teardownModeWindowsOnly() {
        let oldSub = subtitlePanel
        let oldOverlay = inPlaceWindow
        let oldMini = miniControlPanel
        subtitlePanel = nil
        inPlaceWindow = nil
        miniControlPanel = nil

        oldSub?.orderOut(nil)
        oldOverlay?.orderOut(nil)
        oldMini?.orderOut(nil)

        DispatchQueue.main.async {
            oldSub?.close()
            oldOverlay?.close()
            oldMini?.close()
        }
    }

    private func activeExcludedWindowIDs() -> [CGWindowID] {
        var ids: [CGWindowID] = []
        if let n = watchBorderWindow?.windowNumber, n > 0 { ids.append(CGWindowID(n)) }
        if let n = subtitlePanel?.windowNumber, n > 0 { ids.append(CGWindowID(n)) }
        if let n = inPlaceWindow?.windowNumber, n > 0 { ids.append(CGWindowID(n)) }
        if let n = miniControlPanel?.windowNumber, n > 0 { ids.append(CGWindowID(n)) }
        return ids
    }

    private static let overlayWindowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 20)

    private func makeWatchBorderWindow(screen: NSScreen, topLeftCropRect: CGRect) -> NSWindow {
        let pad: CGFloat = 3
        let frame = CGRect(
            x: screen.frame.minX + topLeftCropRect.minX - pad,
            y: screen.frame.maxY - topLeftCropRect.maxY - pad,
            width: topLeftCropRect.width + pad * 2,
            height: topLeftCropRect.height + pad * 2
        )
        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.setFrame(frame, display: true)
        win.isReleasedWhenClosed = false
        win.level = Self.overlayWindowLevel
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        win.contentView = LiveWatchBorderView(frame: CGRect(origin: .zero, size: frame.size))
        return win
    }

    private func makeSubtitlePanel(for region: LiveTranslateWatchRegion) -> NSPanel {
        let vf = region.screen.visibleFrame
        let panelW: CGFloat = min(680, max(480, region.effectiveTopLeftRect.width))
        let panelH: CGFloat = 178

        let globalRegion = region.globalAppKitFrame
        var originX = min(max(vf.minX + 16, globalRegion.midX - panelW / 2), vf.maxX - panelW - 16)
        var originY: CGFloat
        if region.cropRect == nil {
            // Full screen -> place cleanly near bottom center like subtitles
            originX = vf.midX - panelW / 2
            originY = vf.minY + 34
        } else if globalRegion.minY - panelH - 12 >= vf.minY {
            originY = globalRegion.minY - panelH - 12
        } else if globalRegion.maxY + 12 + panelH <= vf.maxY {
            originY = globalRegion.maxY + 12
        } else {
            originY = vf.minY + 28
        }

        let panel = LiveFloatingPanel(
            contentRect: CGRect(x: originX, y: originY, width: panelW, height: panelH),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Self.overlayWindowLevel.rawValue + 5)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.alphaValue = CGFloat(state.overlayOpacity)
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 420, height: 120)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: LiveSubtitlePanelView(state: state))
        return panel
    }

    private func makeInPlaceOverlayWindow(for region: LiveTranslateWatchRegion) -> NSWindow {
        let frame = region.globalAppKitFrame
        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.setFrame(frame, display: true)
        win.isReleasedWhenClosed = false
        win.level = Self.overlayWindowLevel
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true // 100% click-through & scroll-through!
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        win.contentView = NSHostingView(rootView: LiveInPlaceOverlayView(state: state))
        return win
    }

    private func makeMiniControlPanel(for region: LiveTranslateWatchRegion) -> NSPanel {
        let host = NSHostingView(rootView: LiveMiniControlBarView(state: state))
        host.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(460, host.fittingSize.width), height: max(44, host.fittingSize.height))

        let vf = region.screen.visibleFrame
        let globalRegion = region.globalAppKitFrame
        var originX = min(max(vf.minX + 12, globalRegion.midX - size.width / 2), vf.maxX - size.width - 12)
        var originY = vf.maxY - size.height - 14
        if region.cropRect != nil {
            if globalRegion.maxY + 10 + size.height <= vf.maxY {
                originY = globalRegion.maxY + 10
            } else if globalRegion.minY - size.height - 10 >= vf.minY {
                originY = globalRegion.minY - size.height - 10
            }
        } else {
            originX = vf.midX - size.width / 2
        }

        let panel = LiveFloatingPanel(
            contentRect: CGRect(origin: CGPoint(x: originX, y: originY), size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Self.overlayWindowLevel.rawValue + 10)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = host
        return panel
    }

    private func showAlert(title: String, message: String, openSettings: Bool = false) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        if openSettings {
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                ScreenCaptureService.shared.openScreenRecordingSettings()
            }
        } else {
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }
}

// MARK: - Supporting Windows & Border

private final class LiveSelectPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class LiveFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class LiveWatchBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: inset, xRadius: 5, yRadius: 5)
        path.lineWidth = 2.0
        let pattern: [CGFloat] = [7, 4]
        path.setLineDash(pattern, count: 2, phase: 0)
        NSColor.systemCyan.withAlphaComponent(0.88).setStroke()
        path.stroke()
    }
}

// MARK: - Mode A: Floating Subtitle Window View

private struct LiveSubtitlePanelView: View {
    @ObservedObject var state: LiveTranslateState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact control header
            HStack(spacing: 7) {
                if state.isListeningSystemAudio && !state.isPaused {
                    HStack(spacing: 2) {
                        ForEach(0..<4, id: \.self) { idx in
                            let threshold = Double(idx + 1) * 0.08
                            let active = state.audioLevel >= threshold
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(active ? Color.green : Color.white.opacity(0.22))
                                .frame(width: 2.5, height: CGFloat(5 + idx * 2))
                        }
                    }
                    .help("实时系统音量表（绿条跳动表示已收到电脑声音）")
                } else {
                    Circle()
                        .fill(state.isPaused ? Color.orange : (state.isTranslating ? Color.cyan : Color.green))
                        .frame(width: 8, height: 8)
                }

                Text(state.statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.78))
                    .lineLimit(1)

                Spacer(minLength: 4)

                // Source Mode switcher (Auto OCR+Audio / System Audio Only / Screen Only)
                Menu {
                    ForEach(LiveTranslateSourceMode.allCases) { sm in
                        Button(sm.displayName) { state.sourceMode = sm }
                    }
                    if state.sourceMode != .screenTextOnly {
                        Divider()
                        Section("系统语音源语言（非音频大模型时使用）") {
                            ForEach(AudioSpeechLocale.allCases) { loc in
                                Button(loc.displayName) { state.audioLocale = loc }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: state.isListeningSystemAudio ? "speaker.wave.2.fill" : "text.viewfinder")
                        Text(state.sourceMode.shortName)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(state.isListeningSystemAudio ? .green : .white.opacity(0.92))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(state.isListeningSystemAudio ? Color.green.opacity(0.22) : Color.white.opacity(0.12))
                    .cornerRadius(5)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("切换输入源：无字幕时自动读取系统声音 / 仅听系统声音 / 仅画面文字")

                // Switch to In-Place Overlay
                Button(action: { state.onSwitchDisplayMode?(.inPlaceOverlay) }) {
                    HStack(spacing: 3) {
                        Image(systemName: "square.on.square.dashed")
                        Text("原地覆盖")
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.purple.opacity(0.45))
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .help("切换为原地覆盖模式（译文直接贴在原文字位置，鼠标可穿透）")

                // Target language menu
                Menu {
                    ForEach(TargetLanguage.allCases) { lang in
                        Button(lang.displayName) { state.targetLanguage = lang }
                    }
                } label: {
                    Text(state.targetLanguage.displayName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.12))
                        .cornerRadius(5)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                // Speed menu
                Menu {
                    ForEach(LiveTranslateInterval.allCases) { iv in
                        Button(iv.displayName) { state.interval = iv }
                    }
                } label: {
                    Text(state.interval.displayName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.10))
                        .cornerRadius(5)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Button(action: { state.showOriginalText.toggle() }) {
                    Text("原文")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(state.showOriginalText ? .cyan : .white.opacity(0.45))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(state.showOriginalText ? 0.14 : 0.06))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .help("显示或隐藏双语原文")

                // Font size controls
                Button(action: { state.fontSize = max(13, state.fontSize - 2) }) {
                    Text("A-")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.8))
                }
                .buttonStyle(.plain)

                Button(action: { state.fontSize = min(28, state.fontSize + 2) }) {
                    Text("A+")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.8))
                }
                .buttonStyle(.plain)

                Button(action: { state.onTogglePause?() }) {
                    Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.88))
                }
                .buttonStyle(.plain)
                .help(state.isPaused ? "继续监听" : "暂停监听")

                Button(action: { state.onReselectRegion?() }) {
                    Image(systemName: "crop")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help("重新框选翻译区域")

                Button(action: { state.copyTranslation() }) {
                    Image(systemName: state.copiedFeedback ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundColor(state.copiedFeedback ? .green : .white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help("复制当前译文")

                Button(action: { state.onStop?() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("关闭实时翻译")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.06))

            Divider().background(Color.white.opacity(0.14))

            // Body: Translation + Optional Original
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let error = state.errorMessage {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(error)
                                .font(.system(size: 12))
                                .foregroundColor(.orange)
                            Spacer()
                            Button("API 设置") { state.onOpenSettings?() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        .padding(8)
                        .background(Color.orange.opacity(0.12))
                        .cornerRadius(6)
                    }

                    if state.showOriginalText && !state.combinedOriginal.isEmpty {
                        Text(state.combinedOriginal)
                            .font(.system(size: max(12, state.fontSize - 4), weight: .regular))
                            .foregroundColor(.white.opacity(0.55))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if state.combinedTranslation.isEmpty {
                        Text(state.isTranslating ? "正在翻译中..." : "等待监控区域出现文字...")
                            .font(.system(size: state.fontSize, weight: .medium))
                            .foregroundColor(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(state.combinedTranslation)
                            .font(.system(size: state.fontSize, weight: .semibold))
                            .foregroundColor(.white)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.76))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.cyan.opacity(0.45), lineWidth: 1.2)
        )
        .preferredColorScheme(.dark)
    }
}

// MARK: - Mode B: Click-Through In-Place Overlay + Mini Control Bar

private struct LiveInPlaceOverlayView: View {
    @ObservedObject var state: LiveTranslateState

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(state.blocks) { block in
                    if !block.translatedText.isEmpty {
                        let norm = block.normalizedRect
                        let boxW = max(36, norm.width * geo.size.width + 12)
                        let boxH = max(22, norm.height * geo.size.height + 6)
                        let x = min(max(4, norm.minX * geo.size.width - 4), max(4, geo.size.width - 64))
                        let y = min(max(4, norm.minY * geo.size.height - 2), max(4, geo.size.height - boxH - 4))
                        let adaptiveFont = min(20, max(12, min(boxH * 0.62, state.fontSize)))
                        let maxPillW = min(max(boxW + 48, 180), max(80, geo.size.width - x - 8))

                        Text(block.translatedText)
                            .font(.system(size: adaptiveFont, weight: .semibold))
                            .foregroundColor(.white)
                            .lineSpacing(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .frame(minWidth: min(boxW, maxPillW), maxWidth: maxPillW, minHeight: boxH, alignment: .leading)
                            .background(Color.black.opacity(0.84))
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.cyan.opacity(0.45), lineWidth: 0.9)
                            )
                            .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                            .offset(x: x, y: y)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
    }
}

private struct LiveMiniControlBarView: View {
    @ObservedObject var state: LiveTranslateState

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(state.isPaused ? Color.orange : (state.isTranslating ? Color.cyan : Color.green))
                .frame(width: 8, height: 8)

            Text(state.errorMessage != nil ? "翻译出错" : "原地覆盖 · \(state.statusText)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(state.errorMessage != nil ? .orange : .white.opacity(0.9))
                .lineLimit(1)
                .frame(maxWidth: 165, alignment: .leading)
                .help(state.errorMessage ?? state.statusText)

            Divider().frame(height: 16)

            Menu {
                ForEach(LiveTranslateSourceMode.allCases) { sm in
                    Button(sm.displayName) { state.sourceMode = sm }
                }
            } label: {
                Text(state.sourceMode.shortName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(state.isListeningSystemAudio ? .green : .white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(state.isListeningSystemAudio ? Color.green.opacity(0.22) : Color.white.opacity(0.12))
                    .cornerRadius(5)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("切换输入源模式")

            Button(action: { state.onSwitchDisplayMode?(.subtitleWindow) }) {
                HStack(spacing: 3) {
                    Image(systemName: "captions.bubble")
                    Text("切回字幕窗")
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.7))
                .cornerRadius(6)
            }
            .buttonStyle(.plain)

            Menu {
                ForEach(TargetLanguage.allCases) { lang in
                    Button(lang.displayName) { state.targetLanguage = lang }
                }
            } label: {
                Text(state.targetLanguage.displayName)
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(5)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button(action: { state.onTogglePause?() }) {
                Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .help(state.isPaused ? "继续" : "暂停")

            Button(action: { state.onForceRefresh?() }) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .help("立即重新识别翻译")

            Button(action: { state.onReselectRegion?() }) {
                Image(systemName: "crop")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .help("重新框选区域")

            Button(action: { state.onStop?() }) {
                HStack(spacing: 3) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                    Text("停止")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.85))
                .cornerRadius(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.76))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.cyan.opacity(0.45), lineWidth: 1)
        )
        .preferredColorScheme(.dark)
    }
}

// MARK: - Pre-Start Region Selection Setup Bar & Canvas

private struct LiveTranslateSetupBarView: View {
    @ObservedObject var state: LiveTranslateSetupState

    var body: some View {
        HStack(spacing: 9) {
            if !state.selectionSizeText.isEmpty {
                Text(state.selectionSizeText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
            }

            Button(action: { state.onSelectFullScreen?() }) {
                Label("全屏", systemImage: "rectangle.dashed")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(state.isFullScreen ? Color.accentColor : Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)

            Divider().frame(height: 18)

            // Display Mode Switcher
            HStack(spacing: 4) {
                ForEach(LiveTranslateDisplayMode.allCases) { m in
                    Button(action: { state.displayMode = m }) {
                        Text(m.displayName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(state.displayMode == m ? Color.purple.opacity(0.75) : Color.white.opacity(0.1))
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Source Mode (Auto fallback to system audio / Audio Only / Screen Only)
            Menu {
                ForEach(LiveTranslateSourceMode.allCases) { sm in
                    Button(sm.displayName) { state.sourceMode = sm }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: state.sourceMode == .screenTextOnly ? "text.viewfinder" : "speaker.wave.2.fill")
                    Text(state.sourceMode.shortName)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(state.sourceMode == .screenTextOnly ? Color.white.opacity(0.12) : Color.green.opacity(0.32))
                .cornerRadius(6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("无字幕时自动读取系统音频转中文")

            // Target language menu
            Menu {
                ForEach(TargetLanguage.allCases) { lang in
                    Button(lang.displayName) { state.targetLanguage = lang }
                }
            } label: {
                Text(state.targetLanguage.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            // Interval menu
            Menu {
                ForEach(LiveTranslateInterval.allCases) { iv in
                    Button(iv.displayName) { state.interval = iv }
                }
            } label: {
                Text(state.interval.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Divider().frame(height: 18)

            Button(action: { state.onStart?() }) {
                HStack(spacing: 5) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10))
                    Text("开始实时翻译")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.cyan.opacity(0.85))
                .cornerRadius(7)
            }
            .buttonStyle(.plain)

            Button(action: { state.onCancel?() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("取消 (ESC)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.76))
        .cornerRadius(11)
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(Color.cyan.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
        .preferredColorScheme(.dark)
    }
}

@MainActor
private final class LiveTranslateSelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    let screen: NSScreen
    var onStart: ((LiveTranslateWatchRegion, LiveTranslateDisplayMode, LiveTranslateSourceMode, AudioSpeechLocale, TargetLanguage, LiveTranslateInterval) -> Void)?
    var onCancel: (() -> Void)?

    private let barState = LiveTranslateSetupState()
    private var barHost: NSHostingView<LiveTranslateSetupBarView>!

    private var selectionRect: CGRect?
    private var dragStart: CGPoint = .zero
    private var originalRect: CGRect = .zero
    private var isDraggingNew = false
    private var isMovingSelection = false
    private var mouseLocation: CGPoint = .zero

    init(frame: CGRect, screen: NSScreen, initialFullScreen: Bool) {
        self.screen = screen
        super.init(frame: frame)

        barState.onSelectFullScreen = { [weak self] in
            guard let self else { return }
            self.selectionRect = self.bounds
            self.barState.isFullScreen = true
            self.updateSizeLabel()
            self.layoutBar()
            self.needsDisplay = true
        }
        barState.onStart = { [weak self] in
            self?.triggerStart()
        }
        barState.onCancel = { [weak self] in
            self?.onCancel?()
        }

        let host = NSHostingView(rootView: LiveTranslateSetupBarView(state: barState))
        addSubview(host)
        self.barHost = host

        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))

        if initialFullScreen {
            selectionRect = bounds
            barState.isFullScreen = true
        }
        updateSizeLabel()
        layoutBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func triggerStart() {
        let crop: CGRect?
        if barState.isFullScreen || selectionRect == nil {
            crop = nil
        } else if let r = selectionRect?.standardized, r.width >= 32, r.height >= 24 {
            crop = r
        } else {
            crop = nil
        }
        let region = LiveTranslateWatchRegion(screen: screen, cropRect: crop)
        onStart?(region, barState.displayMode, barState.sourceMode, barState.audioLocale, barState.targetLanguage, barState.interval)
    }

    private func updateSizeLabel() {
        let scale = screen.backingScaleFactor
        let rect = selectionRect?.standardized ?? bounds
        let pxW = Int(round(rect.width * scale))
        let pxH = Int(round(rect.height * scale))
        barState.selectionSizeText = (barState.isFullScreen || selectionRect == nil) ? "全屏" : "\(pxW)×\(pxH)"
    }

    private func layoutBar() {
        barHost.layoutSubtreeIfNeeded()
        let size = barHost.fittingSize
        let margin: CGFloat = 14

        if let rect = selectionRect?.standardized, !barState.isFullScreen, rect.width > 20, rect.height > 20 {
            var x = rect.midX - size.width / 2
            x = min(max(margin, x), bounds.width - size.width - margin)
            var y = rect.maxY + 12
            if y + size.height > bounds.height - margin {
                y = rect.minY - size.height - 12
            }
            if y < margin {
                y = bounds.height - size.height - 40
            }
            barHost.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        } else {
            barHost.frame = CGRect(x: (bounds.width - size.width) / 2, y: 46, width: size.width, height: size.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        if let rect = selectionRect?.standardized, rect.width > 4, rect.height > 4 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(rect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        if let rect = selectionRect?.standardized, rect.width > 4, rect.height > 4 {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.systemCyan.cgColor)
            ctx.setLineWidth(2.0)
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.stroke(rect)
            ctx.restoreGState()
        } else {
            let tip = "拖拽框选要实时翻译的区域（如字幕/游戏对话/文档），或直接点上方「开始实时翻译」全屏翻译 · ESC 取消"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let size = (tip as NSString).size(withAttributes: attrs)
            let box = CGRect(x: (bounds.width - size.width) / 2 - 14, y: 108, width: size.width + 28, height: size.height + 14)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
            (tip as NSString).draw(at: CGPoint(x: box.minX + 14, y: box.minY + 7), withAttributes: attrs)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        mouseLocation = convert(event.locationInWindow, from: nil)
        if barHost.frame.contains(mouseLocation) {
            NSCursor.arrow.set()
        } else if let rect = selectionRect, !barState.isFullScreen, rect.contains(mouseLocation) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if barHost.frame.contains(pt) { return }

        if let rect = selectionRect?.standardized, !barState.isFullScreen, rect.contains(pt) {
            isMovingSelection = true
            dragStart = pt
            originalRect = rect
            return
        }

        isDraggingNew = true
        barState.isFullScreen = false
        dragStart = pt
        selectionRect = CGRect(origin: pt, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = CGPoint(
            x: min(max(0, convert(event.locationInWindow, from: nil).x), bounds.width),
            y: min(max(0, convert(event.locationInWindow, from: nil).y), bounds.height)
        )
        if isDraggingNew {
            selectionRect = CGRect(
                x: min(dragStart.x, pt.x),
                y: min(dragStart.y, pt.y),
                width: abs(pt.x - dragStart.x),
                height: abs(pt.y - dragStart.y)
            )
            updateSizeLabel()
            needsDisplay = true
        } else if isMovingSelection {
            var next = originalRect.offsetBy(dx: pt.x - dragStart.x, dy: pt.y - dragStart.y)
            next.origin.x = min(max(0, next.origin.x), bounds.width - next.width)
            next.origin.y = min(max(0, next.origin.y), bounds.height - next.height)
            selectionRect = next
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingNew {
            isDraggingNew = false
            if let rect = selectionRect?.standardized, (rect.width < 32 || rect.height < 24) {
                selectionRect = nil
            }
            updateSizeLabel()
            layoutBar()
            needsDisplay = true
        } else if isMovingSelection {
            isMovingSelection = false
            layoutBar()
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            triggerStart()
            return
        }
        super.keyDown(with: event)
    }
}
