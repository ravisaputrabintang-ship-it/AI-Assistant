import CoreGraphics
import PipCore

enum ControlChecks {
    static func run() {
        Harness.run("ControlPoint") {
            let p = ControlPoint.parsePoint2D(#"{"point_2d":[250,750],"label":"A1"}"#)
            expect(p?.0 == 250 && p?.1 == 750, "parses point_2d")
            expect(ControlPoint.parsePoint2D(#"POINT {"point_2d": [ 12.5 , 900 ]}"#)?.0 == 12.5, "spaces and decimals")
            expect(ControlPoint.parsePoint2D("no point here") == nil, "nil without point_2d")
            let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
            expectEqual(ControlPoint.screenPoint((500, 500), order: .xy, displayBounds: main), CGPoint(x: 720, y: 450), "centre")
            let left = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
            expectEqual(ControlPoint.screenPoint((0, 0), order: .xy, displayBounds: left), CGPoint(x: -1920, y: -200), "display left/above main")
            expectEqual(ControlPoint.screenPoint((1000, 1000), order: .xy, displayBounds: left), CGPoint(x: 0, y: 880), "far corner")
            let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            expectEqual(ControlPoint.screenPoint((250, 750), order: .yx, displayBounds: square), CGPoint(x: 750, y: 250), "yx swaps")
            expectEqual(ControlPoint.imagePoint((1000, 1000), order: .xy, imageSize: CGSize(width: 1024, height: 640)), CGPoint(x: 1024, y: 640), "image corner")
        }
    }
}
