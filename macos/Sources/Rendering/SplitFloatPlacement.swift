import Foundation

/// Where split islands draw each float of a frame: in the pane of the one
/// card that holds it, or in the overlay, which the composite shows above
/// every pane. Pure: no AppKit, Metal or lock.
///
/// Contract (floats in paint order, back to front). A float goes to the
/// overlay exactly when
///   - no single card contains its whole rect, or
///   - its rect intersects that of a float painted before it that is itself
///     in the overlay.
/// The second clause is recursive through "itself in the overlay", so one
/// spanning float lifts every float stacked above it, and those lift what is
/// stacked above them. Every other float is drawn in the card that contains
/// it.
///
/// Post: of any two floats whose rects intersect, the one painted later is
/// never in a pane while the earlier one is in the overlay; so the composite
/// (panes, then overlay) shows each pixel as painting all floats in order
/// would. A frame whose floats all lie in single cards, or whose overlay
/// floats lie under nothing, is assigned as by the first clause alone.
enum SplitFloatPlacement {
    /// A rect in surface px; empty when `w` or `h` is not positive.
    struct Rect: Equatable {
        var x: Int, y: Int, w: Int, h: Int

        func contains(_ r: Rect) -> Bool {
            r.x >= x && r.y >= y && r.x + r.w <= x + w && r.y + r.h <= y + h
        }

        /// Whether the two share a pixel. An empty rect shares none.
        func intersects(_ r: Rect) -> Bool {
            w > 0 && h > 0 && r.w > 0 && r.h > 0
                && x < r.x + r.w && r.x < x + w && y < r.y + r.h && r.y < y + h
        }
    }

    enum Home: Equatable {
        /// Not a float of this frame (a window, or a float with no rows).
        case notFloat
        /// Drawn in the pane of `cards[index]`.
        case pane(Int)
        case overlay
    }

    /// Fill `homes` with one entry per entry of `floats`, which is in paint
    /// order; nil marks a layer that is not a float. The first card that
    /// contains a float is the one that holds it. `homes` is cleared first
    /// and keeps its capacity, so a caller reusing it allocates nothing once
    /// it has grown to the layer count.
    static func assign(floats: [Rect?], cards: [Rect], into homes: inout [Home]) {
        homes.removeAll(keepingCapacity: true)
        var overlayCount = 0
        for i in floats.indices {
            guard let rect = floats[i] else {
                homes.append(.notFloat)
                continue
            }
            var home = cards.firstIndex { $0.contains(rect) }.map { Home.pane($0) } ?? .overlay
            if home != .overlay, overlayCount > 0 {
                for j in 0..<i where homes[j] == .overlay {
                    if let under = floats[j], under.intersects(rect) {
                        home = .overlay
                        break
                    }
                }
            }
            if home == .overlay { overlayCount += 1 }
            homes.append(home)
        }
    }
}
