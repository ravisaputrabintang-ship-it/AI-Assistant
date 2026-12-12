import CoreGraphics

public enum CaptureMath {
    /// Pixel size for a screenshot of a display `pointSize` big: longest side `longestSide`, never larger
    /// than the display's point size (the model sees 1134 image tokens whatever the size, M5).
    public static func targetPixelSize(pointSize: CGSize, longestSide: Int = 1024) -> (width: Int, height: Int) {
        let longest = max(pointSize.width, pointSize.height)
        guard longest > 0 else { return (0, 0) }
        let scale = min(1, CGFloat(longestSide) / longest)
        return (Int((pointSize.width * scale).rounded()), Int((pointSize.height * scale).rounded()))
    }

    /// Which display contains `p`. Rects are global top-left points; bounds are half-open,
    /// so a point on the shared edge of two displays belongs to the right/lower one.
    public static func displayIndex(containing p: CGPoint, displays: [CGRect]) -> Int? {
        displays.firstIndex { p.x >= $0.minX && p.x < $0.maxX && p.y >= $0.minY && p.y < $0.maxY }
    }
}
