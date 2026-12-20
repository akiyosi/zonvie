import Foundation

/// Split islands: which floats a card's pane draws and which the overlay
/// draws, so that the composite (panes, then overlay) keeps paint order.
@main
private enum SplitFloatPlacementTests {
    private typealias Rect = SplitFloatPlacement.Rect
    private typealias Home = SplitFloatPlacement.Home

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }

    private static func requireEqual<T: Equatable>(_ got: T, _ want: T, _ message: String) {
        require(got == want, "\(message) (got \(got), want \(want))")
    }

    /// Two cards side by side with a gap between them.
    private static let cards = [Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 110, y: 0, w: 100, h: 100)]

    private static func homes(_ floats: [Rect?], cards: [Rect] = cards) -> [Home] {
        var out: [Home] = [.overlay]   // stale content must not survive
        SplitFloatPlacement.assign(floats: floats, cards: cards, into: &out)
        return out
    }

    /// No overlay float: each float is drawn by the card that contains it.
    private static func verifyContainment() {
        requireEqual(homes([]), [], "no layers")
        requireEqual(homes([nil, nil]), [.notFloat, .notFloat], "windows only")
        requireEqual(homes([nil, Rect(x: 10, y: 10, w: 20, h: 20), Rect(x: 120, y: 10, w: 90, h: 90)]),
                     [.notFloat, .pane(0), .pane(1)], "one float per card")
        requireEqual(homes([Rect(x: 0, y: 0, w: 100, h: 100)]), [.pane(0)], "a float filling its card")
        requireEqual(homes([Rect(x: 90, y: 10, w: 30, h: 10)]), [.overlay], "a float across the gap")
        requireEqual(homes([Rect(x: 101, y: 10, w: 5, h: 5)]), [.overlay], "a float in the gap")
        requireEqual(homes([Rect(x: 10, y: 10, w: 5, h: 5)], cards: []), [.overlay], "no cards")
        // Floats stacked inside one card stay in its pane, in paint order.
        requireEqual(homes([Rect(x: 10, y: 10, w: 50, h: 50), Rect(x: 20, y: 20, w: 10, h: 10)]),
                     [.pane(0), .pane(0)], "stacked floats in one card")
    }

    /// A float painted over an overlay float follows it to the overlay.
    private static func verifyPromotion() {
        let spanning = Rect(x: 50, y: 20, w: 120, h: 40)
        let above = Rect(x: 60, y: 30, w: 20, h: 10)
        requireEqual(homes([spanning, above]), [.overlay, .overlay],
                     "a float in one card over a spanning float")
        // Painted before the spanning float, it stays in its pane: the
        // overlay is above the panes already.
        requireEqual(homes([above, spanning]), [.pane(0), .overlay], "a float under a spanning float")
        // Above in paint order but sharing no pixel: stays.
        requireEqual(homes([spanning, Rect(x: 10, y: 70, w: 20, h: 10)]), [.overlay, .pane(0)],
                     "a later float clear of the spanning one")
        // Edges that only touch share no pixel.
        requireEqual(homes([spanning, Rect(x: 30, y: 20, w: 20, h: 10)]), [.overlay, .pane(0)],
                     "a later float touching the spanning one's edge")
    }

    /// Promotion carries on through the floats painted later.
    private static func verifyCascade() {
        let spanning = Rect(x: 90, y: 0, w: 30, h: 10)
        let b = Rect(x: 80, y: 5, w: 15, h: 30)    // over spanning, in card 0
        let c = Rect(x: 70, y: 30, w: 15, h: 30)   // over b only
        let d = Rect(x: 60, y: 55, w: 15, h: 30)   // over c only
        let apart = Rect(x: 5, y: 5, w: 10, h: 10) // over none of them
        requireEqual(homes([spanning, b, c, d, apart]), [.overlay, .overlay, .overlay, .overlay, .pane(0)],
                     "a chain of floats over a spanning one")
        // The chain runs in paint order only: c painted before b is under
        // it, and stays in the pane.
        requireEqual(homes([spanning, c, b, d]), [.overlay, .pane(0), .overlay, .pane(0)],
                     "a float under a promoted one stays")
        // A window between floats neither promotes nor is promoted.
        requireEqual(homes([spanning, nil, b]), [.overlay, .notFloat, .overlay], "a window between floats")
    }

    /// The contract's postcondition over every arrangement of a small set:
    /// of two intersecting floats the later is never in a pane while the
    /// earlier is in the overlay, and a float leaves its card only for a
    /// reason the contract names.
    private static func verifyPostcondition() {
        let pool = [
            Rect(x: 90, y: 0, w: 30, h: 10), Rect(x: 80, y: 5, w: 15, h: 30), Rect(x: 70, y: 30, w: 15, h: 30),
            Rect(x: 5, y: 5, w: 10, h: 10), Rect(x: 0, y: 0, w: 100, h: 100), Rect(x: 120, y: 40, w: 30, h: 30),
        ]
        var order = Array(pool.indices)
        func visit(_ k: Int) {
            if k == order.count {
                let floats = order.map { Optional(pool[$0]) }
                let got = homes(floats)
                for i in floats.indices {
                    let held = cards.firstIndex { $0.contains(floats[i]!) }
                    var lifted = false
                    for j in 0..<i where got[j] == .overlay && floats[j]!.intersects(floats[i]!) { lifted = true }
                    requireEqual(got[i], held == nil || lifted ? .overlay : .pane(held!), "order \(order) float \(i)")
                }
                return
            }
            for i in k..<order.count {
                order.swapAt(k, i)
                visit(k + 1)
                order.swapAt(k, i)
            }
        }
        visit(0)
    }

    static func main() {
        verifyContainment()
        verifyPromotion()
        verifyCascade()
        verifyPostcondition()
        print("SplitFloatPlacementTests: ok")
    }
}
