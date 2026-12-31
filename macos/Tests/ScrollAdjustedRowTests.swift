// ScrollAdjustedRowTests — the pixel-to-row rules that stay in Swift: where
// a displaced follower is hit, and how horizontal scroll input is paid out.
// The sub-row ease rule itself is the core's (pointer_target.cellInGridEased).

import Foundation
import Metal
import simd

// Minimal collaborators required when MetalTypes.swift is compiled as a
// standalone test executable — the same set ScrollRetentionTests declares, and
// for the same reason: the file names types owned by GridSurfaceRenderer that
// the rule under test does not touch.
final class ZonvieConfig {
    static let shared = ZonvieConfig()
    var backgroundAlpha: Float = 1.0
}

final class GridSurfaceRenderer {
    struct ScrollOffset {
        var grid_id: Int32
        var offset_y: Float
        var content_top_y: Float
        var content_bottom_y: Float
        var move_all: Int32 = 0
        var pin_edges: Int32 = 1
        var zindex: Int32 = 0
    }

    struct FixedFloatRect: Equatable {
        var x0: Float
        var x1: Float
        var top: Float
        var bottom: Float
        var zindex: Int32
    }

    struct FixedFloatBand {
        var top: Float
        var bottom: Float
        var intervalStart: UInt32
        var intervalCount: UInt32
    }

    struct FixedFloatInterval {
        var x0: Float
        var x1: Float
        var z: Float = 0
    }
}


private var failures = 0

private func expect(_ actual: Int32, _ expected: Int32, _ what: String) {
    if actual != expected {
        print("FAIL: \(what): got \(actual), expected \(expected)")
        failures += 1
    }
}

private let cell: CGFloat = 20

/// A float that follows its anchor is drawn displaced bodily and has no
/// offset of its own. The hit test has to find it where it is drawn — through
/// the core, at the cell the drawn pixel came from — and must not keep naming
/// it where it no longer is.
private typealias Hit = (gridId: Int64, row: Int32, col: Int32)

private func followerId(_ r: DisplacedFollowerHit?) -> Int64 {
    if case let .follower(gridId, _, _)? = r { return gridId }
    return -1
}

private func uncoveredId(_ r: DisplacedFollowerHit?) -> Int64 {
    if case let .uncovered(under)? = r { return under?.gridId ?? 0 }
    return -1
}

