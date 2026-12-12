import CoreGraphics

/// Where the bubble goes relative to the cursor (AppKit coordinates, y up).
public enum BubblePlacement {
    public static let gap: CGFloat = 20
    /// Extra room needed before the bubble flips back, so it doesn't jump from side to side
    /// while the cursor moves along a screen edge.
    public static let hysteresis: CGFloat = 80

    public struct Side: Equatable, Sendable {
        public var left: Bool
        public var above: Bool
        public init(left: Bool, above: Bool) { self.left = left; self.above = above }
    }

    /// Below-right of the cursor; flips left near the right edge and up near the bottom edge,
    /// then clamps inside `visibleFrame` (the screen the cursor is on, minus menu bar and Dock).
    public static func origin(mouse: CGPoint, size: CGSize, visibleFrame f: CGRect) -> CGPoint {
        place(mouse: mouse, size: size, visibleFrame: f, previous: Side(left: false, above: false)).origin
    }

    /// Like `origin`, but stays on the `previous` side until the other side has room to spare.
    public static func place(mouse: CGPoint, size: CGSize, visibleFrame f: CGRect,
                             previous: Side) -> (origin: CGPoint, side: Side) {
        let rightFits = mouse.x + gap + size.width + (previous.left ? hysteresis : 0) <= f.maxX
        let belowFits = mouse.y - gap - size.height - (previous.above ? hysteresis : 0) >= f.minY
        let side = Side(left: !rightFits, above: !belowFits)
        var x = side.left ? mouse.x - gap - size.width : mouse.x + gap
        var y = side.above ? mouse.y + gap : mouse.y - gap - size.height
        x = max(f.minX, min(x, f.maxX - size.width))
        y = max(f.minY, min(y, f.maxY - size.height))
        return (CGPoint(x: x, y: y), side)
    }

    /// Room in the bubble kept for the header lines, padding and a margin from the screen edges.
    public static let answerReserve: CGFloat = 120
    /// The old fixed limit; answers always get at least this many lines.
    public static let minAnswerLines = 10

    /// How many lines of answer text fit on a screen whose visible part is `visibleHeight` points tall.
    /// (A fixed 10 lines cut off the last step of a five-step answer.)
    public static func maxAnswerLines(visibleHeight: CGFloat, lineHeight: CGFloat) -> Int {
        guard lineHeight > 0 else { return minAnswerLines }
        let fit = Int(((visibleHeight - answerReserve) / lineHeight).rounded(.down))
        return max(minAnswerLines, fit)
    }
}
