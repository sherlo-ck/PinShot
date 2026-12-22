import AppKit
import Combine
import Foundation
import SwiftUI

enum CaptureResultAction {
    case copy(NSImage)
    case save(NSImage)
    case pin(NSImage, screenRect: CGRect)
    case ocr(NSImage)
    case translate(NSImage)
    case cancelled
}

@MainActor
final class CaptureOverlayController {
    private var window: OverlayWindow?
    private var canvasView: OverlayCanvasView?
    private var capturedScreen: CapturedScreen?
    private var onComplete: ((CaptureResultAction) -> Void)?
    private var captureTask: Task<Void, Never>?

    var isCapturing: Bool { window != nil || captureTask != nil }

    func beginCapture(quickAction: CaptureQuickAction, onComplete: @escaping (CaptureResultAction) -> Void) {
        if isCapturing {
            cancel()
        }
        self.onComplete = onComplete

        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.captureTask = nil }
            do {
                let captured = try await ScreenCaptureService.shared.captureCurrentScreen()
                guard !Task.isCancelled else { return }
                self.presentOverlay(with: captured, quickAction: quickAction)
            } catch {
                guard !Task.isCancelled else { return }
                self.onComplete = nil
                self.showCaptureErrorAlert(error)
            }
        }
    }

    func cancelIfActive() {
        guard isCapturing else { return }
        cancel()
    }

    func cancel() {
        captureTask?.cancel()
        captureTask = nil
        closeOverlay()
        let completion = onComplete
        onComplete = nil
        completion?(.cancelled)
    }

    private func presentOverlay(with captured: CapturedScreen, quickAction: CaptureQuickAction) {
        self.capturedScreen = captured

        let screen = captured.screen
        let overlayWindow = OverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        overlayWindow.setFrame(screen.frame, display: true)
        overlayWindow.isReleasedWhenClosed = false
        overlayWindow.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 50)
        overlayWindow.isOpaque = true
        overlayWindow.hasShadow = false
        overlayWindow.hidesOnDeactivate = false
        overlayWindow.backgroundColor = .black
        overlayWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        overlayWindow.ignoresMouseEvents = false
        overlayWindow.acceptsMouseMovedEvents = true

        let canvas = OverlayCanvasView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            captured: captured,
            quickAction: quickAction
        )
        canvas.onAction = { [weak self] action in
            guard let self else { return }
            let completion = self.onComplete
            self.onComplete = nil
            self.closeOverlay()
            DispatchQueue.main.async {
                completion?(action)
            }
        }

        overlayWindow.contentView = canvas
        self.window = overlayWindow
        self.canvasView = canvas

        overlayWindow.orderFrontRegardless()
        overlayWindow.makeKey()
        overlayWindow.makeFirstResponder(canvas)
    }

    private func closeOverlay() {
        let oldWindow = window
        let oldCanvas = canvasView
        window = nil
        canvasView = nil
        capturedScreen = nil

        oldCanvas?.onAction = nil
        oldWindow?.orderOut(nil)

        // Defer tearing down the window and its NSHostingView until the current AppKit event finishes
        DispatchQueue.main.async {
            oldCanvas?.cleanup()
            oldWindow?.contentView = nil
            oldWindow?.close()
        }
    }

    private func showCaptureErrorAlert(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "无法开始截图"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        if case CaptureError.permissionDenied = error {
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

private final class OverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private enum ResizeHandle: CaseIterable {
    case topLeft, top, topRight
    case left, right
    case bottomLeft, bottom, bottomRight
}

@MainActor
private final class OverlayCanvasView: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    let captured: CapturedScreen
    let baseNSImage: NSImage
    let quickAction: CaptureQuickAction
    var onAction: ((CaptureResultAction) -> Void)?

    private let toolbarState = CaptureToolbarState()
    private var toolbarHostView: NSHostingView<CaptureToolbarView>!
    private var cancellables: Set<AnyCancellable> = []

    private var selectionRect: CGRect?
    private var annotations: [AnnotationItem] = []
    private var activeDraftAnnotation: AnnotationItem?

    private var mouseLocationInView: CGPoint = .zero
    private var dragMode: DragMode = .none
    private var dragStartPoint: CGPoint = .zero
    private var originalSelectionRect: CGRect = .zero

    private var activeTextField: NSTextField?
    private var activeTextOrigin: CGPoint = .zero

    private enum DragMode {
        case none
        case creatingSelection
        case movingSelection
        case resizingSelection(ResizeHandle)
        case drawingAnnotation
    }

    init(frame: CGRect, captured: CapturedScreen, quickAction: CaptureQuickAction) {
        self.captured = captured
        self.baseNSImage = NSImage(cgImage: captured.cgImage, size: frame.size)
        self.quickAction = quickAction
        super.init(frame: frame)

        setupToolbar()
        setupTrackingArea()
        observeToolbarChanges()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func cleanup() {
        activeTextField?.removeFromSuperview()
        activeTextField = nil
        cancellables.removeAll()
    }

    private func setupTrackingArea() {
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    private func setupToolbar() {
        toolbarState.onUndo = { [weak self] in self?.undoAnnotation() }
        toolbarState.onClearAnnotations = { [weak self] in
            self?.annotations.removeAll()
            self?.toolbarState.canUndo = false
            self?.needsDisplay = true
        }
        toolbarState.onOCR = { [weak self] in self?.finishWithAction(.ocr) }
        toolbarState.onTranslate = { [weak self] in self?.finishWithAction(.translate) }
        toolbarState.onPin = { [weak self] in self?.finishWithAction(.pin) }
        toolbarState.onSave = { [weak self] in self?.finishWithAction(.save) }
        toolbarState.onCopy = { [weak self] in self?.finishWithAction(.copy) }
        toolbarState.onCancel = { [weak self] in self?.onAction?(.cancelled) }

        let host = NSHostingView(rootView: CaptureToolbarView(state: toolbarState))
        host.isHidden = true
        addSubview(host)
        self.toolbarHostView = host
    }

    private func observeToolbarChanges() {
        toolbarState.$selectedTool
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.commitActiveTextIfNeeded()
                self?.layoutToolbar()
                self?.needsDisplay = true
            }
            .store(in: &cancellables)

        toolbarState.$selectedColor
            .receive(on: RunLoop.main)
            .sink { [weak self] color in
                self?.activeTextField?.textColor = color.nsColor
            }
            .store(in: &cancellables)

        toolbarState.$strokeWidth
            .receive(on: RunLoop.main)
            .sink { [weak self] width in
                self?.activeTextField?.font = NSFont.systemFont(ofSize: width.fontSize, weight: .semibold)
                self?.resizeActiveTextField()
            }
            .store(in: &cancellables)
    }

    private enum FinishKind {
        case copy, save, pin, ocr, translate
    }

    private func finishWithAction(_ kind: FinishKind) {
        commitActiveTextIfNeeded()
        guard let rect = selectionRect?.standardized, rect.width >= 2, rect.height >= 2 else {
            onAction?(.cancelled)
            return
        }
        guard let finalImage = AnnotationRenderer.renderCroppedImage(
            baseImage: captured.cgImage,
            selectionRect: rect,
            scale: captured.scale,
            annotations: annotations
        ) else {
            onAction?(.cancelled)
            return
        }

        switch kind {
        case .copy:
            onAction?(.copy(finalImage))
        case .save:
            onAction?(.save(finalImage))
        case .pin:
            let screenFrame = captured.screen.frame
            let globalRect = CGRect(
                x: screenFrame.minX + rect.minX,
                y: screenFrame.maxY - rect.maxY,
                width: rect.width,
                height: rect.height
            )
            onAction?(.pin(finalImage, screenRect: globalRect))
        case .ocr:
            onAction?(.ocr(finalImage))
        case .translate:
            onAction?(.translate(finalImage))
        }
    }

    private func undoAnnotation() {
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        toolbarState.canUndo = !annotations.isEmpty
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // 1. Base screenshot
        baseNSImage.draw(in: bounds)

        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 2. Dim overlay outside selection
        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        if let rect = selectionRect?.standardized, rect.width > 1, rect.height > 1 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(rect)
            context.addPath(path)
            context.fillPath(using: .evenOdd)
        } else {
            context.fill(bounds)
        }
        context.restoreGState()

        // 3. Draw annotations clipped inside selection
        if let rect = selectionRect?.standardized, rect.width > 1, rect.height > 1 {
            context.saveGState()
            context.clip(to: rect)
            var itemsToDraw = annotations
            if let draft = activeDraftAnnotation {
                itemsToDraw.append(draft)
            }
            AnnotationRenderer.draw(
                annotations: itemsToDraw,
                in: context,
                baseImage: captured.cgImage,
                imageCoordinateScale: captured.scale,
                offset: .zero
            )
            context.restoreGState()

            // 4. Selection border & handles
            drawSelectionFrame(rect, in: context)
            drawDimensionBadge(for: rect)
        } else {
            drawCrosshairHint(in: context)
        }
    }

    private func drawSelectionFrame(_ rect: CGRect, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(NSColor.systemBlue.cgColor)
        context.setLineWidth(1.5)
        context.stroke(rect)

        if toolbarState.selectedTool == .select {
            let handleSize: CGFloat = 7
            for handle in ResizeHandle.allCases {
                let center = point(for: handle, in: rect)
                let handleRect = CGRect(
                    x: center.x - handleSize / 2,
                    y: center.y - handleSize / 2,
                    width: handleSize,
                    height: handleSize
                )
                context.setFillColor(NSColor.white.cgColor)
                context.fillEllipse(in: handleRect)
                context.setStrokeColor(NSColor.systemBlue.cgColor)
                context.setLineWidth(1.2)
                context.strokeEllipse(in: handleRect)
            }
        }
        context.restoreGState()
    }

    private func drawDimensionBadge(for rect: CGRect) {
        let pxW = Int(round(rect.width * captured.scale))
        let pxH = Int(round(rect.height * captured.scale))
        let modeTag: String
        switch quickAction {
        case .standard: modeTag = ""
        case .ocr: modeTag = " · OCR"
        case .translate: modeTag = " · 翻译"
        case .pin: modeTag = " · 贴图"
        }
        let text = "\(pxW) × \(pxH)\(modeTag)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let badgeW = textSize.width + padX * 2
        let badgeH = textSize.height + padY * 2

        var badgeY = rect.minY - badgeH - 6
        if badgeY < 6 {
            badgeY = rect.minY + 6
        }
        let badgeX = min(max(6, rect.minX), bounds.width - badgeW - 6)
        let badgeRect = CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)

        let bgPath = NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5)
        NSColor.black.withAlphaComponent(0.72).setFill()
        bgPath.fill()

        (text as NSString).draw(at: CGPoint(x: badgeX + padX, y: badgeY + padY), withAttributes: attrs)
    }

    private func drawCrosshairHint(in context: CGContext) {
        guard bounds.contains(mouseLocationInView) else { return }
        context.saveGState()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [4, 4])

        context.move(to: CGPoint(x: 0, y: mouseLocationInView.y))
        context.addLine(to: CGPoint(x: bounds.width, y: mouseLocationInView.y))
        context.move(to: CGPoint(x: mouseLocationInView.x, y: 0))
        context.addLine(to: CGPoint(x: mouseLocationInView.x, y: bounds.height))
        context.strokePath()
        context.restoreGState()

        let tip: String
        switch quickAction {
        case .standard: tip = "拖拽框选区域 · ESC 退出"
        case .ocr: tip = "拖拽框选区域 · 松开自动 OCR"
        case .translate: tip = "拖拽框选区域 · 松开自动翻译"
        case .pin: tip = "拖拽框选区域 · 松开自动贴图"
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (tip as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 10
        let padY: CGFloat = 5
        var boxX = mouseLocationInView.x + 14
        var boxY = mouseLocationInView.y + 14
        if boxX + size.width + padX * 2 > bounds.width - 8 {
            boxX = mouseLocationInView.x - size.width - padX * 2 - 14
        }
        if boxY + size.height + padY * 2 > bounds.height - 8 {
            boxY = mouseLocationInView.y - size.height - padY * 2 - 14
        }
        let boxRect = CGRect(x: boxX, y: boxY, width: size.width + padX * 2, height: size.height + padY * 2)
        let bg = NSBezierPath(roundedRect: boxRect, xRadius: 6, yRadius: 6)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        (tip as NSString).draw(at: CGPoint(x: boxX + padX, y: boxY + padY), withAttributes: attrs)
    }

    // MARK: - Toolbar Positioning

    private func layoutToolbar() {
        guard quickAction == .standard, let rect = selectionRect?.standardized, rect.width > 10, rect.height > 10 else {
            toolbarHostView.isHidden = true
            return
        }

        toolbarHostView.isHidden = false
        toolbarHostView.layoutSubtreeIfNeeded()
        let size = toolbarHostView.fittingSize
        let margin: CGFloat = 8

        var x = rect.maxX - size.width
        if x < margin {
            x = rect.minX
        }
        x = min(max(margin, x), bounds.width - size.width - margin)

        var y = rect.maxY + margin
        if y + size.height > bounds.height - margin {
            let aboveY = rect.minY - size.height - margin
            if aboveY >= margin {
                y = aboveY
            } else {
                y = rect.maxY - size.height - margin
            }
        }

        toolbarHostView.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    // MARK: - Handles Hit Testing

    private func point(for handle: ResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    private func hitTestHandle(at pt: CGPoint, in rect: CGRect) -> ResizeHandle? {
        let tolerance: CGFloat = 10
        for handle in ResizeHandle.allCases {
            let center = point(for: handle, in: rect)
            if hypot(pt.x - center.x, pt.y - center.y) <= tolerance {
                return handle
            }
        }
        return nil
    }

    // MARK: - Text Annotation Editing

    private func startTextInput(at point: CGPoint) {
        commitActiveTextIfNeeded()

        let field = NSTextField(frame: CGRect(x: point.x, y: point.y, width: 160, height: 30))
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: toolbarState.strokeWidth.fontSize, weight: .semibold)
        field.textColor = toolbarState.selectedColor.nsColor
        field.placeholderString = "输入文字..."
        field.delegate = self
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        field.layer?.borderWidth = 1
        field.layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor

        addSubview(field)
        activeTextField = field
        activeTextOrigin = point
        resizeActiveTextField()
        // Activate app briefly while typing text annotation so macOS Chinese IME candidates display properly
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKey()
        window?.makeFirstResponder(field)
    }

    private func resizeActiveTextField() {
        guard let field = activeTextField else { return }
        let font = field.font ?? NSFont.systemFont(ofSize: 20, weight: .semibold)
        let text = field.stringValue.isEmpty ? "输入文字..." : field.stringValue
        let size = (text as NSString).size(withAttributes: [.font: font])
        let maxW = max(80, (selectionRect?.maxX ?? bounds.width) - activeTextOrigin.x - 4)
        let width = min(max(size.width + 24, 110), maxW)
        let height = max(size.height + 8, font.pointSize + 10)
        field.frame = CGRect(x: activeTextOrigin.x, y: activeTextOrigin.y, width: width, height: height)
    }

    private func commitActiveTextIfNeeded() {
        guard let field = activeTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .newlines)
        let fontSize = toolbarState.strokeWidth.fontSize
        let color = toolbarState.selectedColor.nsColor
        let origin = CGPoint(x: field.frame.minX + 2, y: field.frame.minY + 3)

        field.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)

        if !text.trimmingCharacters(in: .whitespaces).isEmpty {
            let item = AnnotationItem(
                kind: .text(position: origin, content: text, fontSize: fontSize),
                color: color,
                lineWidth: toolbarState.strokeWidth.rawValue
            )
            annotations.append(item)
            toolbarState.canUndo = true
            needsDisplay = true
        }
    }

    private func cancelActiveText() {
        activeTextField?.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)
    }

    func controlTextDidChange(_ obj: Notification) {
        resizeActiveTextField()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitActiveTextIfNeeded()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelActiveText()
            return true
        }
        return false
    }

    // MARK: - Mouse Events

    override func mouseMoved(with event: NSEvent) {
        mouseLocationInView = convert(event.locationInWindow, from: nil)
        if selectionRect == nil {
            NSCursor.crosshair.set()
            needsDisplay = true
        } else if let rect = selectionRect?.standardized {
            if !toolbarHostView.isHidden && toolbarHostView.frame.contains(mouseLocationInView) {
                NSCursor.arrow.set()
            } else if toolbarState.selectedTool == .select {
                if hitTestHandle(at: mouseLocationInView, in: rect) != nil {
                    NSCursor.crosshair.set()
                } else if rect.contains(mouseLocationInView) {
                    NSCursor.openHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            } else if toolbarState.selectedTool == .text {
                NSCursor.iBeam.set()
            } else {
                NSCursor.crosshair.set()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocationInView = pt

        if !toolbarHostView.isHidden && toolbarHostView.frame.contains(pt) {
            return
        }

        if let field = activeTextField {
            if field.frame.contains(pt) {
                return
            } else {
                commitActiveTextIfNeeded()
                if toolbarState.selectedTool == .text, let rect = selectionRect, rect.contains(pt) {
                    startTextInput(at: pt)
                }
                return
            }
        }

        guard let rect = selectionRect?.standardized else {
            dragMode = .creatingSelection
            dragStartPoint = pt
            selectionRect = CGRect(origin: pt, size: .zero)
            toolbarHostView.isHidden = true
            needsDisplay = true
            return
        }

        if toolbarState.selectedTool == .select {
            if let handle = hitTestHandle(at: pt, in: rect) {
                dragMode = .resizingSelection(handle)
                dragStartPoint = pt
                originalSelectionRect = rect
                toolbarHostView.isHidden = true
            } else if rect.contains(pt) {
                dragMode = .movingSelection
                dragStartPoint = pt
                originalSelectionRect = rect
                toolbarHostView.isHidden = true
            } else {
                // Start a fresh selection if dragging outside
                annotations.removeAll()
                toolbarState.canUndo = false
                dragMode = .creatingSelection
                dragStartPoint = pt
                selectionRect = CGRect(origin: pt, size: .zero)
                toolbarHostView.isHidden = true
                needsDisplay = true
            }
            return
        }

        // Drawing annotation inside selection
        guard rect.contains(pt) else { return }

        if toolbarState.selectedTool == .text {
            startTextInput(at: pt)
            return
        }

        dragMode = .drawingAnnotation
        dragStartPoint = pt
        let color = toolbarState.selectedColor.nsColor
        let lineWidth = toolbarState.strokeWidth.rawValue

        switch toolbarState.selectedTool {
        case .rectangle:
            activeDraftAnnotation = AnnotationItem(kind: .rectangle(CGRect(origin: pt, size: .zero)), color: color, lineWidth: lineWidth)
        case .ellipse:
            activeDraftAnnotation = AnnotationItem(kind: .ellipse(CGRect(origin: pt, size: .zero)), color: color, lineWidth: lineWidth)
        case .arrow:
            activeDraftAnnotation = AnnotationItem(kind: .arrow(start: pt, end: pt), color: color, lineWidth: lineWidth)
        case .pen:
            activeDraftAnnotation = AnnotationItem(kind: .pen([pt]), color: color, lineWidth: lineWidth)
        case .mosaic:
            activeDraftAnnotation = AnnotationItem(
                kind: .mosaic(CGRect(origin: pt, size: .zero), blockSize: toolbarState.strokeWidth.mosaicBlockSize),
                color: color,
                lineWidth: lineWidth
            )
        case .select, .text:
            break
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampedToBounds(convert(event.locationInWindow, from: nil))
        mouseLocationInView = pt

        switch dragMode {
        case .none:
            break

        case .creatingSelection:
            selectionRect = CGRect(
                x: min(dragStartPoint.x, pt.x),
                y: min(dragStartPoint.y, pt.y),
                width: abs(pt.x - dragStartPoint.x),
                height: abs(pt.y - dragStartPoint.y)
            )
            needsDisplay = true

        case .movingSelection:
            let dx = pt.x - dragStartPoint.x
            let dy = pt.y - dragStartPoint.y
            var next = originalSelectionRect.offsetBy(dx: dx, dy: dy)
            next.origin.x = min(max(0, next.origin.x), bounds.width - next.width)
            next.origin.y = min(max(0, next.origin.y), bounds.height - next.height)
            selectionRect = next
            needsDisplay = true

        case .resizingSelection(let handle):
            var minX = originalSelectionRect.minX
            var maxX = originalSelectionRect.maxX
            var minY = originalSelectionRect.minY
            var maxY = originalSelectionRect.maxY

            switch handle {
            case .topLeft: minX = pt.x; minY = pt.y
            case .top: minY = pt.y
            case .topRight: maxX = pt.x; minY = pt.y
            case .left: minX = pt.x
            case .right: maxX = pt.x
            case .bottomLeft: minX = pt.x; maxY = pt.y
            case .bottom: maxY = pt.y
            case .bottomRight: maxX = pt.x; maxY = pt.y
            }

            selectionRect = CGRect(
                x: min(minX, maxX),
                y: min(minY, maxY),
                width: max(8, abs(maxX - minX)),
                height: max(8, abs(maxY - minY))
            )
            needsDisplay = true

        case .drawingAnnotation:
            guard var draft = activeDraftAnnotation else { return }
            switch draft.kind {
            case .rectangle:
                draft.kind = .rectangle(rectFrom(dragStartPoint, to: pt))
            case .ellipse:
                draft.kind = .ellipse(rectFrom(dragStartPoint, to: pt))
            case .arrow(let start, _):
                draft.kind = .arrow(start: start, end: pt)
            case .pen(var points):
                points.append(pt)
                draft.kind = .pen(points)
            case .mosaic(_, let blockSize):
                draft.kind = .mosaic(rectFrom(dragStartPoint, to: pt), blockSize: blockSize)
            case .text:
                break
            }
            activeDraftAnnotation = draft
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let mode = dragMode
        dragMode = .none

        switch mode {
        case .creatingSelection:
            if let rect = selectionRect?.standardized, rect.width >= 6, rect.height >= 6 {
                switch quickAction {
                case .standard:
                    layoutToolbar()
                case .ocr:
                    finishWithAction(.ocr)
                case .translate:
                    finishWithAction(.translate)
                case .pin:
                    finishWithAction(.pin)
                }
            } else {
                selectionRect = nil
                toolbarHostView.isHidden = true
            }
            needsDisplay = true

        case .movingSelection, .resizingSelection:
            layoutToolbar()
            needsDisplay = true

        case .drawingAnnotation:
            if let draft = activeDraftAnnotation {
                if isMeaningfulAnnotation(draft) {
                    annotations.append(draft)
                    toolbarState.canUndo = true
                }
                activeDraftAnnotation = nil
                needsDisplay = true
            }

        case .none:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if activeTextField != nil {
            cancelActiveText()
        } else {
            onAction?(.cancelled)
        }
    }

    // MARK: - Keyboard Events

    override func keyDown(with event: NSEvent) {
        // ESC
        if event.keyCode == 53 {
            if activeTextField != nil {
                cancelActiveText()
            } else {
                onAction?(.cancelled)
            }
            return
        }

        // Return / Enter
        if event.keyCode == 36 || event.keyCode == 76 {
            if activeTextField != nil {
                commitActiveTextIfNeeded()
                return
            }
            if selectionRect != nil {
                finishWithAction(.copy)
            }
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z":
                undoAnnotation()
                return
            case "c":
                if selectionRect != nil {
                    finishWithAction(.copy)
                }
                return
            case "s":
                if selectionRect != nil {
                    finishWithAction(.save)
                }
                return
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    private func clampedToBounds(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(0, pt.x), bounds.width),
            y: min(max(0, pt.y), bounds.height)
        )
    }

    private func rectFrom(_ a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func isMeaningfulAnnotation(_ item: AnnotationItem) -> Bool {
        switch item.kind {
        case .rectangle(let r), .ellipse(let r), .mosaic(let r, _):
            return r.width > 3 || r.height > 3
        case .arrow(let s, let e):
            return hypot(e.x - s.x, e.y - s.y) > 4
        case .pen(let pts):
            return pts.count >= 2
        case .text(_, let content, _):
            return !content.isEmpty
        }
    }
}
