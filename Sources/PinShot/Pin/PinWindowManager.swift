import AppKit
import Foundation

@MainActor
final class PinWindowManager {
    static let shared = PinWindowManager()

    private var controllers: [PinWindowController] = []

    var onRequestOCR: ((NSImage) -> Void)?
    var onRequestTranslate: ((NSImage) -> Void)?

    private init() {}

    func pin(image: NSImage, at screenRect: CGRect?, sourceText: String? = nil) {
        let targetRect: CGRect
        if let rect = screenRect, rect.width >= 16, rect.height >= 16 {
            targetRect = rect
        } else {
            let mouse = NSEvent.mouseLocation
            let size = image.size
            let width = max(60, size.width)
            let height = max(60, size.height)
            var origin = CGPoint(x: mouse.x - width / 2, y: mouse.y - height / 2)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
                let vf = screen.visibleFrame
                origin.x = min(max(vf.minX + 12, origin.x), max(vf.minX + 12, vf.maxX - width - 12))
                origin.y = min(max(vf.minY + 12, origin.y), max(vf.minY + 12, vf.maxY - height - 12))
            }
            targetRect = CGRect(x: origin.x, y: origin.y, width: width, height: height)
        }

        let controller = PinWindowController(image: image, initialRect: targetRect, sourceText: sourceText)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.controllers.removeAll { $0 === controller }
        }
        controller.onCloseAll = { [weak self] in
            self?.closeAll()
        }
        controller.onOCR = { [weak self] img in
            self?.onRequestOCR?(img)
        }
        controller.onTranslate = { [weak self] img in
            self?.onRequestTranslate?(img)
        }

        controllers.append(controller)
        controller.show()
    }

    func closeAll() {
        let current = controllers
        controllers.removeAll()
        for controller in current {
            controller.forceClose()
        }
    }

    var activePinCount: Int { controllers.count }
}

@MainActor
private final class PinPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class PinWindowController: NSObject {
    let image: NSImage
    let sourceText: String?
    let originalSize: NSSize
    private let panel: PinPanel
    private let contentView: PinContentView

