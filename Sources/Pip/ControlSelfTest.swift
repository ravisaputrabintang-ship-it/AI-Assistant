import AppKit
import PipCore
import PipEngine

/// Manual tool: `open -n build/Pip.app --args --control-selftest`.
/// Click-accuracy gate: sends a synthetic 1024x640 fake spreadsheet (drawn in code, nothing from the screen)
/// to Gemini and asks for the point_2d of ten targets. Logs, per target, whether the point landed inside the
/// target's rectangle for each point order (lines start with "controltest"), then quits.
/// Never logs the key, headers or request bodies.
@MainActor
enum ControlSelfTest {
    static let width = 1024
    static let height = 640
    nonisolated static let requestTimeout: TimeInterval = 45

    struct Target {
        var name: String
        var prompt: String
        /// Image pixels, top-left origin.
        var rect: CGRect
    }

    // Layout, image pixels, top-left origin.
    private static let colWidth: CGFloat = 118
    private static let gridLeft: CGFloat = 50
    private static let headerTop: CGFloat = 96
    private static let rowHeight: CGFloat = 22
    private static let gridTop: CGFloat = 120

    private static func cell(col: Int, row: Int) -> CGRect {
        CGRect(x: gridLeft + CGFloat(col) * colWidth, y: gridTop + CGFloat(row - 1) * rowHeight,
               width: colWidth, height: rowHeight)
    }

    static let targets: [Target] = [
        Target(name: "A1", prompt: "cell A1", rect: cell(col: 0, row: 1)),
        Target(name: "C5", prompt: "cell C5", rect: cell(col: 2, row: 5)),
        Target(name: "H20", prompt: "cell H20", rect: cell(col: 7, row: 20)),
        Target(name: "colD", prompt: "the column header D",
               rect: CGRect(x: gridLeft + 3 * colWidth, y: headerTop, width: colWidth, height: 24)),
        Target(name: "row12", prompt: "the row number 12",
               rect: CGRect(x: 0, y: gridTop + 11 * rowHeight, width: gridLeft, height: rowHeight)),
        Target(name: "Bold", prompt: "the Bold button", rect: CGRect(x: 10, y: 32, width: 56, height: 28)),
        Target(name: "Share", prompt: "the Share button", rect: CGRect(x: 930, y: 32, width: 84, height: 28)),
        Target(name: "File", prompt: "the File menu", rect: CGRect(x: 10, y: 4, width: 44, height: 20)),
        Target(name: "nameBox", prompt: "the name box", rect: CGRect(x: 10, y: 66, width: 110, height: 24)),
        Target(name: "Sheet2", prompt: "the Sheet2 tab", rect: CGRect(x: 104, y: 574, width: 84, height: 26)),
    ]

    static func run(settings: PipSettings, keyStore: GeminiKeyStore) async {
        guard settings.allowInternet, let key = keyStore.load() else {
            PipLog.info("controltest: needs Allow Internet on and a saved key")
            return
        }
        guard let jpeg = syntheticJPEG() else {
            PipLog.info("controltest: could not render test image")
            return
        }
        let args = CommandLine.arguments
        var variant = "plain"
        if let i = args.firstIndex(of: "--control-variant"), i + 1 < args.count { variant = args[i + 1] }
        guard ["plain", "native", "thinking"].contains(variant) else {
            PipLog.info("controltest: unknown variant (use plain, native or thinking)")
            return
        }
        let thinking = variant == "thinking" ? GeminiSelfTest.candidateThinking : GeminiProtocol.defaultThinking
        PipLog.info("controltest start variant=\(variant) model=\(settings.geminiModel) image=\(width)x\(height) bytes=\(jpeg.count)")
        let allowed = settings.allowInternet
        let client = GeminiClient(model: settings.geminiModel, key: { key }, internetAllowed: { allowed })
        let size = CGSize(width: width, height: height)

        let imageB64 = jpeg.base64EncodedString()
        var hitsXY = 0
        var hitsYX = 0
        for (i, t) in targets.enumerated() {
            if i > 0 { try? await Task.sleep(for: .seconds(5)) }
            let prompt: String
            if variant == "native" {
                prompt = "Point to \(t.prompt) in this image. Reply with JSON only: {\"point_2d\":[y,x]} where y is "
                    + "from the top edge and x from the left edge, both normalized to 0–1000."
            } else {
                prompt = "Give the point_2d of \(t.prompt) in this image as {\"point_2d\":[x,y]} using 0–1000 "
                    + "coordinates (x from the left edge, y from the top edge). Reply with that JSON only."
            }
            let msg = ChatMessage(role: "user", content: prompt, images: [imageB64])
            let (reply, failure) = await ask(client, [msg], thinking)
            guard let raw = ControlPoint.parsePoint2D(reply) else {
                PipLog.info("controltest \(t.name) hit_xy=false hit_yx=false dist_xy=- dist_yx=- "
                            + "(no point; \(failure ?? "no point_2d in reply"))")
                continue
            }
            let xy = ControlPoint.imagePoint(raw, order: .xy, imageSize: size)
            let yx = ControlPoint.imagePoint(raw, order: .yx, imageSize: size)
            let hx = t.rect.contains(xy)
            let hy = t.rect.contains(yx)
            if hx { hitsXY += 1 }
            if hy { hitsYX += 1 }
            PipLog.info("controltest \(t.name) hit_xy=\(hx) hit_yx=\(hy) "
                        + "dist_xy=\(distance(xy, t.rect)) dist_yx=\(distance(yx, t.rect))")
        }
        PipLog.info("controltest hits variant=\(variant) xy=\(hitsXY)/\(targets.count) yx=\(hitsYX)/\(targets.count)")
        PipLog.info("controltest done")
    }

