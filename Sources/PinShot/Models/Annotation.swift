import AppKit
import Foundation

enum CaptureQuickAction {
    case standard
    case ocr
    case translate
    case pin
}

enum AnnotationTool: String, CaseIterable, Identifiable {
    case select
    case rectangle
    case ellipse
    case arrow
    case pen
    case mosaic
    case text

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .select: return "cursorarrow"
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .arrow: return "arrow.up.right"
        case .pen: return "scribble.variable"
        case .mosaic: return "checkerboard.rectangle"
        case .text: return "textformat"
        }
    }

    var tooltip: String {
        switch self {
        case .select: return "调整选区"
        case .rectangle: return "矩形框选"
        case .ellipse: return "椭圆圈选"
        case .arrow: return "箭头标注"
        case .pen: return "自由画笔"
        case .mosaic: return "马赛克打码"
        case .text: return "添加文字"
        }
    }
}

struct AnnotationColor: Identifiable, Equatable {
    let id: String
    let nsColor: NSColor

    static let palette: [AnnotationColor] = [
        AnnotationColor(id: "red", nsColor: NSColor(calibratedRed: 0.96, green: 0.26, blue: 0.21, alpha: 1)),
        AnnotationColor(id: "orange", nsColor: NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.0, alpha: 1)),
        AnnotationColor(id: "yellow", nsColor: NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.04, alpha: 1)),
        AnnotationColor(id: "green", nsColor: NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.35, alpha: 1)),
        AnnotationColor(id: "blue", nsColor: NSColor(calibratedRed: 0.04, green: 0.52, blue: 1.0, alpha: 1)),
        AnnotationColor(id: "white", nsColor: .white),
        AnnotationColor(id: "black", nsColor: NSColor(calibratedWhite: 0.1, alpha: 1))
    ]
}

enum AnnotationStrokeWidth: CGFloat, CaseIterable, Identifiable {
    case thin = 2.0
    case medium = 3.5
    case thick = 6.0

    var id: CGFloat { rawValue }

    var fontSize: CGFloat {
        switch self {
        case .thin: return 15
        case .medium: return 20
        case .thick: return 28
        }
    }

    var mosaicBlockSize: CGFloat {
        switch self {
        case .thin: return 8
        case .medium: return 12
        case .thick: return 18
        }
    }
}

struct AnnotationItem: Identifiable {
    let id = UUID()
    var kind: Kind
    var color: NSColor
    var lineWidth: CGFloat

    enum Kind {
        case rectangle(CGRect)
        case ellipse(CGRect)
        case arrow(start: CGPoint, end: CGPoint)
        case pen([CGPoint])
        case mosaic(CGRect, blockSize: CGFloat)
        case text(position: CGPoint, content: String, fontSize: CGFloat)
    }
}

struct AnnotationRenderer {
    static func draw(
        annotations: [AnnotationItem],
        in context: CGContext,
        baseImage: CGImage,
        imageCoordinateScale scale: CGFloat,
        offset: CGPoint
    ) {
        for item in annotations {
            context.saveGState()
            switch item.kind {
            case .rectangle(let rect):
                let shifted = rect.offsetBy(dx: -offset.x, dy: -offset.y)
                context.setStrokeColor(item.color.cgColor)
                context.setLineWidth(item.lineWidth)
                context.stroke(shifted)

            case .ellipse(let rect):
                let shifted = rect.offsetBy(dx: -offset.x, dy: -offset.y)
                context.setStrokeColor(item.color.cgColor)
                context.setLineWidth(item.lineWidth)
                context.strokeEllipse(in: shifted)

            case .arrow(let start, let end):
                let p1 = CGPoint(x: start.x - offset.x, y: start.y - offset.y)
                let p2 = CGPoint(x: end.x - offset.x, y: end.y - offset.y)
                drawArrow(from: p1, to: p2, color: item.color, lineWidth: item.lineWidth, in: context)

            case .pen(let points):
                guard points.count >= 2 else { break }
                context.setStrokeColor(item.color.cgColor)
                context.setLineWidth(item.lineWidth)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                let first = points[0]
                context.move(to: CGPoint(x: first.x - offset.x, y: first.y - offset.y))
                for pt in points.dropFirst() {
                    context.addLine(to: CGPoint(x: pt.x - offset.x, y: pt.y - offset.y))
                }
                context.strokePath()

            case .mosaic(let rect, let blockSize):
                let normalized = rect.standardized
                guard normalized.width > 2, normalized.height > 2 else { break }
                let pixelRect = CGRect(
                    x: normalized.minX * scale,
                    y: normalized.minY * scale,
                    width: normalized.width * scale,
                    height: normalized.height * scale
                ).integral
                let imageBounds = CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height)
                let clamped = pixelRect.intersection(imageBounds)
                if !clamped.isNull, clamped.width >= 1, clamped.height >= 1,
                   let cropped = baseImage.cropping(to: clamped),
                   let pixelated = pixelate(image: cropped, scale: max(4, blockSize * scale)) {
                    let drawRect = CGRect(
                        x: clamped.minX / scale - offset.x,
                        y: clamped.minY / scale - offset.y,
                        width: clamped.width / scale,
                        height: clamped.height / scale
                    )
                    // Draw flipped correctly in flipped coordinate system
                    context.saveGState()
                    context.translateBy(x: drawRect.minX, y: drawRect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(pixelated, in: CGRect(origin: .zero, size: drawRect.size))
                    context.restoreGState()
                }

            case .text(let position, let content, let fontSize):
                guard !content.isEmpty else { break }
                let point = CGPoint(x: position.x - offset.x, y: position.y - offset.y)
                let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
                shadow.shadowBlurRadius = 2.5
                shadow.shadowOffset = NSSize(width: 0, height: -1)

                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: item.color,
                    .shadow: shadow
                ]
                NSGraphicsContext.saveGraphicsState()
                let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
                NSGraphicsContext.current = nsContext
                (content as NSString).draw(at: point, withAttributes: attributes)
                NSGraphicsContext.restoreGraphicsState()
            }
            context.restoreGState()
        }
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, color: NSColor, lineWidth: CGFloat, in context: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 1 else { return }

