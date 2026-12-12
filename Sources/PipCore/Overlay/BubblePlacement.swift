import CoreGraphics

/// Where the bubble goes relative to the cursor. AppKit screen coordinates (origin bottom-left, y up).
public enum BubblePlacement {
    public static let gap: CGFloat = 20

    /// Below-right of the cursor; flips left near the right edge and up near the bottom edge,
    /// then clamps inside `visibleFrame` (the screen the cursor is on, minus menu bar and Dock).
    public static func origin(mouse: CGPoint, size: CGSize, visibleFrame f: CGRect) -> CGPoint {
        var x = mouse.x + gap
        if x + size.width > f.maxX { x = mouse.x - gap - size.width }
        var y = mouse.y - gap - size.height
        if y < f.minY { y = mouse.y + gap }
        x = max(f.minX, min(x, f.maxX - size.width))
        y = max(f.minY, min(y, f.maxY - size.height))
        return CGPoint(x: x, y: y)
    }
}
