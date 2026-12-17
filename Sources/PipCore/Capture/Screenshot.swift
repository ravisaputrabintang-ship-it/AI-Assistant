import CoreGraphics
import Foundation

/// One downscaled capture of the display under the cursor. Lives in memory only.
public struct Screenshot: Sendable {
    public let jpeg: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let displayID: UInt32
    /// From `CGDisplayBounds`: global top-left points. Pointing (M8) maps image pixels back through this.
    public let displayBounds: CGRect
    public let ms: Int

    public init(jpeg: Data, pixelWidth: Int, pixelHeight: Int, displayID: UInt32, displayBounds: CGRect, ms: Int) {
        self.jpeg = jpeg
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.ms = ms
    }

    public var base64: String { jpeg.base64EncodedString() }
}
