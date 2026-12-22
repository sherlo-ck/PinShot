import AppKit
import Foundation
import SwiftUI

@MainActor
final class RecordingHUDState: ObservableObject {
    @Published var elapsedSeconds: Int = 0
    @Published var isPaused: Bool = false
    @Published var systemAudioEnabled: Bool = true
    @Published var systemAudioMuted: Bool = false
    @Published var micEnabled: Bool = true
    @Published var micMuted: Bool = false
    @Published var isFinalizing: Bool = false
    @Published var statusNote: String?

    var formattedTime: String {
        let mins = elapsedSeconds / 60
        let secs = elapsedSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var onTogglePause: (() -> Void)?
    var onToggleSystemAudio: (() -> Void)?
    var onToggleMic: (() -> Void)?
    var onStop: (() -> Void)?
    var onDiscard: (() -> Void)?
}

@MainActor
final class RecordingSetupBarState: ObservableObject {
    @Published var recordSystemAudio: Bool {
        didSet { AppSettings.shared.recordSystemAudio = recordSystemAudio }
    }
    @Published var recordMicrophone: Bool {
        didSet { AppSettings.shared.recordMicrophone = recordMicrophone }
    }
    @Published var isFullScreen: Bool = false
    @Published var selectionSizeText: String = ""

    var onSelectFullScreen: (() -> Void)?
    var onStartRecording: (() -> Void)?
    var onCancel: (() -> Void)?

    init() {
        self.recordSystemAudio = AppSettings.shared.recordSystemAudio
        self.recordMicrophone = AppSettings.shared.recordMicrophone
    }
}

@MainActor
final class RecordingCoordinator {
    static let shared = RecordingCoordinator()

    private let engine = ScreenRecorderEngine()
    private var selectionWindow: NSWindow?
    private var selectionCanvas: RecordingSelectionCanvasView?
    private var borderWindow: NSWindow?
    private var hudWindow: NSPanel?
    private let hudState = RecordingHUDState()
    private var timer: Timer?
    private var startTask: Task<Void, Never>?
    private var isStartingEngine = false
    private var cancelRequestedDuringStart = false

    private(set) var isSelecting = false
    private(set) var isRecording = false

    var onStateChanged: ((Bool, String) -> Void)?
    var onRecordingFinished: ((URL) -> Void)?

    private init() {}

    func beginSelection(startFullScreen: Bool = false) {
        if isRecording {
            stopAndFinish()
            return
        }
        cancelSelection()

        guard ScreenCaptureService.shared.hasScreenCapturePermission() else {
            ScreenCaptureService.shared.requestScreenCapturePermission()
            showAlert(
                title: "需要「屏幕录制」权限",
                message: "请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中开启 PinShot，然后重新启动应用。",
                openSettings: true
            )
            return
        }

        guard let screen = ScreenCaptureService.shared.activeScreenForMouse() else {
            showAlert(title: "无法开始录屏", message: "未检测到可用显示器。")
            return
        }

        isSelecting = true

        let win = RecordKeyWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.setFrame(screen.frame, display: true)
        win.isReleasedWhenClosed = false
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 50)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.hidesOnDeactivate = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.acceptsMouseMovedEvents = true

        let canvas = RecordingSelectionCanvasView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            screen: screen,
            initialFullScreen: startFullScreen
        )
        canvas.onStart = { [weak self] config in
            self?.cancelSelection()
            DispatchQueue.main.async {
                self?.startRecording(with: config)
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
        isSelecting = false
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

    func stopAndFinish() {
        guard isRecording, !hudState.isFinalizing else { return }
        if isStartingEngine {
            cancelRequestedDuringStart = true
            hudState.isFinalizing = true
            hudState.statusNote = "正在取消启动..."
            return
        }
        hudState.isFinalizing = true
        hudState.statusNote = "正在合成混音..."
        timer?.invalidate()
        timer = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = try await self.engine.stopRecording(discard: false)
                self.teardownRecordingUI()
                if let url {
                    self.onRecordingFinished?(url)
                }
            } catch {
                self.teardownRecordingUI()
                self.showAlert(title: "结束录屏失败", message: error.localizedDescription)
            }
        }
    }

