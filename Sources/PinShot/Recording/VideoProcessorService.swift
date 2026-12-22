import AVFoundation
import AppKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum VideoProcessError: LocalizedError {
    case invalidVideo
    case exportSetupFailed(String)
    case exportFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidVideo:
            return "无法读取视频轨道，请检查视频文件是否有效。"
        case .exportSetupFailed(let msg):
            return "导出初始化失败：\(msg)"
        case .exportFailed(let msg):
            return "视频渲染导出失败：\(msg)"
        case .cancelled:
            return "已取消导出。"
        }
    }
}

final class VideoProcessorService {
    static let shared = VideoProcessorService()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private init() {}

    func loadMetadata(url: URL) async throws -> VideoMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        var size = CGSize(width: 1280, height: 720)
        if let vTrack = videoTracks.first {
            let natural = try await vTrack.load(.naturalSize)
            let transform = try await vTrack.load(.preferredTransform)
            let transformed = natural.applying(transform)
            size = CGSize(width: abs(transformed.width), height: abs(transformed.height))
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        return VideoMetadata(
            url: url,
            duration: max(0, duration.isFinite ? duration : 0),
            naturalSize: size,
            hasAudio: !audioTracks.isEmpty,
            fileSizeBytes: fileSize
        )
    }

    func extractSampleFrames(
        url: URL,
        times: [Double],
        maxDimension: CGFloat = 1280
    ) async -> [(time: Double, cgImage: CGImage)] {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)

