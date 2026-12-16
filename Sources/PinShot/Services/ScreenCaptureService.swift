import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case permissionDenied
    case noDisplayFound
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未授予「屏幕录制」权限。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中开启 PinShot，然后重新启动应用。"
        case .noDisplayFound:
            return "未检测到可用显示器。"
        case .captureFailed(let message):
            return "截屏失败：\(message)"
        }
    }
}

struct CapturedScreen {
    let screen: NSScreen
    let cgImage: CGImage
    let scale: CGFloat
}

@MainActor
final class ScreenCaptureService {
    static let shared = ScreenCaptureService()

    private init() {}

    func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func activeScreenForMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    func captureCurrentScreen() async throws -> CapturedScreen {
        guard let targetScreen = activeScreenForMouse() else {
            throw CaptureError.noDisplayFound
        }

        if !hasScreenCapturePermission() {
            requestScreenCapturePermission()
            throw CaptureError.permissionDenied
        }

        let displayID = targetScreen.displayID
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }

        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw CaptureError.noDisplayFound
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = targetScreen.backingScaleFactor
        config.width = max(1, Int(round(targetScreen.frame.width * scale)))
        config.height = max(1, Int(round(targetScreen.frame.height * scale)))
        config.showsCursor = false
        config.capturesAudio = false

        do {
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return CapturedScreen(screen: targetScreen, cgImage: cgImage, scale: scale)
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (deviceDescription[key] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }
}