    func discardRecording() {
        guard isRecording else { return }
        if isStartingEngine {
            cancelRequestedDuringStart = true
            hudState.isFinalizing = true
            return
        }
        hudState.isFinalizing = true
        timer?.invalidate()
        timer = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.engine.stopRecording(discard: true)
            self.teardownRecordingUI()
        }
    }

    func stopBeforeTerminate(completion: @escaping () -> Void) {
        guard isRecording else {
            completion()
            return
        }
        if isStartingEngine {
            cancelRequestedDuringStart = true
            teardownRecordingUI()
            completion()
            return
        }
        hudState.isFinalizing = true
        timer?.invalidate()
        timer = nil
        Task { @MainActor [weak self] in
            _ = try? await self?.engine.stopRecording(discard: false)
            self?.teardownRecordingUI()
            completion()
        }
    }

    private func startRecording(with config: RecordingConfig) {
        isRecording = true

        hudState.elapsedSeconds = 0
        hudState.isPaused = false
        hudState.systemAudioEnabled = config.recordSystemAudio
        hudState.systemAudioMuted = false
        hudState.micEnabled = config.recordMicrophone
        hudState.micMuted = false
        hudState.isFinalizing = false
        hudState.statusNote = nil

        hudState.onTogglePause = { [weak self] in
            guard let self else { return }
            let next = !self.hudState.isPaused
            self.hudState.isPaused = next
            self.engine.isPaused = next
        }
        hudState.onToggleSystemAudio = { [weak self] in
            guard let self, self.hudState.systemAudioEnabled else { return }
            let next = !self.hudState.systemAudioMuted
            self.hudState.systemAudioMuted = next
            self.engine.isSystemAudioMuted = next
        }
        hudState.onToggleMic = { [weak self] in
            guard let self, self.hudState.micEnabled else { return }
            let next = !self.hudState.micMuted
            self.hudState.micMuted = next
            self.engine.isMicrophoneMuted = next
        }
        hudState.onStop = { [weak self] in
            self?.stopAndFinish()
        }
        hudState.onDiscard = { [weak self] in
            self?.discardRecording()
        }

        // Show border & HUD first so we can exclude their CGWindowIDs from ScreenCaptureKit
        var excludedIDs: [CGWindowID] = []
        if let cropRect = config.cropRect {
            let borderWin = makeRecordingBorderWindow(screen: config.screen, topLeftCropRect: cropRect)
            borderWin.orderFrontRegardless()
            self.borderWindow = borderWin
            excludedIDs.append(CGWindowID(borderWin.windowNumber))
        }

        let hudWin = makeRecordingHUDWindow(screen: config.screen, topLeftCropRect: config.cropRect)
        hudWin.orderFrontRegardless()
        self.hudWindow = hudWin
        excludedIDs.append(CGWindowID(hudWin.windowNumber))

        engine.onStreamError = { [weak self] error in
            Task { @MainActor in
                guard let self, self.isRecording, !self.hudState.isFinalizing else { return }
                self.hudState.isFinalizing = true
                _ = try? await self.engine.stopRecording(discard: false)
                self.teardownRecordingUI()
                self.showAlert(title: "录屏中断", message: error.localizedDescription)
            }
        }

        onStateChanged?(true, hudState.formattedTime)
        isStartingEngine = true
        cancelRequestedDuringStart = false

        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.engine.startRecording(config: config, excludedWindowNumbers: excludedIDs)
                self.isStartingEngine = false
                if self.cancelRequestedDuringStart {
                    self.cancelRequestedDuringStart = false
                    _ = try? await self.engine.stopRecording(discard: true)
                    self.teardownRecordingUI()
                    return
                }
                if config.recordMicrophone && !result.micActive {
                    self.hudState.micEnabled = false
                    self.hudState.statusNote = "未获麦克风权限，仅录制画面与系统音"
                }
                self.startTimer()
            } catch {
                self.isStartingEngine = false
                let wasCancelled = self.cancelRequestedDuringStart
                self.cancelRequestedDuringStart = false
                self.teardownRecordingUI()
                if !wasCancelled {
                    self.showAlert(title: "无法启动录屏", message: error.localizedDescription)
                }
            }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording, !self.hudState.isPaused else { return }
                self.hudState.elapsedSeconds += 1
                self.onStateChanged?(true, self.hudState.formattedTime)
            }
        }
    }

    private func teardownRecordingUI() {
        isRecording = false
        timer?.invalidate()
        timer = nil
        hudState.isFinalizing = false

        let oldBorder = borderWindow
        let oldHUD = hudWindow
        borderWindow = nil
        hudWindow = nil

        oldBorder?.orderOut(nil)
        oldHUD?.orderOut(nil)

        DispatchQueue.main.async {
            oldBorder?.close()
            oldHUD?.close()
        }

        onStateChanged?(false, "00:00")
    }

    private func makeRecordingBorderWindow(screen: NSScreen, topLeftCropRect: CGRect) -> NSWindow {
        let padding: CGFloat = 3
        let globalX = screen.frame.minX + topLeftCropRect.minX - padding
        let globalY = screen.frame.maxY - topLeftCropRect.maxY - padding
        let frame = CGRect(
            x: globalX,
            y: globalY,
            width: topLeftCropRect.width + padding * 2,
            height: topLeftCropRect.height + padding * 2
        )

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.setFrame(frame, display: true)
        win.isReleasedWhenClosed = false
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 20)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        win.contentView = RecordingDashedBorderView(frame: CGRect(origin: .zero, size: frame.size))
        return win
    }

    private func makeRecordingHUDWindow(screen: NSScreen, topLeftCropRect: CGRect?) -> NSPanel {
        let host = NSHostingView(rootView: RecordingHUDView(state: hudState))
        host.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(400, host.fittingSize.width), height: max(46, host.fittingSize.height))

        let screenFrame = screen.visibleFrame
        var originX = screenFrame.midX - size.width / 2
        var originY = screenFrame.maxY - size.height - 16

        if let crop = topLeftCropRect {
            let cropBottomGlobalY = screen.frame.maxY - crop.maxY
            let cropTopGlobalY = screen.frame.maxY - crop.minY
            originX = min(
                max(screenFrame.minX + 12, screen.frame.minX + crop.midX - size.width / 2),
                screenFrame.maxX - size.width - 12
            )
            if cropBottomGlobalY - size.height - 12 >= screenFrame.minY {
                originY = cropBottomGlobalY - size.height - 12
            } else if cropTopGlobalY + 12 + size.height <= screenFrame.maxY {
                originY = cropTopGlobalY + 12
            }
        }

        let panel = RecordHUDPanel(
            contentRect: CGRect(origin: CGPoint(x: originX, y: originY), size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 25)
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

private final class RecordKeyWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class RecordHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class RecordingDashedBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: inset, xRadius: 4, yRadius: 4)
        path.lineWidth = 2.0
        let pattern: [CGFloat] = [6, 4]
        path.setLineDash(pattern, count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.92).setStroke()
        path.stroke()
    }
}

