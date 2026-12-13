import CoreGraphics
import Foundation

/// Which number Gemini writes first inside `point_2d`.
public enum PointOrder: Sendable {
    case xy
    case yx
}

/// Maps Gemini's `point_2d` (0–1000 of the screenshot) to pixels and to global screen points.
public enum ControlPoint {
    /// Set from the click-accuracy gate (`--control-selftest`), gemini-3.5-flash-lite, 1024x640 synthetic
    /// image, 2026-12-13: native prompt (asks for {"point_2d":[y,x]}, y first) -> yx 10/10, 1-8 px off;
    /// plain x-first prompt -> xy 5/10, yx 3/10; thinking low with x-first prompt -> xy 4/10, yx 4/10.
    /// So the model must be asked for {"point_2d":[y,x]} with y first (the native prompt wording); an
    /// x-first request makes it mix orders.
    public static let order: PointOrder = .yx

    /// First `"point_2d"` followed by `[a, b]`; the numbers in the order written. Nil if absent or malformed.
    public static func parsePoint2D(_ text: String) -> (Double, Double)? {
        guard let key = text.range(of: "\"point_2d\"") else { return nil }
        let rest = text[key.upperBound...]
        guard let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") else { return nil }
        // Only whitespace and a colon may sit between the key and the bracket.
        let between = rest[rest.startIndex..<open]
        guard between.allSatisfy({ $0 == ":" || $0.isWhitespace }) else { return nil }
        let parts = rest[rest.index(after: open)..<close].split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let a = Double(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let b = Double(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
              a.isFinite, b.isFinite else { return nil }
        return (a, b)
    }

    /// Pixels in the screenshot, top-left origin.
    public static func imagePoint(_ raw: (Double, Double), order: PointOrder, imageSize: CGSize) -> CGPoint {
        let (x, y) = unit(raw, order: order)
        return CGPoint(x: x * imageSize.width, y: y * imageSize.height)
    }

    /// Global top-left screen points on a display with the given bounds.
    public static func screenPoint(_ raw: (Double, Double), order: PointOrder, displayBounds: CGRect) -> CGPoint {
        let (x, y) = unit(raw, order: order)
        return CGPoint(x: displayBounds.origin.x + x * displayBounds.width,
                       y: displayBounds.origin.y + y * displayBounds.height)
    }

    /// 0–1 fractions (x from the left, y from the top), clamped.
    private static func unit(_ raw: (Double, Double), order: PointOrder) -> (CGFloat, CGFloat) {
        let (x, y) = order == .xy ? (raw.0, raw.1) : (raw.1, raw.0)
        return (CGFloat(min(max(x, 0), 1000) / 1000), CGFloat(min(max(y, 0), 1000) / 1000))
    }
}
