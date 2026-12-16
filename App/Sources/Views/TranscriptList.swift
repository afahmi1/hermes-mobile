import SwiftUI
import UIKit

/// The cells host SwiftUI. Only this controller and its layout own transcript geometry.
@MainActor
final class TranscriptController: NSObject, UICollectionViewDataSource, UICollectionViewDelegate,
                                  UIGestureRecognizerDelegate {
    private let layout = TranscriptLayout()
    private let sizing = UIHostingController(rootView: AnyView(EmptyView()))
    private(set) lazy var collectionView: TranscriptCollectionView = {
        let cv = TranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
        cv.owner = self
        cv.backgroundColor = .clear
        cv.contentInsetAdjustmentBehavior = .never
        cv.alwaysBounceVertical = true
        cv.keyboardDismissMode = .interactive
        cv.isPrefetchingEnabled = false
        cv.selfSizingInvalidation = .disabled
        cv.dataSource = self
        cv.delegate = self
        cv.register(TranscriptCell.self, forCellWithReuseIdentifier: TranscriptCell.reuse)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        cv.addGestureRecognizer(pan)
        return cv
    }()

    var ids: [String] { layout.ids }
    private var row: (String) -> AnyView = { _ in AnyView(EmptyView()) }
    private var environment: EnvironmentValues?
    private var unanchored: Set<String> = []
    private var follow: TimelineFollow = .following
    var following: Bool { follow == .following }
    var onAway: ((Bool) -> Void)?
    var onLanded: (() -> Void)?
    var onSideways: ((Bool) -> Void)?
    private var away = false
    private(set) var landed = false
    private var layoutWidth: CGFloat = 0
    private var navigationStart: CGFloat?
    private var sideways = false
    private var applying = false
    private var animating = false
    private var reportedSizes: [String: CGFloat] = [:]
    private var previousInsets = UIEdgeInsets.zero
    private var previousHeight: CGFloat = 0
    private var pendingRows: (ids: [String], view: (String) -> AnyView)?
    private var pendingJump: Jump?
    private var lastOffset: CGFloat?

    private enum Jump {
        case end(animated: Bool)
        case row(String, center: Bool)
    }

    private var touching: Bool {
        let cv = collectionView
        return cv.isTracking || cv.isDragging || cv.isDecelerating
    }

    func readHistory() { follow = follow.applying(.read) }

    func update(ids newIDs: [String], unanchored: Set<String>, environment: EnvironmentValues,
                row: @escaping (String) -> AnyView) {
        self.environment = environment
        self.unanchored = unanchored
        if newIDs == ids {
            pendingRows = nil
            self.row = row
            reconfigureVisible()
        } else {
            pendingRows = (newIDs, row)
        }
        collectionView.setNeedsLayout()
    }

    private func reconfigureVisible() {
        for case let cell as TranscriptCell in collectionView.visibleCells {
            guard let id = cell.rowID, layout.frame(of: id) != nil else { continue }
            configure(cell, id: id)
        }
    }

    private func hostedRow(_ id: String) -> AnyView {
        let view = row(id).fixedSize(horizontal: false, vertical: true).id(id)
        guard let environment else { return AnyView(view) }
        return AnyView(view.environment(\.self, environment))
    }

    private func configure(_ cell: TranscriptCell, id: String) {
        cell.rowID = id
        cell.contentView.clipsToBounds = true
        let view = hostedRow(id)
        cell.contentConfiguration = UIHostingConfiguration {
            view.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak self, weak cell] height in
                guard let self, cell?.rowID == id else { return }
                let measured = self.rounded(height)
                if let current = self.layout.frame(of: id), abs(current.height - measured) > 0.5 {
                    self.reportedSizes[id] = measured
                    self.collectionView.setNeedsLayout()
                } else {
                    self.reportedSizes[id] = nil
                }
            }
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
    }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { ids.count }

    func collectionView(_ cv: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TranscriptCell.reuse, for: path) as! TranscriptCell
        if ids.indices.contains(path.item) { configure(cell, id: ids[path.item]) }
        return cell
    }

    // MARK: Geometry transaction

    private func rounded(_ h: CGFloat) -> CGFloat {
        let scale = max(1, collectionView.traitCollection.displayScale)
        return max(1, (h * scale).rounded(.up) / scale)
    }

    /// Measure past the visible band before those rows can enter it. No hosted row outside the reuse window
    /// is retained. Fill the margin again only if a shorter measurement exposed another estimated row.
    private func measure(around target: () -> CGFloat) -> Bool {
        let cv = collectionView
        var changed = false
        while !ids.isEmpty {
            let y = target()
            let low = y - cv.bounds.height * 2
            let high = y + cv.bounds.height * 2
            var i = TranscriptMath.firstIndex(layout.frames, atOrBelow: low)
            var sizes: [String: CGFloat] = [:]
            while ids.indices.contains(i), layout.frames[i].minY < high {
                let id = ids[i]
                if !layout.measured(id) {
                    sizing.rootView = hostedRow(id)
                    sizes[id] = rounded(sizing.sizeThatFits(in: CGSize(width: layoutWidth, height: .greatestFiniteMagnitude)).height)
                }
                i += 1
            }
            if sizes.isEmpty { break }
            changed = layout.applyHeights(sizes) || changed
        }
        return changed
    }

    /// Publishes new frames, the content size and any coordinate rebase before laying out cells.
    /// Existing rows do not reflow under a finger. Those height changes wait for the gesture to finish.
    func prepareFrame() {
        let cv = collectionView
        guard !applying, cv.bounds.width > 0, cv.bounds.height > 0 else { return }
        applying = true
        defer { applying = false }

        let active = touching
        let oldY = cv.contentOffset.y
        let oldHeight = layout.contentHeight
        let oldIDs = ids
        let newRows = active ? nil : pendingRows
        let newIDs = newRows?.ids
        if let newRows {
            pendingRows = nil
            row = newRows.view
        }
        let widthChanged = abs(layoutWidth - cv.bounds.width) > 0.25
        let viewportChanged = cv.adjustedContentInset != previousInsets || cv.bounds.height != previousHeight
        previousInsets = cv.adjustedContentInset
        previousHeight = cv.bounds.height
        let pin = following && !active && !animating
        let anchor = pin ? nil : layout.anchor(in: cv, retaining: newIDs.map { Set($0) }, skipping: unanchored)
        let lostAnchor = newIDs.map { new in
            !pin && layout.anchor(in: cv, skipping: unanchored).map { !new.contains($0.id) } == true
        } ?? false
        let jump = active ? nil : pendingJump
        var remap: CGFloat = 0
        var changed = newIDs != nil || widthChanged

        func restingOffset() -> CGFloat {
            if pin { return layout.endOffset(in: cv) }
            if let anchor, let y = layout.offset(for: anchor) { return y }
            return oldY
        }
        func destination(_ jump: Jump) -> CGFloat? {
            switch jump {
            case .end: return layout.endOffset(in: cv)
            case .row(let id, let center):
                guard let frame = layout.frame(of: id) else { return nil }
                let inset = cv.adjustedContentInset
                let band = cv.bounds.height - inset.top - inset.bottom
                let y = center ? frame.midY - inset.top - band / 2 : frame.minY - inset.top - 8
                return layout.clamp(y, in: cv)
            }
        }
        func geometry() {
            if changed {
                layoutWidth = cv.bounds.width
                layout.setRows(newIDs ?? oldIDs, width: layoutWidth)
            }
            if !active, !reportedSizes.isEmpty {
                let updates = reportedSizes
                reportedSizes.removeAll(keepingCapacity: true)
                if !widthChanged { changed = layout.applyHeights(updates) || changed }
            }
            changed = measure { jump.flatMap(destination) ?? restingOffset() } || changed
            let resting = restingOffset()
            let target = active ? resting : layout.clamp(resting, in: cv)
            if changed || viewportChanged || (pin && abs(target - oldY) > 0.25) {
                remap = target - oldY
                layout.holdAnchor(offsetAdjustment: remap, sizeAdjustment: layout.contentHeight - oldHeight)
            }
        }

        if let newIDs, !oldIDs.isEmpty, cv.window != nil {
            let difference = newIDs.difference(from: oldIDs)
            UIView.performWithoutAnimation {
                cv.performBatchUpdates {
                    geometry()
                    var inserted: [IndexPath] = [], removed: [IndexPath] = []
                    for change in difference {
                        switch change {
                        case .insert(let at, _, _): inserted.append(IndexPath(item: at, section: 0))
                        case .remove(let at, _, _): removed.append(IndexPath(item: at, section: 0))
                        }
                    }
                    cv.deleteItems(at: removed)
                    cv.insertItems(at: inserted)
                }
            }
            reconfigureVisible()
        } else {
            geometry()
            if newIDs != nil { cv.reloadData() }
        }
        if let jump, let y = destination(jump) {
            pendingJump = nil
            let move: ScrollDiagnostics.Move
            let animated: Bool
            switch jump {
            case .end(let animate):
                follow = follow.applying(.follow)
                move = .jump
                // Don't animate across unmeasured history. Reduce Motion disables the short jump too.
                animated = animate && abs(y - cv.contentOffset.y) <= cv.bounds.height
            case .row:
                move = .reveal
                animated = false
            }
            if abs(y - cv.contentOffset.y) > 0.25 {
                ScrollDiagnostics.shared.moved(move, touching: touching)
                animating = animated
                cv.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
            }
        } else if anchor != nil, abs(remap) > 0.25 {
            ScrollDiagnostics.shared.rebased(by: Double(remap))
        }
        if lostAnchor { ScrollDiagnostics.shared.anchorLost() }
        lastOffset = cv.contentOffset.y
    }

    func didLayout() {
        let cv = collectionView
        guard !applying, !landed, !ids.isEmpty, cv.window != nil, !cv.visibleCells.isEmpty else { return }
        landed = true
        ScrollDiagnostics.shared.moved(.land, touching: touching)
        #if DEBUG
        ScrollProbe.shared.note("landed")
        #endif
        DispatchQueue.main.async { [weak self] in
            self?.reportAway()
            self?.onLanded?()
        }
    }

    func disconnect() {
        row = { _ in AnyView(EmptyView()) }
        pendingRows = nil
        environment = nil
        sizing.rootView = AnyView(EmptyView())
        onAway = nil
        onLanded = nil
        onSideways = nil
    }

    // MARK: Explicit navigation

    func scrollToEnd(animated: Bool) { request(.end(animated: animated)) }

    func reveal(_ id: String, center: Bool) {
        readHistory()
        request(.row(id, center: center))
    }

    private func request(_ jump: Jump) {
        let cv = collectionView
        pendingJump = jump
        if !cv.isTracking, !cv.isDragging, (cv.isDecelerating || animating), #available(iOS 17.4, *) {
            cv.stopScrollingAndZooming()
        }
        animating = false
        cv.setNeedsLayout()
        cv.layoutIfNeeded()
    }

    // MARK: Gesture and follow state

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if navigationStart == nil { navigationStart = scrollView.contentOffset.y }
        animating = false
        follow = follow.applying(.navigate)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishNavigation() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishNavigation() }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        animating = false
        collectionView.setNeedsLayout()
        reportAway()
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { finishNavigation() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !applying else { return }
        let y = scrollView.contentOffset.y
        if let lastOffset {
            ScrollDiagnostics.shared.step(offsetChange: Double(y - lastOffset), reading: follow == .reading,
                                          touching: touching || animating)
        }
        lastOffset = y
        reportAway()
    }

    private func finishNavigation() {
        let cv = collectionView
        if let start = navigationStart, abs(cv.contentOffset.y - start) > 8 { ScrollDiagnostics.shared.gesture() }
        navigationStart = nil
        let atEnd = layout.endOffset(in: cv) - cv.contentOffset.y <= 1
        follow = follow.applying(.finishNavigation(atEnd: atEnd))
        cv.setNeedsLayout()
        reportAway()
    }

    private func reportAway() {
        let far = layout.endOffset(in: collectionView) - collectionView.contentOffset.y > 280
        if far != away {
            away = far
            DispatchQueue.main.async { [weak self] in
                guard let self, self.away == far else { return }
                self.onAway?(far)
            }
        }
    }

    @objc private func swiped(_ pan: UIPanGestureRecognizer) {
        let t = pan.translation(in: collectionView)
        let left = pan.state == .changed && t.x < -40 && abs(t.x) > abs(t.y) * 1.5 && !SidewaysScroll.active
        if left != sideways { sideways = left; onSideways?(left) }
        if pan.state == .ended || pan.state == .cancelled { collectionView.setNeedsLayout() }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

final class TranscriptCollectionView: UICollectionView {
    weak var owner: TranscriptController?

    override func layoutSubviews() {
        owner?.prepareFrame()
        super.layoutSubviews()
        owner?.didLayout()
    }

    #if DEBUG
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, ScrollProbe.on else { return }
        ScrollProbe.shared.finger = { [weak self] in self?.isTracking ?? false }
        ScrollProbe.shared.following = { [weak self] in self?.owner?.following ?? false }
        ScrollProbe.shared.attach(self)
    }
    #endif
}

final class TranscriptCell: UICollectionViewCell {
    static let reuse = "row"
    var rowID: String?

    override func prepareForReuse() {
        super.prepareForReuse()
        rowID = nil
    }
}

/// The transcript sits below the bars in z-order and uses their safe area insets as its visible band.
struct TranscriptList: UIViewRepresentable {
    let controller: TranscriptController
    let ids: [String]
    var unanchored: Set<String> = []
    let insets: EdgeInsets
    let row: (String) -> AnyView

    func makeUIView(context: Context) -> TranscriptCollectionView { controller.collectionView }

    static func dismantleUIView(_ cv: TranscriptCollectionView, coordinator: ()) { cv.owner?.disconnect() }

    func updateUIView(_ cv: TranscriptCollectionView, context: Context) {
        let inset = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        if cv.contentInset != inset {
            cv.contentInset = inset
            cv.verticalScrollIndicatorInsets = inset
        }
        controller.update(ids: ids, unanchored: unanchored, environment: context.environment, row: row)
    }
}