// MARK: - Floating Recording HUD View

private struct RecordingHUDView: View {
    @ObservedObject var state: RecordingHUDState

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.isPaused ? Color.orange : Color.red)
                        .frame(width: 9, height: 9)
                    Text(state.formattedTime)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(minWidth: 44, alignment: .leading)
                }

                Divider()
                    .frame(height: 18)

                // System Audio toggle
                Button(action: { state.onToggleSystemAudio?() }) {
                    HStack(spacing: 4) {
                        Image(systemName: (!state.systemAudioEnabled || state.systemAudioMuted) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 11.5))
                        Text("系统音")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor((!state.systemAudioEnabled || state.systemAudioMuted) ? .white.opacity(0.42) : .green)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.1))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(!state.systemAudioEnabled || state.isFinalizing)
                .help(state.systemAudioEnabled ? (state.systemAudioMuted ? "系统声音已静音（点击恢复）" : "系统声音录制中（点击静音）") : "本次未勾选系统声音")

                // Mic / Voice toggle
                Button(action: { state.onToggleMic?() }) {
                    HStack(spacing: 4) {
                        Image(systemName: (!state.micEnabled || state.micMuted) ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11.5))
                        Text("人声")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor((!state.micEnabled || state.micMuted) ? .white.opacity(0.42) : .cyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.1))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(!state.micEnabled || state.isFinalizing)
                .help(state.micEnabled ? (state.micMuted ? "人声已静音（点击恢复）" : "人声录制中（点击静音）") : "本次未勾选录制人声")

                // Pause / Resume
                Button(action: { state.onTogglePause?() }) {
                    Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.14))
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(state.isFinalizing)
                .help(state.isPaused ? "继续录制" : "暂停录制")

                // Stop & Edit
                Button(action: { state.onStop?() }) {
                    HStack(spacing: 4) {
                        if state.isFinalizing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10))
                        }
                        Text(state.isFinalizing ? "处理中" : "停止")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.red)
                    .cornerRadius(7)
                }
                .buttonStyle(.plain)
                .disabled(state.isFinalizing)

                // Discard
                Button(action: { state.onDiscard?() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(state.isFinalizing)
                .help("放弃本次录屏")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .background(Color.black.opacity(0.72))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )

            if let note = state.statusNote {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.75))
                    .cornerRadius(5)
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Pre-Recording Setup Bar

private struct RecordingSetupBarView: View {
    @ObservedObject var state: RecordingSetupBarState