    var onClose: (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onOCR: ((NSImage) -> Void)?
    var onTranslate: ((NSImage) -> Void)?

    private var currentScale: CGFloat = 1.0
    private var currentOpacity: CGFloat = 1.0

    init(image: NSImage, initialRect: CGRect, sourceText: String? = nil) {
        self.image = image
        self.sourceText = sourceText
        self.originalSize = initialRect.size

        let panel = PinPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false

        let view = PinContentView(frame: CGRect(origin: .zero, size: initialRect.size), image: image)
        panel.contentView = view

        self.panel = panel
        self.contentView = view
        super.init()

        view.onScrollZoom = { [weak self] delta in
            self?.adjustZoom(delta: delta)
        }
        view.onScrollOpacity = { [weak self] delta in
            self?.adjustOpacity(delta: delta)
        }
        view.onDoubleClick = { [weak self] in
            self?.closeSelf()
        }
        view.onKeyEscape = { [weak self] in
            self?.closeSelf()
        }
        view.onCopy = { [weak self] in
            guard let self else { return }
            ImageExportHelper.copyToPasteboard(self.image)
            self.contentView.showHUD("已复制图片")
        }
        view.onSave = { [weak self] in
            guard let self else { return }
            ImageExportHelper.saveImageWithPanel(self.image, window: self.panel)
        }
        view.menuProvider = { [weak self] in
            self?.buildContextMenu()
        }
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func forceClose() {
        let win = panel
        win.orderOut(nil)
        DispatchQueue.main.async {
            win.close()
        }
    }

    private func closeSelf() {
        forceClose()
        onClose?()
    }

    private func adjustZoom(delta: CGFloat) {
        let factor: CGFloat = delta > 0 ? 1.06 : 0.94
        let nextScale = min(max(0.2, currentScale * factor), 4.0)
        applyScale(nextScale)
    }

    private func applyScale(_ newScale: CGFloat) {
        currentScale = newScale
        let oldFrame = panel.frame
        let newWidth = max(48, round(originalSize.width * currentScale))
        let newHeight = max(48, round(originalSize.height * currentScale))
        let newOrigin = CGPoint(
            x: oldFrame.midX - newWidth / 2,
            y: oldFrame.midY - newHeight / 2
        )
        let newFrame = CGRect(origin: newOrigin, size: CGSize(width: newWidth, height: newHeight))
        panel.setFrame(newFrame, display: true)
        contentView.frame = CGRect(origin: .zero, size: newFrame.size)
        contentView.showHUD("\(Int(round(currentScale * 100)))%")
    }

    private func adjustOpacity(delta: CGFloat) {
        let step: CGFloat = delta > 0 ? 0.05 : -0.05
        let nextOpacity = min(max(0.2, currentOpacity + step), 1.0)
        applyOpacity(nextOpacity)
    }

    private func applyOpacity(_ opacity: CGFloat) {
        currentOpacity = opacity
        panel.alphaValue = opacity
        contentView.showHUD("透明度 \(Int(round(opacity * 100)))%")
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let copyItem = NSMenuItem(title: "复制图片", action: #selector(menuCopy), keyEquivalent: "c")
        copyItem.target = self
        menu.addItem(copyItem)

        if sourceText != nil {
            let copyTextItem = NSMenuItem(title: "复制原文内容", action: #selector(menuCopySourceText), keyEquivalent: "")
            copyTextItem.target = self
            menu.addItem(copyTextItem)
        }

        let saveItem = NSMenuItem(title: "保存为 PNG...", action: #selector(menuSave), keyEquivalent: "s")
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let ocrItem = NSMenuItem(title: "OCR 识别文字", action: #selector(menuOCR), keyEquivalent: "")
        ocrItem.target = self
        menu.addItem(ocrItem)

        let translateItem = NSMenuItem(title: "AI 翻译内容", action: #selector(menuTranslate), keyEquivalent: "")
        translateItem.target = self
        menu.addItem(translateItem)

        menu.addItem(.separator())

        let resetZoom = NSMenuItem(title: "重置为 100% 大小", action: #selector(menuResetZoom), keyEquivalent: "0")
        resetZoom.target = self
        menu.addItem(resetZoom)

        let opacitySubmenu = NSMenu()
        for percent in [100, 80, 60, 40] {
            let item = NSMenuItem(title: "\(percent)%", action: #selector(menuSetOpacity(_:)), keyEquivalent: "")
            item.tag = percent
            item.target = self
            opacitySubmenu.addItem(item)
        }
        let opacityMenuItem = NSMenuItem(title: "透明度 (⇧+滚轮)", action: nil, keyEquivalent: "")
        opacityMenuItem.submenu = opacitySubmenu
        menu.addItem(opacityMenuItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭此贴图 (双击/ESC)", action: #selector(menuClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        let closeAllItem = NSMenuItem(title: "关闭全部贴图", action: #selector(menuCloseAll), keyEquivalent: "")
        closeAllItem.target = self
        menu.addItem(closeAllItem)

        return menu
    }

    @objc private func menuCopy() {
        ImageExportHelper.copyToPasteboard(image)
        contentView.showHUD("已复制图片")
    }

    @objc private func menuCopySourceText() {
        guard let text = sourceText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        contentView.showHUD("已复制原文")
    }

    @objc private func menuSave() {
        ImageExportHelper.saveImageWithPanel(image, window: panel)
    }

    @objc private func menuOCR() {
        onOCR?(image)
    }

    @objc private func menuTranslate() {
        onTranslate?(image)
    }

    @objc private func menuResetZoom() {
        applyScale(1.0)
    }

    @objc private func menuSetOpacity(_ sender: NSMenuItem) {
        applyOpacity(CGFloat(sender.tag) / 100.0)
    }

    @objc private func menuClose() {
        closeSelf()
    }

    @objc private func menuCloseAll() {
        onCloseAll?()
    }
}

@MainActor
private final class PinContentView: NSView {
    override var acceptsFirstResponder: Bool { true }

    private let imageView: NSImageView
    private let hudLabel: NSTextField
    private var hudHideWorkItem: DispatchWorkItem?
    private var mouseDownEvent: NSEvent?
    private var hasStartedDrag = false

    var onScrollZoom: ((CGFloat) -> Void)?
    var onScrollOpacity: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onKeyEscape: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    init(frame: CGRect, image: NSImage) {
        self.imageView = NSImageView(frame: CGRect(origin: .zero, size: frame.size))
        self.hudLabel = NSTextField(labelWithString: "")
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor

        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)

        hudLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        hudLabel.textColor = .white
        hudLabel.alignment = .center
        hudLabel.drawsBackground = true
        hudLabel.backgroundColor = NSColor.black.withAlphaComponent(0.75)
        hudLabel.wantsLayer = true
        hudLabel.layer?.cornerRadius = 6
        hudLabel.layer?.masksToBounds = true
        hudLabel.isHidden = true
        addSubview(hudLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showHUD(_ text: String) {
        hudLabel.stringValue = "  \(text)  "
        hudLabel.sizeToFit()
        let w = hudLabel.frame.width + 8
        let h = hudLabel.frame.height + 6
        hudLabel.frame = CGRect(
            x: (bounds.width - w) / 2,
            y: (bounds.height - h) / 2,
            width: w,
            height: h
        )
        hudLabel.isHidden = false
        hudLabel.alphaValue = 1.0

        hudHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                self?.hudLabel.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    self?.hudLabel.isHidden = true
                }
            }
        }
        hudHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            mouseDownEvent = nil
            hasStartedDrag = false
            onDoubleClick?()
            return
        }
        mouseDownEvent = event
        hasStartedDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        if !hasStartedDrag, let startEvent = mouseDownEvent {
            hasStartedDrag = true
            mouseDownEvent = nil
            window?.performDrag(with: startEvent)
        }
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
        hasStartedDrag = false
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = menuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.1 else { return }
        if event.modifierFlags.contains(.shift) {
            onScrollOpacity?(delta)
        } else {
            onScrollZoom?(delta)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onKeyEscape?()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                onCopy?()
                return
            case "s":
                onSave?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}
