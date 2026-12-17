import CoreGraphics
import PipCore

enum OverlayChecks {
    static func run() {
        Harness.run("BubblePlacement") {
            let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)   // AppKit coords, y up
            let size = CGSize(width: 300, height: 80)

            // Normal case: below-right of the cursor.
            let o = BubblePlacement.origin(mouse: CGPoint(x: 500, y: 500), size: size, visibleFrame: screen)
            expectEqual(o, CGPoint(x: 520, y: 400), "placementBelowRight")

            // Near the right edge: flips to the left of the cursor.
            let r = BubblePlacement.origin(mouse: CGPoint(x: 1400, y: 500), size: size, visibleFrame: screen)
            expectEqual(r, CGPoint(x: 1080, y: 400), "placementFlipsLeft")

            // Near the bottom edge: flips above the cursor.
            let b = BubblePlacement.origin(mouse: CGPoint(x: 500, y: 50), size: size, visibleFrame: screen)
            expectEqual(b, CGPoint(x: 520, y: 70), "placementFlipsUp")

            // Second display to the left (negative x): stays inside it.
            let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            let l = BubblePlacement.origin(mouse: CGPoint(x: -10, y: 500), size: size, visibleFrame: left)
            expectEqual(l, CGPoint(x: -330, y: 400), "placementSecondDisplay")

            // Bubble bigger than the space: clamped inside the visible frame.
            let tiny = CGRect(x: 0, y: 0, width: 200, height: 60)
            let t = BubblePlacement.origin(mouse: CGPoint(x: 100, y: 30), size: size, visibleFrame: tiny)
            expectEqual(t, CGPoint(x: 0, y: 0), "placementClamped")
        }

        Harness.run("AnswerLines") {
            // A 900-point screen (visible 870) fits far more than the old fixed 10 lines of 17-point text.
            expectEqual(BubblePlacement.maxAnswerLines(visibleHeight: 870, lineHeight: 17), 44, "answerLinesFillScreen")
            // A five-step answer (about 14 wrapped lines) fits on the smallest Mac screen.
            expect(BubblePlacement.maxAnswerLines(visibleHeight: 740, lineHeight: 17) >= 14, "answerLinesSmallScreen")
            // Never fewer than the old 10, even on a tiny or odd screen.
            expectEqual(BubblePlacement.maxAnswerLines(visibleHeight: 100, lineHeight: 17), 10, "answerLinesFloor")
            expectEqual(BubblePlacement.maxAnswerLines(visibleHeight: 870, lineHeight: 0), 10, "answerLinesZeroLineHeight")
        }

        Harness.run("BubblePlacementSides") {
            let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let size = CGSize(width: 300, height: 80)
            // Flipped left near the right edge; moving back a little does not flip it straight back.
            let a = BubblePlacement.place(mouse: CGPoint(x: 1150, y: 500), size: size, visibleFrame: screen,
                                          previous: .init(left: false, above: false))
            expect(a.side.left, "sidesFlipLeftAtEdge")
            let b = BubblePlacement.place(mouse: CGPoint(x: 1100, y: 500), size: size, visibleFrame: screen, previous: a.side)
            expect(b.side.left, "sidesStayLeftNearEdge")
            expectEqual(b.origin, CGPoint(x: 780, y: 400), "sidesStayLeftOrigin")
            // Well away from the edge it goes back to the right.
            let c = BubblePlacement.place(mouse: CGPoint(x: 900, y: 500), size: size, visibleFrame: screen, previous: b.side)
            expect(!c.side.left, "sidesBackRightWithRoom")
            // Same for above/below near the bottom.
            let d = BubblePlacement.place(mouse: CGPoint(x: 500, y: 90), size: size, visibleFrame: screen,
                                          previous: .init(left: false, above: false))
            expect(d.side.above, "sidesFlipUpAtBottom")
            let e = BubblePlacement.place(mouse: CGPoint(x: 500, y: 130), size: size, visibleFrame: screen, previous: d.side)
            expect(e.side.above, "sidesStayAboveNearBottom")
            let f = BubblePlacement.place(mouse: CGPoint(x: 500, y: 300), size: size, visibleFrame: screen, previous: e.side)
            expect(!f.side.above, "sidesBackBelowWithRoom")
        }

        Harness.run("MadeUpPhraseFilter") {
            expect(MadeUpPhraseFilter.isLikelyMadeUp("Thank you.", rms: 0.0073), "filterQuietThankYou")
            expect(MadeUpPhraseFilter.isLikelyMadeUp("  thanks for watching! ", rms: 0.006), "filterQuietThanksForWatching")
            expect(MadeUpPhraseFilter.isLikelyMadeUp("ご視聴ありがとうございました", rms: 0.008), "filterQuietJapaneseOutro")
            expect(!MadeUpPhraseFilter.isLikelyMadeUp("Thank you.", rms: 0.02), "filterKeepsLoudThankYou")
            expect(!MadeUpPhraseFilter.isLikelyMadeUp("Thank you for the help with this", rms: 0.006), "filterKeepsLongerSentence")
            expect(!MadeUpPhraseFilter.isLikelyMadeUp("What's on my screen now?", rms: 0.007), "filterKeepsRealQuestion")
        }

        Harness.run("NonSpeechCaption") {
            for t in ["-", "...", "*Painless music*", "[Music]", "(upbeat music)", "♪♪", "♪ la la ♪", "（音楽）",
                      "[Music] [Applause]", ""] {
                expect(MadeUpPhraseFilter.isNonSpeech(t), "nonSpeech \(t)")
            }
            for t in ["Hello", "1 + 1", "3", "Hello (laughs)", "*sigh* okay", "Terima kasih.",
                      "What's on my screen?", "Apa di screen saya?", "Hello (laughs"] {
                expect(!MadeUpPhraseFilter.isNonSpeech(t), "speech \(t)")
            }
        }
    }
}