private func verifyDisplacedFollowerHit() {
    // Float 7 (paint rank 5) placed on rows 4..6, drawn two rows lower (40px)
    // mid-ease. A static float 9 (rank 3) lies under row 4. The core
    // resolver, as the stub answers it: 7 over 9 over window 2, minus any grid
    // `excluded` names.
    let resolveExcluding: (Int32, Int32, (Int64) -> Bool) -> Hit? = { row, col, excluded in
        if (4...6).contains(row), !excluded(7) { return (7, row - 4, col) }
        if row == 4, !excluded(9) { return (9, row - 4, col) }
        return (2, row, col)
    }
    let rankOf: (Int64) -> Int? = { [7: 5, 9: 3, 2: 1][$0] }

    // Row 7 on screen is where float row 1 is drawn now.
    let drawn = resolveDisplacedFollowerHit(
        pointPxY: 150, cellHeightPx: cell, globalCol: 3, staticGridId: 2, followers: [7: 40],
        paintRankOf: rankOf, resolveExcluding: resolveExcluding)
    expect(Int32(followerId(drawn)), 7, "a press where the follower is drawn names it")
    if case let .follower(_, row, _)? = drawn { expect(row, 1, "at the row that pixel came from") }

    // Row 4 on screen: the float's placement, which it has moved off. The
    // static float under it is what is drawn there now, not grid 1.
    let vacated = resolveDisplacedFollowerHit(
        pointPxY: 90, cellHeightPx: cell, globalCol: 3, staticGridId: 7, followers: [7: 40],
        paintRankOf: rankOf, resolveExcluding: resolveExcluding)
    expect(Int32(uncoveredId(vacated)), 9, "the vacated placement goes to the float behind it")

    // Row 5, also vacated: nothing but the window behind.
    let vacatedSplit = resolveDisplacedFollowerHit(
        pointPxY: 110, cellHeightPx: cell, globalCol: 3, staticGridId: 7, followers: [7: 40],
        paintRankOf: rankOf, resolveExcluding: resolveExcluding)
    expect(Int32(uncoveredId(vacatedSplit)), 2, "then the window behind")

    // Not displaced: the static answer stands.
    let still = resolveDisplacedFollowerHit(
        pointPxY: 90, cellHeightPx: cell, globalCol: 3, staticGridId: 7, followers: [7: 0.1],
        paintRankOf: rankOf, resolveExcluding: resolveExcluding)
    expect(still == nil ? 1 : 0, 1, "an undisplaced follower leaves the static hit alone")

    // Equal Neovim zindex, different paint rank: follower 8 is drawn in front
    // of static float 9 where they overlap, so it takes the press. Follower 8
    // sits on rows 4..5, drawn a row lower; row 5 on screen is its row 0.
    let overlap: (Int32, Int32, (Int64) -> Bool) -> Hit? = { row, col, excluded in
        if (4...5).contains(row), !excluded(8) { return (8, row - 4, col) }
        if (4...5).contains(row), !excluded(9) { return (9, row - 4, col) }
        return (2, row, col)
    }
    let overlapRank: (Int64) -> Int? = { [8: 4, 9: 3, 2: 1][$0] }
    let front = resolveDisplacedFollowerHit(
        pointPxY: 110, cellHeightPx: cell, globalCol: 3, staticGridId: 9, followers: [8: 20],
        paintRankOf: overlapRank, resolveExcluding: overlap)
    expect(Int32(followerId(front)), 8, "the follower drawn in front takes the press")

    // Two followers drawn over the same pixel: the higher paint rank wins,
    // whatever order the dictionary yields them in.
    let both: (Int32, Int32) -> Hit? = { row, col in
        row == 2 ? (10, 0, col) : row == 3 ? (11, 0, col) : (2, row, col)
    }
    for _ in 0..<8 {
        let pick = resolveDisplacedFollowerHit(
            pointPxY: 90, cellHeightPx: cell, globalCol: 3, staticGridId: 2, followers: [10: 40, 11: 20],
            paintRankOf: { [10: 6, 11: 7, 2: 1][$0] },
            resolveExcluding: { r, c, _ in both(r, c) })
        expect(Int32(followerId(pick)), 11, "the follower painted in front wins")
    }

    // A fixed float 12 (rank 8) covers row 5 only, the source cell of float
    // 7 drawn a row lower. It is not drawn at row 6, so it must not hide 7.
    let over: (Int32, Int32, (Int64) -> Bool) -> Hit? = { row, col, excluded in
        if row == 5, !excluded(12) { return (12, 0, col) }
        if (4...6).contains(row), !excluded(7) { return (7, row - 4, col) }
        return (2, row, col)
    }
    let hidden = resolveDisplacedFollowerHit(
        pointPxY: 130, cellHeightPx: cell, globalCol: 3, staticGridId: 7, followers: [7: 20],
        paintRankOf: { [7: 5, 12: 8, 2: 1][$0] }, resolveExcluding: over)
    expect(Int32(followerId(hidden)), 7, "a float over the source cell does not hide the follower")
}

