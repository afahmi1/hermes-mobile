import SwiftUI
import UIKit

/// The chat transcript's own layout: one column of rows, each as tall as it measured, in a UICollectionView.
///
/// Why not SwiftUI's `LazyVStack`: rows it has not drawn get an estimated height, and a row that was drawn can change
/// height later (a photo arriving, a reply replaced by its stored copy). The lazy stack moved everything on screen by
/// that change, and when its estimated content size shrank under the offset UIKit pulled the list back mid-flick
/// (the gate logged 4,591 pt in one frame on origin/main, see docs/scroll-diagnosis.md). Thirteen rounds of
/// compensating scrolls ran a frame late and only while no finger was down.
///
/// Here every height change goes through `invalidationContext(forPreferredLayoutAttributes:)`, which moves the offset
/// by the same amount in the same layout pass when the change is above what the reader is looking at. The frame that
/// reaches the screen already has both, so nothing on screen moves. While following the newest message the end of
/// the content is held on the bottom edge instead.
@MainActor
final class TranscriptLayout: UICollectionViewLayout {
    /// Row ids, oldest first. Set by `TranscriptController` before it tells the collection view.
    var ids: [String] = []
    /// Measured heights by row id and width. A row measured once keeps its height as its estimate after it scrolls
    /// away, so coming back to it changes nothing.
    private var heights: [String: CGFloat] = [:]
    private var heightsWidth: CGFloat = 0
    private(set) var frames: [CGRect] = []
    var spacing: CGFloat = HMDesign.medium
    var padTop: CGFloat = 12
    var padBottom: CGFloat = 4
    static let estimate: CGFloat = 120
    /// The list is following the newest message: keep the end of the content on the bottom edge.
    var pinsEnd = true
    /// Rows that never hold the reader's place (the Load earlier button, the background-task cards).
    var unanchored: Set<String> = []
    private var contentHeight: CGFloat = 0

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: contentHeight)
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        let width = cv.bounds.width
        if abs(width - heightsWidth) > 0.5 { heights.removeAll(); heightsWidth = width }
        var y = padTop
        frames.removeAll(keepingCapacity: true)
        for (n, id) in ids.enumerated() {
            if n > 0 { y += spacing }
            let h = heights[id] ?? Self.estimate
            frames.append(CGRect(x: 0, y: y, width: width, height: h))
            y += h
        }
        contentHeight = y + padBottom
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !frames.isEmpty else { return [] }
        var out: [UICollectionViewLayoutAttributes] = []
        var i = firstIndex(atOrBelow: rect.minY)
        while i < frames.count, frames[i].minY <= rect.maxY {
            if frames[i].maxY >= rect.minY { out.append(attributes(i)) }
            i += 1
        }
        return out
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        frames.indices.contains(indexPath.item) ? attributes(indexPath.item) : nil
    }

    private func attributes(_ i: Int) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: i, section: 0))
        a.frame = frames[i]
        return a
    }

    /// The first row whose bottom is below `y` (binary search; rows are in order).
    func firstIndex(atOrBelow y: CGFloat) -> Int { TranscriptMath.firstIndex(frames, atOrBelow: y) }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        abs(newBounds.width - (collectionView?.bounds.width ?? 0)) > 0.5
    }

    // MARK: Self-sizing

    override func shouldInvalidateLayout(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                         withOriginalAttributes original: UICollectionViewLayoutAttributes) -> Bool {
        abs(preferred.size.height - original.size.height) > 0.25
    }

    override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                      withOriginalAttributes original: UICollectionViewLayoutAttributes)
        -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
        let i = original.indexPath.item
        guard ids.indices.contains(i), frames.indices.contains(i), let cv = collectionView else { return context }
        let delta = preferred.size.height - frames[i].height
        let adjust = offsetAdjustment(resizing: i, by: delta, in: cv)
        heights[ids[i]] = preferred.size.height
        // Keep the frames current, so another row resizing in this same pass reads where things are now.
        frames[i].size.height += delta
        for j in (i + 1)..<frames.count { frames[j].origin.y += delta }
        contentHeight += delta
        context.contentSizeAdjustment = CGSize(width: 0, height: delta)
        context.contentOffsetAdjustment = CGPoint(x: 0, y: adjust)
        return context
    }

    /// How far to move the offset so that a row changing height by `delta` moves nothing on screen.
    func offsetAdjustment(resizing i: Int, by delta: CGFloat, in cv: UIScrollView) -> CGFloat {
        let inset = cv.adjustedContentInset
        let top = cv.contentOffset.y + inset.top
        if pinsEnd {
            let end = max(-inset.top, contentHeight + inset.bottom - cv.bounds.height)
            let moved = max(-inset.top, contentHeight + delta + inset.bottom - cv.bounds.height)
            return moved - end
        }
        return TranscriptMath.adjustment(row: frames[i], delta: delta, top: top,
                                         band: cv.bounds.height - inset.top - inset.bottom)
    }

    /// The row holding the reader's place: the first row (not the button or footer) that reaches below the top of the
    /// visible band, and the edge of it to keep still.
    func anchor(in cv: UIScrollView) -> TranscriptAnchor? {
        let inset = cv.adjustedContentInset
        let unanchored = unanchored
        let ids = ids
        guard let a = TranscriptMath.anchor(frames, top: cv.contentOffset.y + inset.top,
                                            band: cv.bounds.height - inset.top - inset.bottom,
                                            skip: { ids.indices.contains($0) && unanchored.contains(ids[$0]) }),
              ids.indices.contains(a.index) else { return nil }
        return TranscriptAnchor(id: ids[a.index], bottomEdge: a.bottomEdge, y: a.y)
    }

    /// The offset that puts `anchor` back where it was, or nil when its row is gone.
    func offset(restoring anchor: TranscriptAnchor, in cv: UIScrollView) -> CGFloat? {
        guard let i = ids.firstIndex(of: anchor.id), frames.indices.contains(i) else { return nil }
        let edge = anchor.bottomEdge ? frames[i].maxY : frames[i].minY
        return edge - anchor.y - cv.adjustedContentInset.top
    }

    /// The UIKit offset that rests the end of the content on the bottom edge of the band.
    func endOffset(in cv: UIScrollView) -> CGFloat {
        let inset = cv.adjustedContentInset
        return ChatLanding.endOffset(content: contentHeight, bounds: cv.bounds.height, insetTop: inset.top,
                                     insetBottom: inset.bottom)
    }

    func frame(of id: String) -> CGRect? {
        ids.firstIndex(of: id).flatMap { frames.indices.contains($0) ? frames[$0] : nil }
    }
}

/// One edge of one row and its distance below the top of the visible band.
struct TranscriptAnchor: Equatable {
    let id: String
    let bottomEdge: Bool
    let y: CGFloat
}