        let angle = atan2(dy, dx)
        let headLength = max(12, lineWidth * 4.5)
        let headAngle: CGFloat = .pi / 6.5

        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * (headLength * 0.65),
            y: end.y - sin(angle) * (headLength * 0.65)
        )

        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)

        context.move(to: start)
        context.addLine(to: shaftEnd)
        context.strokePath()

        let left = CGPoint(
            x: end.x - headLength * cos(angle - headAngle),
            y: end.y - headLength * sin(angle - headAngle)
        )
        let right = CGPoint(
            x: end.x - headLength * cos(angle + headAngle),
            y: end.y - headLength * sin(angle + headAngle)
        )

        context.move(to: end)
        context.addLine(to: left)
        context.addLine(to: right)
        context.closePath()
        context.fillPath()
    }

    private static let ciContext = CIContext(options: nil)

    private static func pixelate(image: CGImage, scale: CGFloat) -> CGImage? {
        let ciImage = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CIPixellate") else { return nil }
        filter.setValue(ciImage, forKey: kCIInputImageKey)
        filter.setValue(scale, forKey: kCIInputScaleKey)
        filter.setValue(CIVector(x: ciImage.extent.midX, y: ciImage.extent.midY), forKey: kCIInputCenterKey)
        guard let output = filter.outputImage else { return nil }
        return ciContext.createCGImage(output.cropped(to: ciImage.extent), from: ciImage.extent)
    }

    static func renderCroppedImage(
        baseImage: CGImage,
        selectionRect: CGRect,
        scale: CGFloat,
        annotations: [AnnotationItem]
    ) -> NSImage? {
        let rect = selectionRect.standardized
        guard rect.width >= 2, rect.height >= 2 else { return nil }

        let pixelWidth = max(1, Int(round(rect.width * scale)))
        let pixelHeight = max(1, Int(round(rect.height * scale)))

        let pixelCrop = CGRect(
            x: rect.minX * scale,
            y: rect.minY * scale,
            width: CGFloat(pixelWidth),
            height: CGFloat(pixelHeight)
        ).integral
        let imageBounds = CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height)
        let clampedCrop = pixelCrop.intersection(imageBounds)
        guard !clampedCrop.isNull, clampedCrop.width >= 1, clampedCrop.height >= 1,
              let croppedCG = baseImage.cropping(to: clampedCrop) else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: Int(clampedCrop.width),
            height: Int(clampedCrop.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(cgImage: croppedCG, size: rect.size)
        }

        // Draw base cropped image (CGContext origin is bottom-left by default)
        context.draw(croppedCG, in: CGRect(x: 0, y: 0, width: clampedCrop.width, height: clampedCrop.height))

        // Flip to top-left point coordinate space so annotations render identically to the overlay view
        context.saveGState()
        context.translateBy(x: 0, y: clampedCrop.height)
        context.scaleBy(x: scale, y: -scale)
        draw(
            annotations: annotations,
            in: context,
            baseImage: baseImage,
            imageCoordinateScale: scale,
            offset: CGPoint(x: clampedCrop.minX / scale, y: clampedCrop.minY / scale)
        )
        context.restoreGState()

        guard let finalCG = context.makeImage() else {
            return NSImage(cgImage: croppedCG, size: rect.size)
        }

        return NSImage(
            cgImage: finalCG,
            size: NSSize(width: clampedCrop.width / scale, height: clampedCrop.height / scale)
        )
    }
}