/// Horizontal input was read only to drop an all-zero event and never sent,
/// so neither a tilt wheel nor a sideways swipe reached Neovim.
private func verifyHorizontalScrollEvents() {
    var acc = HorizontalScrollAccumulator()
    // A tilt-wheel notch is one event whatever its size; positive is "left".
    expect(Int32(acc.consume(deltaX: 0.4, deltaY: 0, precise: false, scale: 2, stepPx: 60)), 1,
           "a wheel notch sends one event")
    expect(Int32(acc.consume(deltaX: -3, deltaY: 0, precise: false, scale: 2, stepPx: 60)), -1,
           "a wheel notch the other way sends one event")

    // A swipe banks its travel and pays one event per step.
    acc = HorizontalScrollAccumulator()
    expect(Int32(acc.consume(deltaX: 20, deltaY: 0, precise: true, scale: 2, stepPx: 60)), 0,
           "40px of a 60px step sends nothing yet")
    expect(Int32(acc.consume(deltaX: 20, deltaY: 0, precise: true, scale: 2, stepPx: 60)), 1,
           "the step completes on the next input")
    expect(Int32(acc.consume(deltaX: -70, deltaY: 0, precise: true, scale: 2, stepPx: 60)), -2,
           "a reversal spends the bank, then pays whole steps the other way")

    // A mostly vertical swipe carries sideways jitter; it must not scroll.
    acc = HorizontalScrollAccumulator()
    for _ in 0..<10 {
        expect(Int32(acc.consume(deltaX: 8, deltaY: 30, precise: true, scale: 2, stepPx: 60)), 0,
               "vertical-dominant swipe sends no horizontal event")
    }

    // A zero step cannot divide.
    expect(Int32(acc.consume(deltaX: 50, deltaY: 0, precise: true, scale: 2, stepPx: 0)), 0,
           "a zero step sends nothing")
}

/// Split islands: a press, the wheel and a hover read the ownership rule the
/// core picks the grid with; a drag and its release read the position rule,
/// both the same one.
private func verifySplitPointerCell() {
    for event in PointerCellEvent.allCases {
        let want: SplitCellRule
        switch event {
        case .press, .wheel, .hover: want = .hit
        case .drag, .release: want = .position
        }
        expect(event.splitCellRule == want ? 1 : 0, 1, "\(event) reads the \(want) rule")
    }
}

/// Split islands: a divider's resize arrow comes before the URL hand, and
/// the shape names its divider back.
private func verifyPointerShape() {
    var asked = 0
    func url(_ has: Bool) -> Bool {
        asked += 1
        return has
    }
    expect(PointerShape.resting(divider: .cols, hasURL: url(true)) == .columnResize ? 1 : 0, 1, "a separator column resizes columns")
    expect(PointerShape.resting(divider: .rows, hasURL: url(true)) == .rowResize ? 1 : 0, 1, "a statusline resizes rows")
    expect(Int32(asked), 0, "a divider does not ask for the URL")
    expect(PointerShape.resting(divider: .none, hasURL: url(true)) == .hand ? 1 : 0, 1, "a URL shows the hand")
    expect(PointerShape.resting(divider: .none, hasURL: url(false)) == .arrow ? 1 : 0, 1, "any other cell shows the arrow")
    expect(PointerShape.dragging(.none) == nil ? 1 : 0, 1, "a drag of no divider keeps the shape")
    for divider in [SplitDivider.cols, .rows] {
        expect(PointerShape.dragging(divider)?.divider == divider ? 1 : 0, 1, "\(divider) names itself back")
    }
    expect(PointerShape.hand.divider == .none && PointerShape.arrow.divider == .none ? 1 : 0, 1, "the hand and the arrow are no divider")
}

private func expectTrue(_ condition: Bool, _ what: String) {
    if !condition {
        print("FAIL: \(what)")
        failures += 1
    }
}

