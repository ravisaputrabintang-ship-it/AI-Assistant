import CoreGraphics
import Foundation

/// Pure geometry calculations for the stationary anchored Output Panel across single or multiple displays.
/// All coordinates use AppKit screen space (origin at bottom-left, y pointing upward).
public enum OutputPanelPlacement {
    public static let edgeMargin: CGFloat = 16
    public static let topMargin: CGFloat = 14

    /// Computes the anchored origin for a panel of `size` inside a screen's `visibleFrame`
    /// (which already excludes the menu bar, notch, and Dock).
    /// When `pinnedOrigin` is provided (and `anchor != .cursorFollow`), keeps the panel stationary at the
    /// user's pinned/dragged position, clamped cleanly inside `visibleFrame`.
    public static func origin(for anchor: OutputPanelAnchor,
                              panelSize size: CGSize,
                              visibleFrame f: CGRect,
                              pinnedOrigin: CGPoint? = nil,
                              mouse: CGPoint = .zero,
                              previousCursorSide: BubblePlacement.Side = .init(left: false, above: false))
        -> (origin: CGPoint, side: BubblePlacement.Side)
    {
        if let pinnedOrigin, anchor != .cursorFollow {
            return (clamp(pinnedOrigin, size: size, in: f), previousCursorSide)
        }
        switch anchor {
        case .cursorFollow:
            return BubblePlacement.place(mouse: mouse, size: size, visibleFrame: f, previous: previousCursorSide)
        case .topCenter:
            let x = f.midX - size.width / 2
            let y = f.maxY - topMargin - size.height
            return (clamp(CGPoint(x: x, y: y), size: size, in: f), previousCursorSide)
        case .topRight:
            let x = f.maxX - edgeMargin - size.width
            let y = f.maxY - topMargin - size.height
            return (clamp(CGPoint(x: x, y: y), size: size, in: f), previousCursorSide)
        case .bottomRight:
            let x = f.maxX - edgeMargin - size.width
            let y = f.minY + edgeMargin
            return (clamp(CGPoint(x: x, y: y), size: size, in: f), previousCursorSide)
        case .bottomLeft:
            let x = f.minX + edgeMargin
            let y = f.minY + edgeMargin
            return (clamp(CGPoint(x: x, y: y), size: size, in: f), previousCursorSide)
        }
    }

    /// Clamps any origin (including user-dragged custom origins) cleanly inside `visibleFrame`.
    public static func clamp(_ origin: CGPoint, size: CGSize, in f: CGRect) -> CGPoint {
        let maxX = max(f.minX, f.maxX - size.width)
        let maxY = max(f.minY, f.maxY - size.height)
        return CGPoint(
            x: min(max(origin.x, f.minX), maxX),
            y: min(max(origin.y, f.minY), maxY)
        )
    }

    /// Snaps a dragged panel frame center to the nearest stationary anchor if within `snapRadius` points.
    public static func nearestAnchor(forFrame frame: CGRect, in visibleFrame: CGRect) -> OutputPanelAnchor {
        let candidates: [OutputPanelAnchor] = [.topCenter, .topRight, .bottomRight, .bottomLeft]
        var best: OutputPanelAnchor = .topCenter
        var bestDist = CGFloat.greatestFiniteMagnitude
        for candidate in candidates {
            let target = origin(for: candidate, panelSize: frame.size, visibleFrame: visibleFrame).origin
            let dist = hypot(frame.origin.x - target.x, frame.origin.y - target.y)
            if dist < bestDist {
                bestDist = dist
                best = candidate
            }
        }
        return best
    }
}
