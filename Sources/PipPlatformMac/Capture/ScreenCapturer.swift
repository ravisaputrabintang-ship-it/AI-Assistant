import CoreGraphics
import Foundation
import ImageIO
import PipCore
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenCapturer {
    public enum CaptureError: Error, Sendable {
        case noDisplay
        case encodeFailed
    }

    /// Captures the display under the mouse, downscaled to 1024 px on the longest side, without the
    /// cursor and without Pip's own windows. Saved to `debugDir` only when given (debug mode).
    public static func captureDisplayUnderCursor(excludingBundleID: String, debugDir: URL?) async throws -> Screenshot {
        let cursor = CGEvent(source: nil)?.location ?? .zero
        return try await captureDisplay(containing: cursor, excludingBundleID: excludingBundleID, debugDir: debugDir)
    }

    /// Same capture for the display that contains `point` (global top-left points); the main display if none does.
    public static func captureDisplay(containing cursor: CGPoint, excludingBundleID: String, debugDir: URL?) async throws -> Screenshot {
        let started = ContinuousClock.now
        let content = try await SCShareableContent.current
        let bounds = content.displays.map { CGDisplayBounds($0.displayID) }
        let index = CaptureMath.displayIndex(containing: cursor, displays: bounds)
            ?? content.displays.firstIndex { $0.displayID == CGMainDisplayID() }
        guard let index else { throw CaptureError.noDisplay }
        let display = content.displays[index]
        let displayBounds = bounds[index]

        let own = content.applications.filter { $0.bundleIdentifier == excludingBundleID }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let size = CaptureMath.targetPixelSize(pointSize: displayBounds.size)
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CaptureError.encodeFailed
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CaptureError.encodeFailed }
        let jpeg = data as Data

        if let debugDir {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withFullDate, .withTime, .withFractionalSeconds]
            let name = "capture-\(f.string(from: Date()).replacingOccurrences(of: ":", with: "")).jpg"
            try? FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)
            try? jpeg.write(to: debugDir.appendingPathComponent(name))
        }
        let d = ContinuousClock.now - started
        let ms = Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
        return Screenshot(jpeg: jpeg, pixelWidth: image.width, pixelHeight: image.height,
                          displayID: display.displayID, displayBounds: displayBounds, ms: ms)
    }
}
