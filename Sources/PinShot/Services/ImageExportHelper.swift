import AppKit
import Foundation

enum ImageExportHelper {
    @MainActor
    static func copyToPasteboard(_ image: NSImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        if let pngData = pngData(from: image) {
            pasteboard.setData(pngData, forType: .png)
        }
    }

    @MainActor
    static func saveImageWithPanel(_ image: NSImage, window: NSWindow? = nil) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        panel.nameFieldStringValue = "PinShot_\(formatter.string(from: Date())).png"

        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            guard let data = pngData(from: image) else {
                let alert = NSAlert()
                alert.messageText = "保存图片失败"
                alert.informativeText = "无法将图片编码为 PNG 格式。"
                alert.alertStyle = .warning
                alert.runModal()
                return
            }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                let alert = NSAlert()
                alert.messageText = "保存图片失败"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            let response = panel.runModal()
            handler(response)
        }
    }

    static func pngData(from image: NSImage) -> Data? {
        guard let cgImage = cgImage(from: image) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    static func jpegBase64ForLLM(from image: NSImage, maxDimension: CGFloat = 2048, quality: CGFloat = 0.88) -> String? {
        guard let cgImage = cgImage(from: image) else { return nil }
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let longest = max(width, height)

        let targetCG: CGImage
        if longest > maxDimension {
            let ratio = maxDimension / longest
            let newW = max(1, Int(round(width * ratio)))
            let newH = max(1, Int(round(height * ratio)))
            if let ctx = CGContext(
                data: nil,
                width: newW,
                height: newH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: newW, height: newH))
                targetCG = ctx.makeImage() ?? cgImage
            } else {
                targetCG = cgImage
            }
        } else {
            targetCG = cgImage
        }

        let rep = NSBitmapImageRep(cgImage: targetCG)
        if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) {
            return "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
        }
        if let pngData = rep.representation(using: .png, properties: [:]) {
            return "data:image/png;base64,\(pngData.base64EncodedString())"
        }
        return nil
    }

    static func cgImage(from image: NSImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}
