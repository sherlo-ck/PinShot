import AppKit
import Foundation

struct ClipboardPinPayload {
    let image: NSImage
    let sourceText: String?
}

enum ClipboardPinRenderer {
    private static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp", "icns"
    ]

    @MainActor
    static func extractPayload(from pasteboard: NSPasteboard = .general) -> ClipboardPinPayload? {
        // 1. Direct image data (PNG / TIFF / NSImage)
        if let pngData = pasteboard.data(forType: .png),
           let image = normalizedImage(from: pngData) {
            return ClipboardPinPayload(image: image, sourceText: nil)
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let image = normalizedImage(from: tiffData) {
            return ClipboardPinPayload(image: image, sourceText: nil)
        }

        // 2. Copied image file URL from Finder (⌘C on an image file)
        let maxFileBytes = 50 * 1024 * 1024 // 50 MB cap to prevent main-thread freeze / OOM
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                guard supportedImageExtensions.contains(url.pathExtension.lowercased()) else { continue }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize, size > 0, size <= maxFileBytes else {
                    continue
                }
                if let data = try? Data(contentsOf: url),
                   let image = normalizedImage(from: data) {
                    return ClipboardPinPayload(image: image, sourceText: nil)
                }
            }
        }

        // 3. Fallback NSImage pasteboard reader
        if let image = NSImage(pasteboard: pasteboard),
           image.size.width > 1, image.size.height > 1 {
            return ClipboardPinPayload(image: image, sourceText: nil)
        }

        // 4. Plain text / color hex -> render as crisp Retina card
        if let rawText = pasteboard.string(forType: .string) {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let hexColor = parseHexColor(trimmed),
                   let swatch = renderColorSwatch(hex: trimmed.uppercased(), color: hexColor) {
                    return ClipboardPinPayload(image: swatch, sourceText: trimmed)
                }
                if let card = renderTextCard(text: trimmed) {
                    return ClipboardPinPayload(image: card, sourceText: trimmed)
                }
            }
        }

        return nil
    }

    private static func normalizedImage(from data: Data) -> NSImage? {
        guard let rep = NSBitmapImageRep(data: data),
              let cgImage = rep.cgImage else {
            if let fallback = NSImage(data: data), fallback.size.width >= 1, fallback.size.height >= 1 {
                return fallback
            }
            return nil
        }
        guard cgImage.width >= 1, cgImage.height >= 1 else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        // Cap initial display size nicely for huge images while preserving full pixel resolution
        var displayW = CGFloat(cgImage.width) / scale
        var displayH = CGFloat(cgImage.height) / scale
        if displayW < 40 && displayH < 40 {
            displayW = CGFloat(cgImage.width)
            displayH = CGFloat(cgImage.height)
        }
        let maxDisplay: CGFloat = 900
        let longest = max(displayW, displayH)
        if longest > maxDisplay {
            let ratio = maxDisplay / longest
            displayW *= ratio
            displayH *= ratio
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: max(1, round(displayW)), height: max(1, round(displayH))))
    }

    private static func parseHexColor(_ text: String) -> NSColor? {
        guard text.hasPrefix("#") else { return nil }
        let hex = String(text.dropFirst())
        guard hex.count == 6 || hex.count == 8,
              let value = UInt64(hex, radix: 16) else {
            return nil
        }
        if hex.count == 6 {
            let r = CGFloat((value >> 16) & 0xFF) / 255.0
            let g = CGFloat((value >> 8) & 0xFF) / 255.0
            let b = CGFloat(value & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((value >> 24) & 0xFF) / 255.0
            let g = CGFloat((value >> 16) & 0xFF) / 255.0
            let b = CGFloat((value >> 8) & 0xFF) / 255.0
            let a = CGFloat(value & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    private static func renderColorSwatch(hex: String, color: NSColor) -> NSImage? {
        let size = NSSize(width: 220, height: 112)
        let scale: CGFloat = 2.0
        guard let ctx = makeRetinaContext(size: size, scale: scale) else { return nil }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let bounds = CGRect(origin: .zero, size: size)
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
        NSBezierPath(rect: bounds).fill()

        let swatchRect = CGRect(x: 12, y: 12, width: size.width - 24, height: 60)
        color.setFill()
        NSBezierPath(roundedRect: swatchRect, xRadius: 8, yRadius: 8).fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let border = NSBezierPath(roundedRect: swatchRect, xRadius: 8, yRadius: 8)
        border.lineWidth = 1
        border.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let textSize = (hex as NSString).size(withAttributes: attrs)
        let textPoint = CGPoint(x: (size.width - textSize.width) / 2, y: 82)
        (hex as NSString).draw(at: textPoint, withAttributes: attrs)

        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: size)
    }

    private static func renderTextCard(text: String) -> NSImage? {
        let maxChars = 4000
        let displayText: String
        if text.count > maxChars {
            displayText = String(text.prefix(maxChars)) + "\n…（内容较长已截断）"
        } else {
            displayText = text
        }

        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bgColor = isDark
            ? NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.16, alpha: 0.98)
            : NSColor(calibratedRed: 0.99, green: 0.99, blue: 0.98, alpha: 0.98)
        let fgColor = isDark
            ? NSColor(calibratedWhite: 0.94, alpha: 1.0)
            : NSColor(calibratedWhite: 0.12, alpha: 1.0)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        paragraph.lineBreakMode = .byWordWrapping

        let font = NSFont.systemFont(ofSize: 14, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor,
            .paragraphStyle: paragraph
        ]
        let attrStr = NSAttributedString(string: displayText, attributes: attrs)

        let paddingX: CGFloat = 18
        let paddingY: CGFloat = 16
        let minWidth: CGFloat = 140
        let maxContentWidth: CGFloat = 480
        let maxContentHeight: CGFloat = 680

        let measured = attrStr.boundingRect(
            with: NSSize(width: maxContentWidth, height: maxContentHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let contentW = min(maxContentWidth, max(minWidth - paddingX * 2, ceil(measured.width) + 4))
        let contentH = min(maxContentHeight, max(22, ceil(measured.height) + 4))
        let cardSize = NSSize(width: contentW + paddingX * 2, height: contentH + paddingY * 2)

        let scale: CGFloat = 2.0
        guard let ctx = makeRetinaContext(size: cardSize, scale: scale) else { return nil }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let bounds = CGRect(origin: .zero, size: cardSize)
        bgColor.setFill()
        NSBezierPath(rect: bounds).fill()

        let textRect = CGRect(x: paddingX, y: paddingY, width: contentW, height: contentH)
        attrStr.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])

        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: cardSize)
    }

    private static func makeRetinaContext(size: NSSize, scale: CGFloat) -> CGContext? {
        let w = max(1, Int(round(size.width * scale)))
        let h = max(1, Int(round(size.height * scale)))
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        return ctx
    }
}