/// A commit's verdict on a grid's sideways ease: a vertical move or a resize
/// voids it, a shift seeds it only with animation on and the vertical ease
/// at rest, and a flush with no shift leaves an ease in flight alone.
private func verifyHScrollCommitAction() {
    for rowsShifted in [false, true] {
        for sizeChanged in [false, true] {
            for hasShift in [false, true] {
                for animation in [false, true] {
                    for vertical in [false, true] {
                        let action = hscrollCommitAction(
                            rowsShifted: rowsShifted, sizeChanged: sizeChanged, hasShift: hasShift,
                            animationEnabled: animation, verticalEaseMoving: vertical)
                        let expected: HScrollCommitAction
                        if rowsShifted || sizeChanged {
                            expected = .reset
                        } else if !hasShift {
                            expected = .leave
                        } else {
                            expected = animation && !vertical ? .seed : .reset
                        }
                        expectTrue(action == expected,
                                   "commit action rows=\(rowsShifted) size=\(sizeChanged) shift=\(hasShift) anim=\(animation) vertical=\(vertical): got \(action)")
                    }
                }
            }
        }
    }
}

/// A grid of 24 rows by 50 columns in 10 x 20 px cells whose text area is
/// rows [1, 21), columns [4, 44): x [40, 440), y [20, 420).
private let hscrollRegion = HScrollRegion(row: 1, rows: 20, col: 4, cols: 40)

private func hscrollPlan(_ passes: HScrollPasses, region: HScrollRegion = hscrollRegion, rowCount: Int = 24) -> HScrollDrawPlan? {
    HScrollDrawPlan.make(passes: passes, region: region, rowCount: rowCount,
                         cellHeightPx: 20, widthPx: 500, heightPx: rowCount * 20)
}

private func area(_ r: HScrollRectPx) -> Int {
    r.isEmpty ? 0 : (r.x1 - r.x0) * (r.y1 - r.y0)
}

private func overlap(_ a: HScrollRectPx, _ b: HScrollRectPx) -> Bool {
    !a.isEmpty && !b.isEmpty && a.x0 < b.x1 && b.x0 < a.x1 && a.y0 < b.y1 && b.y0 < a.y1
}