    var body: some View {
        HStack(spacing: 10) {
            if !state.selectionSizeText.isEmpty {
                Text(state.selectionSizeText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
            }

            Button(action: { state.onSelectFullScreen?() }) {
                Label("全屏", systemImage: "rectangle.dashed")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(state.isFullScreen ? .white : .white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(state.isFullScreen ? Color.accentColor : Color.white.opacity(0.12))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)

            Divider()
                .frame(height: 18)

            Button(action: { state.recordSystemAudio.toggle() }) {
                HStack(spacing: 5) {
                    Image(systemName: state.recordSystemAudio ? "checkmark.square.fill" : "square")
                        .foregroundColor(state.recordSystemAudio ? .green : .white.opacity(0.55))
                    Image(systemName: state.recordSystemAudio ? "speaker.wave.2.fill" : "speaker.slash")
                    Text("系统声音")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(state.recordSystemAudio ? .white : .white.opacity(0.6))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(state.recordSystemAudio ? Color.green.opacity(0.24) : Color.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(state.recordSystemAudio ? Color.green.opacity(0.55) : Color.white.opacity(0.15), lineWidth: 1)
                )
                .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .help("勾选后同步录制电脑系统声音")

            Button(action: { state.recordMicrophone.toggle() }) {
                HStack(spacing: 5) {
                    Image(systemName: state.recordMicrophone ? "checkmark.square.fill" : "square")
                        .foregroundColor(state.recordMicrophone ? .cyan : .white.opacity(0.55))
                    Image(systemName: state.recordMicrophone ? "mic.fill" : "mic.slash")
                    Text("录制人声")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(state.recordMicrophone ? .white : .white.opacity(0.6))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(state.recordMicrophone ? Color.cyan.opacity(0.24) : Color.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(state.recordMicrophone ? Color.cyan.opacity(0.55) : Color.white.opacity(0.15), lineWidth: 1)
                )
                .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .help("勾选后通过麦克风同步录制人声；取消勾选则不录制麦克风")

            Divider()
                .frame(height: 18)

            Button(action: { state.onStartRecording?() }) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 7, height: 7)
                    Text("开始录制")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red)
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
        .background(Color.black.opacity(0.75))
        .cornerRadius(11)
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(Color.white.opacity(0.2), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Selection Overlay Canvas

@MainActor
private final class RecordingSelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    let screen: NSScreen
    var onStart: ((RecordingConfig) -> Void)?
    var onCancel: (() -> Void)?

    private let barState = RecordingSetupBarState()
    private var barHost: NSHostingView<RecordingSetupBarView>!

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
        barState.onStartRecording = { [weak self] in
            self?.triggerStart()
        }
        barState.onCancel = { [weak self] in
            self?.onCancel?()
        }

        let host = NSHostingView(rootView: RecordingSetupBarView(state: barState))
        addSubview(host)
        self.barHost = host

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)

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
        } else if let rect = selectionRect?.standardized, rect.width >= 32, rect.height >= 32 {
            crop = rect
        } else {
            crop = nil
        }

        let config = RecordingConfig(
            screen: screen,
            cropRect: crop,
            recordSystemAudio: barState.recordSystemAudio,
            recordMicrophone: barState.recordMicrophone,
            fps: 30
        )
        onStart?(config)
    }

    private func updateSizeLabel() {
        let scale = screen.backingScaleFactor
        let rect = selectionRect?.standardized ?? bounds
        let pxW = Int(round(rect.width * scale))
        let pxH = Int(round(rect.height * scale))
        barState.selectionSizeText = barState.isFullScreen || selectionRect == nil
            ? "全屏 \(pxW)×\(pxH)"
            : "\(pxW)×\(pxH)"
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
            // Centered near top for easy full-screen or drag-to-select start
            let x = (bounds.width - size.width) / 2
            let y: CGFloat = 46
            barHost.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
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
            ctx.setStrokeColor(NSColor.systemRed.cgColor)
            ctx.setLineWidth(2.0)
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.stroke(rect)
            ctx.restoreGState()
        } else {
            let tip = "拖拽框选录制区域，或直接点击上方「开始录制」全屏录屏 · ESC 取消"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let size = (tip as NSString).size(withAttributes: attrs)
            let box = CGRect(
                x: (bounds.width - size.width) / 2 - 14,
                y: 108,
                width: size.width + 28,
                height: size.height + 14
            )
            NSColor.black.withAlphaComponent(0.72).setFill()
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
            if let rect = selectionRect?.standardized, (rect.width < 32 || rect.height < 32) {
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