    /// Pixels from the point to the rectangle's centre.
    private static func distance(_ p: CGPoint, _ r: CGRect) -> Int {
        Int(hypot(p.x - r.midX, p.y - r.midY).rounded())
    }

    private static func ask(_ client: GeminiClient, _ messages: [ChatMessage],
                            _ thinking: ThinkingSetting?) async -> (String, String?) {
        let result: (String, String?)? = await withLimit {
            var text = ""
            do {
                for try await chunk in client.stream(messages: messages, thinking: thinking) {
                    text += chunk
                }
                return (text, nil)
            } catch let e as GeminiError {
                switch e {
                case .blocked: return (text, "blocked")
                case .noKey: return (text, "noKey")
                case .failure(let f): return (text, f.logReason)
                }
            } catch is CancellationError {
                return (text, "cancelled")
            } catch {
                return (text, "error")
            }
        }
        return result ?? ("", "timeout")
    }

    /// Runs `op`; returns nil (after cancelling it) if it takes longer than `requestTimeout`.
    nonisolated private static func withLimit<T: Sendable>(_ op: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await op() }
            group.addTask {
                try? await Task.sleep(for: .seconds(requestTimeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: Drawing

    /// 1024x640 JPEG of a fake spreadsheet window. Generated in code, nothing from the screen.
    private static func syntheticJPEG() -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        defer { NSGraphicsContext.restoreGraphicsState() }

        let h = CGFloat(height)
        /// Top-left-origin rect to AppKit's bottom-left-origin rect.
        func flip(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height) }
        func fill(_ r: CGRect, _ c: NSColor) { c.setFill(); flip(r).fill() }
        func stroke(_ r: CGRect, _ c: NSColor = .gray) { c.setStroke(); NSBezierPath.stroke(flip(r)) }
        func label(_ s: String, in r: CGRect, size: CGFloat = 12, bold: Bool = false) {
            let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
            let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.black])
            let sz = str.size()
            str.draw(at: NSPoint(x: flip(r).minX + (r.width - sz.width) / 2, y: flip(r).minY + (r.height - sz.height) / 2))
        }

        fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: h), .white)
        // Menu bar.
        fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: 28), NSColor(white: 0.93, alpha: 1))
        for (name, x, w) in [("File", 10.0, 44.0), ("Edit", 64.0, 44.0), ("View", 118.0, 48.0)] {
            label(name, in: CGRect(x: x, y: 4, width: w, height: 20), size: 13)
        }
        // Toolbar.
        fill(CGRect(x: 0, y: 28, width: CGFloat(width), height: 36), NSColor(white: 0.88, alpha: 1))
        for (name, x, w) in [("Bold", 10.0, 56.0), ("Italic", 76.0, 56.0), ("Share", 930.0, 84.0)] {
            let r = CGRect(x: x, y: 32, width: w, height: 28)
            fill(r, .white); stroke(r)
            label(name, in: r, bold: name == "Bold")
        }
        // Name box and formula bar.
        let nameBox = CGRect(x: 10, y: 66, width: 110, height: 24)
        fill(nameBox, .white); stroke(nameBox)
        label("A1", in: nameBox)
        stroke(CGRect(x: 130, y: 66, width: 884, height: 24))
        // Column headers A–H and row numbers 1–20.
        fill(CGRect(x: 0, y: headerTop, width: CGFloat(width), height: 24), NSColor(white: 0.9, alpha: 1))
        fill(CGRect(x: 0, y: gridTop, width: gridLeft, height: 20 * rowHeight), NSColor(white: 0.9, alpha: 1))
        for c in 0..<8 {
            let r = CGRect(x: gridLeft + CGFloat(c) * colWidth, y: headerTop, width: colWidth, height: 24)
            stroke(r)
            label(String(UnicodeScalar(UInt8(65 + c))), in: r, bold: true)
        }
        for row in 1...20 {
            let r = CGRect(x: 0, y: gridTop + CGFloat(row - 1) * rowHeight, width: gridLeft, height: rowHeight)
            stroke(r)
            label("\(row)", in: r)
        }
        // Grid.
        for row in 1...20 {
            for c in 0..<8 { stroke(cell(col: c, row: row), NSColor(white: 0.8, alpha: 1)) }
        }
        // Sheet tabs.
        fill(CGRect(x: 0, y: 566, width: CGFloat(width), height: 40), NSColor(white: 0.93, alpha: 1))
        for (name, x) in [("Sheet1", 10.0), ("Sheet2", 104.0)] {
            let r = CGRect(x: x, y: 574, width: 84, height: 26)
            fill(r, name == "Sheet1" ? .white : NSColor(white: 0.85, alpha: 1)); stroke(r)
            label(name, in: r)
        }
        ctx.flushGraphics()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
