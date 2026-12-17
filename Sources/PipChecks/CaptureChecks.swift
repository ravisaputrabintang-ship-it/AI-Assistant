import CoreGraphics
import PipCore

enum CaptureChecks {
    static func run() {
        Harness.run("CaptureMath") {
            func size(_ w: CGFloat, _ h: CGFloat) -> [Int] {
                let s = CaptureMath.targetPixelSize(pointSize: CGSize(width: w, height: h))
                return [s.width, s.height]
            }
            expectEqual(size(1440, 900), [1024, 640], "sizeLandscape")
            expectEqual(size(900, 1440), [640, 1024], "sizePortrait")
            expectEqual(size(1366, 768), [1024, 576], "sizeRounding")
            expectEqual(size(1024, 768), [1024, 768], "sizeAlreadySmall")
            expectEqual(size(800, 600), [800, 600], "sizeNeverUpscales")

            let displays = [CGRect(x: 0, y: 0, width: 1440, height: 900),
                            CGRect(x: 1440, y: -200, width: 1920, height: 1080)]
            expectEqual(CaptureMath.displayIndex(containing: CGPoint(x: 2000, y: 100), displays: displays), 1,
                        "displayUnderPoint second")
            expectEqual(CaptureMath.displayIndex(containing: CGPoint(x: -5, y: 10), displays: displays), nil,
                        "displayUnderPoint outside")
            expectEqual(CaptureMath.displayIndex(containing: CGPoint(x: 1439.5, y: 899.5), displays: displays), 0,
                        "displayUnderPoint edge")
            expectEqual(CaptureMath.displayIndex(containing: CGPoint(x: 1440, y: 0), displays: displays), 1,
                        "displayUnderPoint halfOpen")
        }
    }
}
