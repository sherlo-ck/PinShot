import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let captureController = CaptureOverlayController()
    private var aiResultControllers: [AIResultWindowController] = []
    private var videoStudioControllers: [VideoStudioWindowController] = []
    private var isRecordingScreen = false
    private var recordingElapsedText = "00:00"
    private var isLiveTranslating = false
    private var liveTranslateDisplayMode: LiveTranslateDisplayMode = .subtitleWindow

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupMainMenu()
        setupStatusItem()
        setupHotkeys()
        setupPinCallbacks()
        setupRecordingCallbacks()
        setupLiveTranslateCallbacks()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHotkeysDidChange),
            name: .pinShotHotkeysDidChange,
            object: nil
        )

        // Prompt screen recording permission early if not yet granted
        if !ScreenCaptureService.shared.hasScreenCapturePermission() {
            ScreenCaptureService.shared.requestScreenCapturePermission()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        captureController.cancelIfActive()
        RecordingCoordinator.shared.cancelSelection()
        LiveTranslateCoordinator.shared.cancelSelection()
        LiveTranslateCoordinator.shared.stop()

        if RecordingCoordinator.shared.isRecording {
            RecordingCoordinator.shared.stopBeforeTerminate {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        captureController.cancelIfActive()
        RecordingCoordinator.shared.cancelSelection()
        LiveTranslateCoordinator.shared.cancelSelection()
        LiveTranslateCoordinator.shared.stop()
        GlobalHotkeyManager.shared.unregisterAll()
    }

    private func dismissAllSelectionOverlays() {
        captureController.cancelIfActive()
        RecordingCoordinator.shared.cancelSelection()
        LiveTranslateCoordinator.shared.cancelSelection()
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "偏好设置...", action: #selector(actionOpenSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 PinShot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (enables ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z in all TextFields & SecureFields)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "PinShot")
            button.toolTip = "PinShot 截图与 AI 工具"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = AppSettings.shared

        let captureHint = settings.captureHotkey?.displayString ?? "未设置"
        let ocrHint = settings.ocrHotkey?.displayString ?? "未设置"
        let translateHint = settings.translateHotkey?.displayString ?? "未设置"
        let pinHint = settings.pinHotkey?.displayString ?? "未设置"
        let pinClipboardHint = settings.pinClipboardHotkey?.displayString ?? "未设置"
        let recordHint = settings.recordScreenHotkey?.displayString ?? "未设置"
        let liveTranslateHint = settings.liveTranslateHotkey?.displayString ?? "未设置"

        if isRecordingScreen {
            let stopRecordItem = NSMenuItem(
                title: "停止录屏并打开 AI 工坊  (\(recordingElapsedText))",
                action: #selector(actionStopRecording),
                keyEquivalent: ""
            )
            stopRecordItem.target = self
            stopRecordItem.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: nil)
            menu.addItem(stopRecordItem)
            menu.addItem(.separator())
        }

        if isLiveTranslating {
            let switchModeTitle = liveTranslateDisplayMode == .subtitleWindow
                ? "实时翻译：切换为「原地覆盖」模式"
                : "实时翻译：切换为「悬浮字幕窗」模式"
            let switchLiveItem = NSMenuItem(
                title: switchModeTitle,
                action: #selector(actionToggleLiveTranslateMode),
                keyEquivalent: ""
            )
            switchLiveItem.target = self
            switchLiveItem.image = NSImage(systemSymbolName: "rectangle.2.swap", accessibilityDescription: nil)
            menu.addItem(switchLiveItem)

            let stopLiveItem = NSMenuItem(
                title: "停止实时翻译",
                action: #selector(actionStopLiveTranslate),
                keyEquivalent: ""
            )
            stopLiveItem.target = self
            stopLiveItem.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil)
            menu.addItem(stopLiveItem)
            menu.addItem(.separator())
        }

        let captureItem = NSMenuItem(
            title: "区域截图与标注  (\(captureHint))",
            action: #selector(actionCaptureStandard),
            keyEquivalent: ""
        )
        captureItem.target = self
        captureItem.image = NSImage(systemSymbolName: "crop", accessibilityDescription: nil)
        menu.addItem(captureItem)

        let ocrItem = NSMenuItem(
            title: "快捷截图 OCR  (\(ocrHint))",
            action: #selector(actionCaptureOCR),
            keyEquivalent: ""
        )
        ocrItem.target = self
        ocrItem.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)
        menu.addItem(ocrItem)

        let translateItem = NSMenuItem(
            title: "快捷截图翻译  (\(translateHint))",
            action: #selector(actionCaptureTranslate),
            keyEquivalent: ""
        )
        translateItem.target = self
        translateItem.image = NSImage(systemSymbolName: "translate", accessibilityDescription: nil)
        menu.addItem(translateItem)

        let liveTranslateItem = NSMenuItem(
            title: "实时屏幕翻译（区域/全屏）  (\(liveTranslateHint))",
            action: #selector(actionLiveTranslate),
            keyEquivalent: ""
        )
        liveTranslateItem.target = self
        liveTranslateItem.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: nil)
        menu.addItem(liveTranslateItem)

        let liveFullTranslateItem = NSMenuItem(
            title: "全屏实时翻译（无字幕自动听声音）",
            action: #selector(actionLiveTranslateFullScreen),
            keyEquivalent: ""
        )
        liveFullTranslateItem.target = self
        liveFullTranslateItem.image = NSImage(systemSymbolName: "rectangle.on.rectangle.angled", accessibilityDescription: nil)
        menu.addItem(liveFullTranslateItem)

        let liveAudioTranslateItem = NSMenuItem(
            title: "系统声音实时同传（纯音频转中文）",
            action: #selector(actionLiveTranslateSystemAudio),
            keyEquivalent: ""
        )
        liveAudioTranslateItem.target = self
        liveAudioTranslateItem.image = NSImage(systemSymbolName: "waveform.badge.mic", accessibilityDescription: nil)
        menu.addItem(liveAudioTranslateItem)

        let pinItem = NSMenuItem(
            title: "快捷截图贴图  (\(pinHint))",
            action: #selector(actionCapturePin),
            keyEquivalent: ""
        )
        pinItem.target = self
        pinItem.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        menu.addItem(pinItem)

        menu.addItem(.separator())

        let pinClipboardItem = NSMenuItem(
            title: "贴图剪贴板内容（图片/文字）  (\(pinClipboardHint))",
            action: #selector(actionPinClipboard),
            keyEquivalent: ""
        )
        pinClipboardItem.target = self
        pinClipboardItem.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        menu.addItem(pinClipboardItem)

        menu.addItem(.separator())

        let recordAreaItem = NSMenuItem(
            title: "录制屏幕（区域/全屏）  (\(recordHint))",
            action: #selector(actionRecordScreen),
            keyEquivalent: ""
        )
        recordAreaItem.target = self
        recordAreaItem.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        menu.addItem(recordAreaItem)

        let recordFullItem = NSMenuItem(
            title: "全屏录制",
            action: #selector(actionRecordFullScreen),
            keyEquivalent: ""
        )
        recordFullItem.target = self
        recordFullItem.image = NSImage(systemSymbolName: "rectangle.inset.filled.and.person.filled", accessibilityDescription: nil)
        menu.addItem(recordFullItem)

        let toggleSysAudioItem = NSMenuItem(
            title: "录屏时录制系统声音",
            action: #selector(actionToggleRecordSystemAudio),
            keyEquivalent: ""
        )
        toggleSysAudioItem.target = self
        toggleSysAudioItem.state = settings.recordSystemAudio ? .on : .off
        menu.addItem(toggleSysAudioItem)

        let toggleMicItem = NSMenuItem(
            title: "录屏时录制人声（麦克风）",
            action: #selector(actionToggleRecordMic),
            keyEquivalent: ""
        )
        toggleMicItem.target = self
        toggleMicItem.state = settings.recordMicrophone ? .on : .off
        menu.addItem(toggleMicItem)

        let openVideoStudioItem = NSMenuItem(
            title: "视频 AI 工坊（导入本地视频）...",
            action: #selector(actionOpenLocalVideoStudio),
            keyEquivalent: ""
        )
        openVideoStudioItem.target = self
        openVideoStudioItem.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: nil)
        menu.addItem(openVideoStudioItem)

        let pinCount = PinWindowManager.shared.activePinCount
        if pinCount > 0 {
            let closeAllPins = NSMenuItem(
                title: "关闭全部贴图 (\(pinCount))",
                action: #selector(actionCloseAllPins),
                keyEquivalent: ""
            )
            closeAllPins.target = self
            menu.addItem(closeAllPins)
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "偏好设置（大模型 API / 快捷键）...",
            action: #selector(actionOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 PinShot",
            action: #selector(actionQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func setupHotkeys() {
        GlobalHotkeyManager.shared.onTrigger = { [weak self] action in
            switch action {
            case .capture:
                self?.startCapture(mode: .standard)
            case .ocr:
                self?.startCapture(mode: .ocr)
            case .translate:
                self?.startCapture(mode: .translate)
            case .pin:
                self?.startCapture(mode: .pin)
            case .pinClipboard:
                self?.actionPinClipboard()
            case .recordScreen:
                self?.actionRecordScreen()
            case .liveTranslate:
                self?.actionLiveTranslate()
            }
        }
        GlobalHotkeyManager.shared.register(from: AppSettings.shared)
    }

    private func setupRecordingCallbacks() {
        RecordingCoordinator.shared.onStateChanged = { [weak self] recording, elapsed in
            guard let self else { return }
            self.isRecordingScreen = recording
            self.recordingElapsedText = elapsed
            self.updateStatusBarAppearance()
        }
        RecordingCoordinator.shared.onRecordingFinished = { [weak self] url in
            self?.presentVideoStudio(for: url)
        }
    }

    private func setupLiveTranslateCallbacks() {
        LiveTranslateCoordinator.shared.onActiveStateChanged = { [weak self] active, mode in
            guard let self else { return }
            self.isLiveTranslating = active
            self.liveTranslateDisplayMode = mode
            self.updateStatusBarAppearance()
        }
        LiveTranslateCoordinator.shared.onOpenSettings = {
            SettingsWindowController.shared.show()
        }
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem.button else { return }
        if isRecordingScreen {
            let symbol = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "录制中")
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            button.image = symbol?.withSymbolConfiguration(config)
            button.title = " \(recordingElapsedText)"
        } else if isLiveTranslating {
            let symbol = NSImage(systemSymbolName: "captions.bubble.fill", accessibilityDescription: "实时翻译中")
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemCyan])
            button.image = symbol?.withSymbolConfiguration(config)
            button.title = " 译"
        } else {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "PinShot")
            button.title = ""
        }
    }

    private func setupPinCallbacks() {
        PinWindowManager.shared.onRequestOCR = { [weak self] image in
            self?.presentAIResult(image: image, mode: .ocr)
        }
        PinWindowManager.shared.onRequestTranslate = { [weak self] image in
            self?.presentAIResult(image: image, mode: .translate)
        }
    }

    @objc private func handleHotkeysDidChange() {
        GlobalHotkeyManager.shared.register(from: AppSettings.shared)
    }

    @objc private func actionCaptureStandard() {
        startCapture(mode: .standard)
    }

    @objc private func actionCaptureOCR() {
        startCapture(mode: .ocr)
    }

    @objc private func actionCaptureTranslate() {
        startCapture(mode: .translate)
    }

    @objc private func actionCapturePin() {
        startCapture(mode: .pin)
    }

    @objc private func actionPinClipboard() {
        if let payload = ClipboardPinRenderer.extractPayload() {
            PinWindowManager.shared.pin(image: payload.image, at: nil, sourceText: payload.sourceText)
        } else {
            NSSound.beep()
        }
    }

    @objc private func actionCloseAllPins() {
        PinWindowManager.shared.closeAll()
    }

    @objc private func actionRecordScreen() {
        dismissAllSelectionOverlays()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            RecordingCoordinator.shared.beginSelection(startFullScreen: false)
        }
    }

    @objc private func actionRecordFullScreen() {
        dismissAllSelectionOverlays()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            RecordingCoordinator.shared.beginSelection(startFullScreen: true)
        }
    }

    @objc private func actionStopRecording() {
        RecordingCoordinator.shared.stopAndFinish()
    }

    @objc private func actionToggleRecordSystemAudio() {
        AppSettings.shared.recordSystemAudio.toggle()
    }

    @objc private func actionToggleRecordMic() {
        AppSettings.shared.recordMicrophone.toggle()
    }

    @objc private func actionLiveTranslate() {
        if LiveTranslateCoordinator.shared.isRunning {
            LiveTranslateCoordinator.shared.stop()
            return
        }
        dismissAllSelectionOverlays()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            LiveTranslateCoordinator.shared.beginSelection(startFullScreen: false)
        }
    }

    @objc private func actionLiveTranslateFullScreen() {
        dismissAllSelectionOverlays()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            LiveTranslateCoordinator.shared.beginSelection(startFullScreen: true)
        }
    }

    @objc private func actionLiveTranslateSystemAudio() {
        dismissAllSelectionOverlays()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            LiveTranslateCoordinator.shared.startDirectSystemAudioTranslation()
        }
    }

    @objc private func actionToggleLiveTranslateMode() {
        LiveTranslateCoordinator.shared.toggleDisplayMode()
    }

    @objc private func actionStopLiveTranslate() {
        LiveTranslateCoordinator.shared.stop()
    }

    @objc private func actionOpenLocalVideoStudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            presentVideoStudio(for: url)
        }
    }

    private func presentVideoStudio(for url: URL) {
        let controller = VideoStudioWindowController(
            videoURL: url,
            onOpenSettings: {
                SettingsWindowController.shared.show()
            }
        )
        controller.onClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.videoStudioControllers.removeAll { $0 === controller }
        }
        videoStudioControllers.append(controller)
        controller.show()
    }

    @objc private func actionOpenSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func actionQuit() {
        NSApp.terminate(nil)
    }

    private func startCapture(mode: CaptureQuickAction) {
        dismissAllSelectionOverlays()
        // Delay slightly so menu bar closes before capturing screen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.captureController.beginCapture(quickAction: mode) { [weak self] result in
                self?.handleCaptureResult(result)
            }
        }
    }

    private func handleCaptureResult(_ result: CaptureResultAction) {
        switch result {
        case .copy(let image):
            ImageExportHelper.copyToPasteboard(image)
            flashMenuBarSuccess()

        case .save(let image):
            ImageExportHelper.saveImageWithPanel(image)

        case .pin(let image, let screenRect):
            PinWindowManager.shared.pin(image: image, at: screenRect)

        case .ocr(let image):
            presentAIResult(image: image, mode: .ocr)

        case .translate(let image):
            presentAIResult(image: image, mode: .translate)

        case .cancelled:
            break
        }
    }

    private func presentAIResult(image: NSImage, mode: AIResultMode) {
        let controller = AIResultWindowController(
            image: image,
            initialMode: mode,
            onOpenSettings: {
                SettingsWindowController.shared.show()
            },
            onPinImage: { img in
                PinWindowManager.shared.pin(image: img, at: nil)
            }
        )
        controller.onClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.aiResultControllers.removeAll { $0 === controller }
        }
        aiResultControllers.append(controller)
        controller.showAndRun()
    }

    private func flashMenuBarSuccess() {
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "已复制")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.updateStatusBarAppearance()
        }
    }
}