        var results: [(Double, CGImage)] = []
        for t in times {
            if Task.isCancelled { break }
            let cmTime = CMTime(seconds: max(0, t), preferredTimescale: 600)
            if let cg = try? await generator.image(at: cmTime).image {
                results.append((t, cg))
            }
        }
        return results
    }

    func exportVideo(
        sourceURL: URL,
        plan: VideoEditPlan,
        outputURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        switch plan.outputFormat {
        case .mp4:
            return try await exportMP4(sourceURL: sourceURL, plan: plan, outputURL: outputURL, onProgress: onProgress)
        case .gif:
            return try await exportGIF(sourceURL: sourceURL, plan: plan, outputURL: outputURL, onProgress: onProgress)
        }
    }

    // MARK: - MP4 Export

    private func exportMP4(
        sourceURL: URL,
        plan: VideoEditPlan,
        outputURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let totalDuration = try await asset.load(.duration).seconds
        guard totalDuration.isFinite, totalDuration > 0.05 else {
            throw VideoProcessError.invalidVideo
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let sourceVideoTrack = videoTracks.first else {
            throw VideoProcessError.invalidVideo
        }
        let sourceAudioTracks = try await asset.loadTracks(withMediaType: .audio)

        let trimStart = min(max(0, plan.trimStart ?? 0), max(0, totalDuration - 0.1))
        let trimEnd = min(max(trimStart + 0.1, plan.trimEnd ?? totalDuration), totalDuration)
        guard trimEnd - trimStart >= 0.05 else {
            throw VideoProcessError.exportSetupFailed("裁剪区间过短，请调整起止时间。")
        }
        let speed = min(max(0.5, plan.speed), 3.0)

        let sourceRange = CMTimeRange(
            start: CMTime(seconds: trimStart, preferredTimescale: 600),
            duration: CMTime(seconds: trimEnd - trimStart, preferredTimescale: 600)
        )

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VideoProcessError.exportSetupFailed("无法创建视频组合轨道")
        }
        try compVideo.insertTimeRange(sourceRange, of: sourceVideoTrack, at: .zero)
        let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
        compVideo.preferredTransform = preferredTransform

        if !plan.muteAudio {
            for audioTrack in sourceAudioTracks {
                if let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    try? compAudio.insertTimeRange(sourceRange, of: audioTrack, at: .zero)
                }
            }
        }

        if abs(speed - 1.0) > 0.01 {
            let currentDuration = CMTime(seconds: trimEnd - trimStart, preferredTimescale: 600)
            let scaledDuration = CMTime(seconds: (trimEnd - trimStart) / speed, preferredTimescale: 600)
            composition.scaleTimeRange(CMTimeRange(start: .zero, duration: currentDuration), toDuration: scaledDuration)
        }

        let naturalSize = try await sourceVideoTrack.load(.naturalSize)
        let transformedSize = naturalSize.applying(preferredTransform)
        var renderSize = CGSize(width: abs(transformedSize.width), height: abs(transformedSize.height))
        if let maxW = plan.maxWidth, maxW >= 160, Int(renderSize.width) > maxW {
            let scale = CGFloat(maxW) / renderSize.width
            renderSize = CGSize(width: CGFloat(maxW), height: renderSize.height * scale)
        }
        renderSize = CGSize(
            width: CGFloat(max(16, (Int(round(renderSize.width)) / 2) * 2)),
            height: CGFloat(max(16, (Int(round(renderSize.height)) / 2) * 2))
        )

        let needsVisualFilter = (plan.watermark != nil && !(plan.watermark?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            || !plan.blurRegions.isEmpty
            || plan.maxWidth != nil

        let watermarkOverlay: CIImage?
        if let wm = plan.watermark, !wm.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            watermarkOverlay = Self.makeWatermarkCIImage(spec: wm, canvasSize: renderSize)
        } else {
            watermarkOverlay = nil
        }

        let blurRegions = plan.blurRegions
        let capturedRenderSize = renderSize
        let capturedTrimStart = trimStart
        let capturedSpeed = speed

        let videoComposition: AVMutableVideoComposition?
        if needsVisualFilter {
            let vc = AVMutableVideoComposition(asset: composition) { request in
                let compSec = request.compositionTime.seconds
                let originalSec = capturedTrimStart + compSec * capturedSpeed
                var image = request.sourceImage.clampedToExtent()
                let srcExtent = request.sourceImage.extent

                // Scale if requested
                if abs(srcExtent.width - capturedRenderSize.width) > 1.5 || abs(srcExtent.height - capturedRenderSize.height) > 1.5 {
                    let sx = capturedRenderSize.width / max(1, srcExtent.width)
                    let sy = capturedRenderSize.height / max(1, srcExtent.height)
                    image = request.sourceImage
                        .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
                        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                } else if srcExtent.origin != .zero {
                    image = request.sourceImage
                        .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
                } else {
                    image = request.sourceImage
                }

                let targetBounds = CGRect(origin: .zero, size: capturedRenderSize)
                image = Self.applyBlursAndWatermark(
                    to: image,
                    bounds: targetBounds,
                    sourceTime: originalSec,
                    blurRegions: blurRegions,
                    watermark: watermarkOverlay
                )

                request.finish(with: image.cropped(to: targetBounds), context: nil)
            }
            vc.renderSize = capturedRenderSize
            vc.frameDuration = CMTime(value: 1, timescale: 30)
            videoComposition = vc
        } else {
            videoComposition = nil
        }

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw VideoProcessError.exportSetupFailed("无法创建 AVAssetExportSession")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        if let videoComposition {
            exporter.videoComposition = videoComposition
        }

        let progressTask = Task {
            while !Task.isCancelled {
                let p = Double(exporter.progress)
                await onProgress(min(0.99, max(0, p)))
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }
        defer { progressTask.cancel() }

        await withTaskCancellationHandler {
            await exporter.export()
        } onCancel: {
            exporter.cancelExport()
        }

        switch exporter.status {
        case .completed:
            await onProgress(1.0)
            return outputURL
        case .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            throw VideoProcessError.cancelled
        default:
            try? FileManager.default.removeItem(at: outputURL)
            throw VideoProcessError.exportFailed(exporter.error?.localizedDescription ?? "未知导出错误")
        }
    }

    // MARK: - GIF Export

    private func exportGIF(
        sourceURL: URL,
        plan: VideoEditPlan,
        outputURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let totalDuration = try await asset.load(.duration).seconds
        guard totalDuration.isFinite, totalDuration > 0.05 else {
            throw VideoProcessError.invalidVideo
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let vTrack = videoTracks.first else {
            throw VideoProcessError.invalidVideo
        }
        let natSize = try await vTrack.load(.naturalSize)
        let prefTrans = try await vTrack.load(.preferredTransform)
        let rawSize = natSize.applying(prefTrans)
        let srcW = max(1, abs(rawSize.width))
        let srcH = max(1, abs(rawSize.height))

        let targetMaxW = CGFloat(min(1280, max(240, plan.maxWidth ?? 720)))
        let scale = srcW > targetMaxW ? (targetMaxW / srcW) : 1.0
        let gifSize = CGSize(
            width: max(32, round(srcW * scale)),
            height: max(32, round(srcH * scale))
        )

        let trimStart = min(max(0, plan.trimStart ?? 0), max(0, totalDuration - 0.1))
        let trimEnd = min(max(trimStart + 0.1, plan.trimEnd ?? totalDuration), totalDuration)
        guard trimEnd - trimStart >= 0.05 else {
            throw VideoProcessError.exportSetupFailed("裁剪区间过短，请调整起止时间。")
        }
        let speed = min(max(0.5, plan.speed), 3.0)
        let fps = Double(min(20, max(5, plan.gifFPS)))

        let effectiveOutDuration = (trimEnd - trimStart) / speed
        // Cap GIF frame count to avoid huge memory/file sizes (up to 240 frames)
        let rawCount = max(2, Int(ceil(effectiveOutDuration * fps)))
        let frameCount = min(240, rawCount)
        let frameDelay = effectiveOutDuration / Double(frameCount)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)
        generator.maximumSize = gifSize

        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw VideoProcessError.exportSetupFailed("无法创建 GIF 文件目标")
        }

        let gifProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, gifProps as CFDictionary)

        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ]

        var watermarkOverlay: CIImage?
        var cachedCanvasSize: CGSize = .zero
        var writtenFrames = 0

        for i in 0..<frameCount {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: outputURL)
                throw VideoProcessError.cancelled
            }
            let progressRatio = Double(i) / Double(max(1, frameCount - 1))
            let sourceSec = trimStart + (trimEnd - trimStart) * progressRatio
            let cmTime = CMTime(seconds: sourceSec, preferredTimescale: 600)

            guard let cgFrame = try? await generator.image(at: cmTime).image else {
                continue
            }

            let finalCG: CGImage
            let hasWatermark = plan.watermark != nil && !(plan.watermark?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if hasWatermark || !plan.blurRegions.isEmpty {
                let ciFrame = CIImage(cgImage: cgFrame)
                let frameBounds = ciFrame.extent
                if hasWatermark, let wm = plan.watermark, cachedCanvasSize != frameBounds.size {
                    watermarkOverlay = Self.makeWatermarkCIImage(spec: wm, canvasSize: frameBounds.size)
                    cachedCanvasSize = frameBounds.size
                }
                let processed = Self.applyBlursAndWatermark(
                    to: ciFrame,
                    bounds: frameBounds,
                    sourceTime: sourceSec,
                    blurRegions: plan.blurRegions,
                    watermark: watermarkOverlay
                )
                finalCG = ciContext.createCGImage(processed.cropped(to: frameBounds), from: frameBounds) ?? cgFrame
            } else {
                finalCG = cgFrame
            }

            CGImageDestinationAddImage(destination, finalCG, frameProps as CFDictionary)
            writtenFrames += 1
            await onProgress(Double(i + 1) / Double(frameCount))
        }

        guard writtenFrames > 0, CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: outputURL)
            throw VideoProcessError.exportFailed("GIF 写入失败")
        }
        await onProgress(1.0)
        return outputURL
    }

    // MARK: - CoreImage Filters (Mosaic Blur + Watermark)

    static func applyBlursAndWatermark(
        to inputImage: CIImage,
        bounds: CGRect,
        sourceTime: Double,
        blurRegions: [VideoBlurRegion],
        watermark: CIImage?
    ) -> CIImage {
        var result = inputImage

        for region in blurRegions where region.isActive(at: sourceTime) {
            let norm = region.clampedNormalizedRect
            // Convert top-left normalized coords -> CoreImage bottom-left pixel rect
            let pixelX = bounds.minX + norm.minX * bounds.width
            let pixelW = norm.width * bounds.width
            let pixelH = norm.height * bounds.height
            let pixelY = bounds.maxY - (norm.minY + norm.height) * bounds.height
            let blurRect = CGRect(x: pixelX, y: pixelY, width: pixelW, height: pixelH).intersection(bounds)
            guard !blurRect.isNull, blurRect.width >= 2, blurRect.height >= 2 else { continue }

            let blockScale = max(8.0, region.intensity * (bounds.width / 1280.0))
            let cropped = result.cropped(to: blurRect).clampedToExtent()
            if let filter = CIFilter(name: "CIPixellate") {
                filter.setValue(cropped, forKey: kCIInputImageKey)
                filter.setValue(blockScale, forKey: kCIInputScaleKey)
                filter.setValue(CIVector(x: blurRect.midX, y: blurRect.midY), forKey: kCIInputCenterKey)
                if let pixellated = filter.outputImage?.cropped(to: blurRect) {
                    result = pixellated.composited(over: result)
                }
            }
        }

        if let watermark {
            result = watermark.composited(over: result)
        }

        return result
    }

    static func makeWatermarkCIImage(spec: WatermarkSpec, canvasSize: CGSize) -> CIImage? {
        let text = spec.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canvasSize.width >= 16, canvasSize.height >= 16 else { return nil }

        let w = Int(round(canvasSize.width))
        let h = Int(round(canvasSize.height))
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

        // Flip to top-left coordinates for clean text positioning
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        let scaleRatio = max(0.7, canvasSize.width / 1280.0)
        let fontSize = CGFloat(min(96, max(14, spec.fontSize))) * scaleRatio
        let opacity = CGFloat(min(1.0, max(0.08, spec.opacity)))
        let baseColor = parseColor(hex: spec.colorHex) ?? .white
        let textColor = baseColor.withAlphaComponent(opacity)

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(min(0.65, opacity * 0.7))
        shadow.shadowBlurRadius = 4 * scaleRatio
        shadow.shadowOffset = NSSize(width: 0, height: -1.5 * scaleRatio)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: textColor,
            .shadow: shadow
        ]
        let nsText = text as NSString
        let textSize = nsText.size(withAttributes: attrs)
        let margin = max(18, 28 * scaleRatio)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

        switch spec.position {
        case .topLeft:
            nsText.draw(at: CGPoint(x: margin, y: margin), withAttributes: attrs)
        case .topRight:
            nsText.draw(at: CGPoint(x: canvasSize.width - textSize.width - margin, y: margin), withAttributes: attrs)
        case .bottomLeft:
            nsText.draw(at: CGPoint(x: margin, y: canvasSize.height - textSize.height - margin), withAttributes: attrs)
        case .bottomRight:
            nsText.draw(at: CGPoint(x: canvasSize.width - textSize.width - margin, y: canvasSize.height - textSize.height - margin), withAttributes: attrs)
        case .center:
            nsText.draw(
                at: CGPoint(x: (canvasSize.width - textSize.width) / 2, y: (canvasSize.height - textSize.height) / 2),
                withAttributes: attrs
            )
        case .tiled:
            let stepX = max(textSize.width + 140 * scaleRatio, 240 * scaleRatio)
            let stepY = max(textSize.height + 120 * scaleRatio, 180 * scaleRatio)
            let diag = hypot(canvasSize.width, canvasSize.height)
            ctx.saveGState()
            ctx.translateBy(x: canvasSize.width / 2, y: canvasSize.height / 2)
            ctx.rotate(by: -CGFloat.pi / 7.5)
            var y = -diag
            while y <= diag {
                var x = -diag
                while x <= diag {
                    nsText.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
                    x += stepX
                }
                y += stepY
            }
            ctx.restoreGState()
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    private static func parseColor(hex: String) -> NSColor? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        switch cleaned {
        case "white", "白", "白色": return .white
        case "black", "黑", "黑色": return .black
        case "red", "红", "红色": return .systemRed
        case "yellow", "黄", "黄色": return .systemYellow
        case "blue", "蓝", "蓝色": return .systemBlue
        case "green", "绿", "绿色": return .systemGreen
        case "orange", "橙", "橙色": return .systemOrange
        default: break
        }
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return nil }
        return NSColor(
            srgbRed: CGFloat((val >> 16) & 0xFF) / 255.0,
            green: CGFloat((val >> 8) & 0xFF) / 255.0,
            blue: CGFloat(val & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}