private func verifyHScrollDrawPlan() {
    // At rest, and within half a pixel of it, the grid is drawn as always.
    let rest = HScrollPasses(newDxPx: 0, newClipX0Px: 40, newClipX1Px: 440, oldSlot: -1,
                             oldDxPx: 0, oldClipX0Px: 440, oldClipX1Px: 440)
    expectTrue(hscrollPlan(rest) == nil, "no plan at rest")

    // 'leftcol' grew by 3: the new rows start 30 px right of home and the
    // kept frame fills the strip at the left edge where it was drawn.
    let left = HScrollPasses(newDxPx: 30, newClipX0Px: 70, newClipX1Px: 440, oldSlot: 0,
                             oldDxPx: 0, oldClipX0Px: 40, oldClipX1Px: 70)
    guard let p = hscrollPlan(left) else {
        expectTrue(false, "a moving ease has a plan")
        return
    }
    expectTrue(p.regionRows == 1..<21, "region rows")
    expectTrue(p.textArea == HScrollRectPx(x0: 40, y0: 20, x1: 440, y1: 420), "text area")
    expectTrue(p.above == HScrollRectPx(x0: 0, y0: 0, x1: 500, y1: 20), "rows above stay")
    expectTrue(p.below == HScrollRectPx(x0: 0, y0: 420, x1: 500, y1: 480), "rows below stay")
    expectTrue(p.gutter == HScrollRectPx(x0: 0, y0: 20, x1: 40, y1: 420), "the gutter stays")
    expectTrue(p.trailing == HScrollRectPx(x0: 440, y0: 20, x1: 500, y1: 420), "columns right of the text stay")
    expectTrue(p.newClip == HScrollRectPx(x0: 70, y0: 20, x1: 440, y1: 420), "new clip")
    expectTrue(p.oldClip == HScrollRectPx(x0: 40, y0: 20, x1: 70, y1: 420), "old clip")
    expectTrue(p.newDxPx == 30 && p.oldDxPx == 0 && p.oldSlot == 0, "translations and slot")
    expectTrue(p.aboveRows == 0..<1, "rows drawn above")
    expectTrue(p.belowRows(rowCount: 24) == 20..<24, "rows drawn below include the last region row")

    // The six rects tile the grid: no pass paints over another, and nothing
    // is left out.
    let rects = [p.above, p.below, p.gutter, p.trailing, p.newClip, p.oldClip]
    for i in rects.indices {
        for j in rects.indices where j > i {
            expectTrue(!overlap(rects[i], rects[j]), "plan rects \(i) and \(j) overlap")
        }
    }
    expectTrue(rects.reduce(0) { $0 + area($1) } == 500 * 480, "the plan covers the grid")

    // The other way the strip opens at the right edge.
    let right = HScrollPasses(newDxPx: -20, newClipX0Px: 40, newClipX1Px: 420, oldSlot: 1,
                              oldDxPx: 0, oldClipX0Px: 420, oldClipX1Px: 440)
    if let q = hscrollPlan(right) {
        expectTrue(q.newClip == HScrollRectPx(x0: 40, y0: 20, x1: 420, y1: 420), "new clip, shift right")
        expectTrue(q.oldClip == HScrollRectPx(x0: 420, y0: 20, x1: 440, y1: 420), "old clip, shift right")
        expectTrue(q.oldSlot == 1, "the pass names its slot")
    } else {
        expectTrue(false, "a shift right has a plan")
    }

    // Nothing kept: the strip is left to the background.
    let uncovered = HScrollPasses(newDxPx: 60, newClipX0Px: 100, newClipX1Px: 440, oldSlot: -1,
                                  oldDxPx: 0, oldClipX0Px: 40, oldClipX1Px: 100)
    expectTrue(hscrollPlan(uncovered)?.oldClip.isEmpty == true, "no old pass without a kept frame")

    // A kept frame that does not reach across the strip covers what it can:
    // its text columns translated by 10 px start at x 50, and its gutter
    // must not show in [40, 50).
    let short = HScrollPasses(newDxPx: 30, newClipX0Px: 70, newClipX1Px: 440, oldSlot: 0,
                              oldDxPx: 10, oldClipX0Px: 40, oldClipX1Px: 70)
    expectTrue(hscrollPlan(short)?.oldClip == HScrollRectPx(x0: 50, y0: 20, x1: 70, y1: 420),
               "a short kept frame is cut to its own text columns")
    let shortRight = HScrollPasses(newDxPx: -30, newClipX0Px: 40, newClipX1Px: 410, oldSlot: 0,
                                   oldDxPx: -10, oldClipX0Px: 410, oldClipX1Px: 440)
    expectTrue(hscrollPlan(shortRight)?.oldClip == HScrollRectPx(x0: 410, y0: 20, x1: 430, y1: 420),
               "a short kept frame at the right edge")

    // The region is cut to the rows the grid has; none of them is no plan.
    expectTrue(hscrollPlan(left, rowCount: 10)?.regionRows == 1..<10, "region cut to the grid's rows")
    expectTrue(hscrollPlan(left, rowCount: 10)?.below.isEmpty == true, "no rows below a region reaching the last row")
    expectTrue(hscrollPlan(left, rowCount: 10)?.belowRows(rowCount: 10) == 9..<10, "the last row still draws its margin")
    expectTrue(hscrollPlan(left, rowCount: 1) == nil, "a region past the grid's rows has no plan")
    expectTrue(hscrollPlan(left, region: HScrollRegion(row: 0, rows: 24, col: 4, cols: 40))?.above.isEmpty == true,
               "a region from row 0 has nothing above")
    expectTrue(HScrollDrawPlan.make(passes: left, region: hscrollRegion, rowCount: 24,
                                    cellHeightPx: 0, widthPx: 500, heightPx: 480) == nil,
               "no plan without a cell height")

    // The cursor moves with the text only inside the text area.
    expectTrue(p.carriesCursor(xPx: 40, yPx: 20), "first text cell carries the cursor")
    expectTrue(p.carriesCursor(xPx: 430, yPx: 400), "last text cell carries the cursor")
    expectTrue(!p.carriesCursor(xPx: 30, yPx: 20), "the gutter does not")
    expectTrue(!p.carriesCursor(xPx: 440, yPx: 20), "right of the text does not")
    expectTrue(!p.carriesCursor(xPx: 40, yPx: 0), "a row above does not")
    expectTrue(!p.carriesCursor(xPx: 40, yPx: 420), "a row below does not")
}

