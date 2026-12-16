import UIKit

/// One column in content coordinates. Measuring a row changes only its own cached height.
/// A transaction publishes the new frames, size and coordinate rebase together, before UIKit lays out cells.
@MainActor
final class TranscriptLayout: UICollectionViewLayout {
    static let estimate: CGFloat = 120
    private let spacing: CGFloat = HMDesign.medium
    private let padTop: CGFloat = 12
    private let padBottom: CGFloat = 4
    private var width: CGFloat = 0
    private var heights: [String: CGFloat] = [:]
    private var indices: [String: Int] = [:]
    private(set) var ids: [String] = []
    private(set) var frames: [CGRect] = []
    private(set) var contentHeight: CGFloat = 0

    override var collectionViewContentSize: CGSize { CGSize(width: width, height: contentHeight) }
    override class var invalidationContextClass: AnyClass { TranscriptInvalidation.self }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var result: [UICollectionViewLayoutAttributes] = []
        var i = TranscriptMath.firstIndex(frames, atOrBelow: rect.minY)
        while frames.indices.contains(i), frames[i].minY <= rect.maxY {
            result.append(attributes(i))
            i += 1
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        frames.indices.contains(indexPath.item) ? attributes(indexPath.item) : nil
    }

    private func attributes(_ i: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: i, section: 0))
        attributes.frame = frames[i]
        return attributes
    }

    func frame(of id: String) -> CGRect? { indices[id].map { frames[$0] } }
    func measured(_ id: String) -> Bool { heights[id] != nil && !stale.contains(id) }

    /// Rows whose cached height may no longer match a fresh build (their host, holding what was done to the row, was
    /// let go). They keep that height until `measure` builds them again, before they can enter the visible band.
    private var stale: Set<String> = []
    func remeasure(_ id: String) { if heights[id] != nil { stale.insert(id) } }

    func setRows(_ newIDs: [String], width newWidth: CGFloat) {
        if abs(newWidth - width) > 0.25 { heights.removeAll(); stale.removeAll(); width = newWidth }
        if newIDs != ids {
            ids = newIDs
            indices = Dictionary(uniqueKeysWithValues: newIDs.enumerated().map { ($1, $0) })
            heights = heights.filter { indices[$0.key] != nil }
            stale = stale.filter { indices[$0] != nil }
        }
        arrange()
    }

    @discardableResult
    func applyHeights(_ updates: [String: CGFloat]) -> Bool {
        var changed = false
        for (id, height) in updates where indices[id] != nil {
            stale.remove(id)
            if abs((heights.updateValue(height, forKey: id) ?? Self.estimate) - height) > 0.01 {
                changed = true
            }
        }
        if changed { arrange() }
        return changed
    }

    private func arrange() {
        var y = padTop
        frames = ids.enumerated().map { i, id in
            if i > 0 { y += spacing }
            let h = heights[id] ?? Self.estimate
            defer { y += h }
            return CGRect(x: 0, y: y, width: width, height: h)
        }
        contentHeight = y + padBottom
    }

    /// The first visible message, or another visible message if a live row is being replaced.
    /// Store its top in viewport coordinates, not as a percentage of the content height.
    func anchor(in cv: UIScrollView, retaining keep: Set<String>? = nil,
                skipping skip: Set<String> = []) -> TranscriptAnchor? {
        let offset = cv.contentOffset.y
        let top = offset + cv.adjustedContentInset.top
        let first = TranscriptMath.firstIndex(frames, atOrBelow: top + 0.01)
        guard !ids.isEmpty else { return nil }
        let i = TranscriptMath.retainedIndex(count: ids.count, first: first) { i in
            !skip.contains(ids[i]) && (keep?.contains(ids[i]) ?? true)
        }
        guard let i else { return nil }
        return TranscriptAnchor(id: ids[i], screenY: frames[i].minY - offset)
    }

    func endOffset(in cv: UIScrollView) -> CGFloat {
        let inset = cv.adjustedContentInset
        return ChatLanding.endOffset(content: contentHeight, bounds: cv.bounds.height,
                                     insetTop: inset.top, insetBottom: inset.bottom)
    }

    func clamp(_ y: CGFloat, in cv: UIScrollView) -> CGFloat {
        min(max(y, -cv.adjustedContentInset.top), endOffset(in: cv))
    }

    func offset(for anchor: TranscriptAnchor) -> CGFloat? { frame(of: anchor.id).map { $0.minY - anchor.screenY } }

    /// A rebase changes the coordinate of the same point on screen. UIKit applies it to its active pan or flick too.
    func holdAnchor(offsetAdjustment: CGFloat, sizeAdjustment: CGFloat) {
        let context = TranscriptInvalidation()
        context.contentOffsetAdjustment.y = offsetAdjustment
        context.contentSizeAdjustment.height = sizeAdjustment
        invalidateLayout(with: context)
    }
}

private final class TranscriptInvalidation: UICollectionViewLayoutInvalidationContext {
    override var invalidateEverything: Bool { true }
}

struct TranscriptAnchor {
    let id: String
    let screenY: CGFloat
}
