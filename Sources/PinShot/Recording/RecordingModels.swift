import AppKit
import Foundation

struct RecordingConfig {
    let screen: NSScreen
    /// Selection rect in top-left point coordinates of `screen`, or `nil` for full screen.
    let cropRect: CGRect?
    let recordSystemAudio: Bool
    let recordMicrophone: Bool
    let fps: Int

    init(
        screen: NSScreen,
        cropRect: CGRect?,
        recordSystemAudio: Bool = true,
        recordMicrophone: Bool = true,
        fps: Int = 30
    ) {
        self.screen = screen
        self.cropRect = cropRect
        self.recordSystemAudio = recordSystemAudio
        self.recordMicrophone = recordMicrophone
        self.fps = fps
    }
}

enum VideoExportFormat: String, CaseIterable, Codable, Identifiable {
    case mp4
    case gif

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mp4: return "MP4 视频"
        case .gif: return "GIF 动图"
        }
    }

    var fileExtension: String { rawValue }
}

enum WatermarkPosition: String, CaseIterable, Codable, Identifiable {
    case topLeft = "top_left"
    case topRight = "top_right"
    case bottomLeft = "bottom_left"
    case bottomRight = "bottom_right"
    case center = "center"
    case tiled = "tiled"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .topLeft: return "左上角"
        case .topRight: return "右上角"
        case .bottomLeft: return "左下角"
        case .bottomRight: return "右下角"
        case .center: return "居中"
        case .tiled: return "全屏斜向平铺"
        }
    }
}

struct WatermarkSpec: Codable, Equatable {
    var text: String
    var position: WatermarkPosition = .bottomRight
    var opacity: Double = 0.75
    var fontSize: Double = 28
    var colorHex: String = "#FFFFFF"
}

struct VideoBlurRegion: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var label: String
    /// Normalized coordinates [0, 1], top-left origin
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    /// Time window in seconds; nil means start/end of video
    var startTime: Double?
    var endTime: Double?
    /// Pixelation block size in pixels
    var intensity: Double = 22

    var clampedNormalizedRect: CGRect {
        let cx = min(max(0, x), 0.99)
        let cy = min(max(0, y), 0.99)
        let cw = min(max(0.01, width), 1.0 - cx)
        let ch = min(max(0.01, height), 1.0 - cy)
        return CGRect(x: cx, y: cy, width: cw, height: ch)
    }

    func isActive(at seconds: Double) -> Bool {
        if let s = startTime, seconds < s { return false }
        if let e = endTime, seconds > e { return false }
        return true
    }

    var timeRangeDisplay: String {
        switch (startTime, endTime) {
        case (nil, nil):
            return "全程"
        case let (s?, nil):
            return String(format: "%.1fs - 结尾", s)
        case let (nil, e?):
            return String(format: "0.0s - %.1fs", e)
        case let (s?, e?):
            return String(format: "%.1fs - %.1fs", s, e)
        }
    }
}

struct VideoEditPlan: Codable, Equatable {
    var trimStart: Double?
    var trimEnd: Double?
    var speed: Double = 1.0
    var muteAudio: Bool = false
    var watermark: WatermarkSpec?
    var blurRegions: [VideoBlurRegion] = []
    var outputFormat: VideoExportFormat = .mp4
    var maxWidth: Int?
    var gifFPS: Int = 12
    var aiExplanation: String?

    var hasAnyVisualOrAudioEdits: Bool {
        trimStart != nil
            || trimEnd != nil
            || abs(speed - 1.0) > 0.01
            || muteAudio
            || (watermark != nil && !(watermark?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            || !blurRegions.isEmpty
            || maxWidth != nil
            || outputFormat == .gif
    }
}

struct VideoMetadata {
    let url: URL
    let duration: Double
    let naturalSize: CGSize
    let hasAudio: Bool
    let fileSizeBytes: Int64

    var formattedDuration: String {
        let total = max(0, Int(round(duration)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var formattedResolution: String {
        "\(Int(round(naturalSize.width))) × \(Int(round(naturalSize.height)))"
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }
}