private func verifyHScrollScissor() {
    let base = MTLScissorRect(x: 100, y: 50, width: 500, height: 480)
    func same(_ a: MTLScissorRect?, _ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Bool {
        guard let a else { return false }
        return a.x == x && a.y == y && a.width == w && a.height == h
    }
    expectTrue(same(hscrollScissor(HScrollRectPx(x0: 40, y0: 20, x1: 70, y1: 420),
                                   originXPx: 100, originYPx: 50, within: base), 140, 70, 30, 400),
               "a rect inside the grid lands at the grid's origin")
    expectTrue(same(hscrollScissor(HScrollRectPx(x0: -20, y0: -10, x1: 600, y1: 900),
                                   originXPx: 100, originYPx: 50, within: base), 100, 50, 500, 480),
               "a rect past the grid is cut to the base clip")
    expectTrue(hscrollScissor(HScrollRectPx(x0: 500, y0: 0, x1: 520, y1: 480),
                              originXPx: 100, originYPx: 50, within: base) == nil,
               "a rect touching the base clip's edge from outside is nothing")
    expectTrue(hscrollScissor(.empty, originXPx: 100, originYPx: 50, within: base) == nil,
               "an empty rect is nothing")
}

/// A capture never lands in a frame a slot holds, and a frame a slot gave
/// up is not written again until every other free frame has been.
private func verifyHScrollKeptFrames() {
    let frames = HScrollKeptFrames()
    expectTrue(frames.frame(slot: 0) == nil && frames.frame(slot: 1) == nil, "a new grid keeps nothing")
    expectTrue(frames.frame(slot: -1) == nil && frames.frame(slot: 2) == nil, "no frame outside the slots")

    let a = frames.take(slot: 0)
    expectTrue(frames.frame(slot: 0) === a, "the slot holds what it took")
    let b = frames.take(slot: 1)
    expectTrue(a !== b, "two slots hold two frames")

    // Slot 0 gives `a` up; the captures that follow must not reach it before
    // the ring's other free frames.
    var taken: [HScrollKeptFrame] = []
    var reusedAfter = -1
    for i in 0..<HScrollKeptFrames.ringSize * 3 {
        let next = frames.take(slot: 0)
        expectTrue(next !== frames.frame(slot: 1), "a capture never takes the other slot's frame")
        if let last = taken.last { expectTrue(next !== last, "a capture never takes the frame it replaces") }
        if next === a, reusedAfter < 0 { reusedAfter = i }
        taken.append(next)
    }
    expectTrue(reusedAfter == HScrollKeptFrames.ringSize - HScrollKeptFrames.slotCount,
               "a released frame comes back after the other free frames, got \(reusedAfter)")

    frames.releaseAll()
    expectTrue(frames.frame(slot: 0) == nil && frames.frame(slot: 1) == nil, "released slots hold nothing")
    frames.release(slot: 0)
    expectTrue(frames.frame(slot: 0) == nil, "releasing an empty slot is harmless")
}

@main
struct ScrollAdjustedRowTests {
    static func main() {
        verifyHScrollCommitAction()

        verifyHScrollDrawPlan()

        verifyHScrollScissor()

        verifyHScrollKeptFrames()

        verifySplitPointerCell()

        verifyPointerShape()

        verifyHorizontalScrollEvents()

        verifyDisplacedFollowerHit()

        if failures == 0 {
            print("ScrollAdjustedRowTests: all checks passed")
        } else {
            print("ScrollAdjustedRowTests: \(failures) failure(s)")
            exit(1)
        }
    }
}
