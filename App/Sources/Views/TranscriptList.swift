import SwiftUI
import UIKit

/// Drives the transcript: SwiftUI rows in, the reader's place and follow state out. Owned by the chat screen.
///
/// Every programmatic scroll left here maps to something the person asked for (docs/scroll-diagnosis.md):
/// opening the chat (`land`), Latest (`scrollToEnd`), a pin or Find hit (`reveal`), and keeping the newest message
/// on the bottom edge while following. Rows changing height never move what is on screen (`holdPlace`).
@MainActor
final class TranscriptController: NSObject, UICollectionViewDataSource, UICollectionViewDelegate,
                                  UIGestureRecognizerDelegate {
    let layout = TranscriptLayout()
    private(set) lazy var collectionView: TranscriptCollectionView = {
        let cv = TranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
        cv.owner = self
        cv.backgroundColor = .clear
        cv.contentInsetAdjustmentBehavior = .never
        cv.alwaysBounceVertical = true
        cv.keyboardDismissMode = .interactive
        cv.isPrefetchingEnabled = false
        cv.selfSizingInvalidation = .enabled
        cv.dataSource = self
        cv.delegate = self
        cv.register(TranscriptCell.self, forCellWithReuseIdentifier: TranscriptCell.reuse)
        let sideways = UIPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
        sideways.delegate = self
        sideways.cancelsTouchesInView = false
        cv.addGestureRecognizer(sideways)
        return cv
    }()

    private(set) var ids: [String] = []
    private var row: (String) -> AnyView = { _ in AnyView(EmptyView()) }
    private var environment: EnvironmentValues?

    /// The chat's follow state (`TimelineFollow`): only `.following` holds the end on the bottom edge.
    private var follow: TimelineFollow = .following { didSet { layout.pinsEnd = following } }
    var following: Bool { follow == .following }

    func readHistory() { follow = follow.applying(.read) }
    /// Further than `awayThreshold` above the end (drives the Latest button). Called only when it flips.
    var onAway: ((Bool) -> Void)?
    var onLanded: (() -> Void)?
    /// Swipe left to see times (true while the finger holds the list to the left).
    var onSideways: ((Bool) -> Void)?
    var awayThreshold: CGFloat = 280
    private var away = false
    private(set) var landed = false
    private var landingPasses = 0
    private var navigationStart: CGFloat?
    private var sideways = false
    /// Inside `update`: the update holds the place itself, with the anchor from before the rows changed.
    private var updating = false
    /// Latest's animated move is running: following must not cut it short.
    private var animating = false

    /// A finger on the list, or a flick still moving it.
    var touching: Bool { collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating }

    // MARK: Rows in

    func update(ids newIDs: [String], unanchored: Set<String>, environment: EnvironmentValues,
                row: @escaping (String) -> AnyView) {
        self.row = row
        self.environment = environment
        layout.unanchored = unanchored
        let cv = collectionView
        if newIDs != ids {
            let place = layout.anchor(in: cv)
            let old = ids
            ids = newIDs
            updating = true
            defer { updating = false }
            if cv.window == nil || old.isEmpty || newIDs.isEmpty {
                layout.ids = newIDs
                cv.reloadData()
            } else {
                let diff = newIDs.difference(from: old)
                UIView.performWithoutAnimation {
                    cv.performBatchUpdates {
                        layout.ids = newIDs
                        var removed: [IndexPath] = [], inserted: [IndexPath] = []
                        for change in diff {
                            switch change {
                            case .remove(let offset, _, _): removed.append(IndexPath(item: offset, section: 0))
                            case .insert(let offset, _, _): inserted.append(IndexPath(item: offset, section: 0))
                            }
                        }
                        cv.deleteItems(at: removed)
                        cv.insertItems(at: inserted)
                    }
                }
            }
            reconfigureVisible()
            guard landed else { return }
            cv.layoutIfNeeded()
            if following && !touching || place == nil { pinEnd() } else if let place { hold(place) }
            cv.layoutIfNeeded()
            if following && !touching { pinEnd() } else if let place { hold(place) }
        } else {
            reconfigureVisible()
        }
    }

    private func reconfigureVisible() {
        for case let cell as TranscriptCell in collectionView.visibleCells {
            guard let path = collectionView.indexPath(for: cell), ids.indices.contains(path.item) else { continue }
            configure(cell, id: ids[path.item])
        }
    }

    private func configure(_ cell: TranscriptCell, id: String) {
        let view = row(id)
        let env = environment
        cell.contentConfiguration = UIHostingConfiguration {
            if let env { view.environment(\.self, env).id(id) } else { view.id(id) }
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
        #if DEBUG
        cell.rowID = id
        #endif
    }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { ids.count }

    func collectionView(_ cv: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TranscriptCell.reuse, for: path) as! TranscriptCell
        if ids.indices.contains(path.item) { configure(cell, id: ids[path.item]) }
        return cell
    }

    // MARK: Holding the place

    /// Called around every layout pass of the collection view: whatever changed height in that pass, the row the
    /// reader was looking at ends where it was, or the end stays on the bottom edge while following. Runs in the
    /// same pass, before the frame is drawn, so the change and the correction reach the screen together.
    func holdPlace(from place: TranscriptAnchor?) {
        let cv = collectionView
        if !landed {
            guard !ids.isEmpty, cv.bounds.height > 0, cv.window != nil else { return }
            if following { pinEnd() }
            landingPasses += 1
            if !following || landingPasses > 8 || abs(cv.contentOffset.y - layout.endOffset(in: cv)) <= 0.25 && landingPasses > 1 {
                landed = true
                ScrollDiagnostics.shared.moved(.land, touching: false)
                DispatchQueue.main.async { [weak self] in self?.didLand() }
            }
            return
        }
        if updating || animating { return }
        if following, !touching { pinEnd(); return }
        if let place { hold(place) }
    }

    private func hold(_ place: TranscriptAnchor) {
        let cv = collectionView
        guard let target = layout.offset(restoring: place, in: cv) else {
            ScrollDiagnostics.shared.anchorLost()
            return
        }
        let distance = abs(target - cv.contentOffset.y)
        guard distance > 0.25 else { return }
        holdAnchor(cv, to: target)
        if distance > 2 { ScrollDiagnostics.shared.caughtShift(points: Double(distance)) }
    }

    /// Separate so the scroll probe can tell a hold (layout compensation) from a scroll.
    private func holdAnchor(_ cv: UICollectionView, to y: CGFloat) {
        cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: y)
    }

    private func pinEnd() {
        let cv = collectionView
        let end = layout.endOffset(in: cv)
        if abs(cv.contentOffset.y - end) > 0.25 { holdAnchor(cv, to: end) }
    }

    /// Captured before each layout pass (see `TranscriptCollectionView`).
    func place() -> TranscriptAnchor? {
        guard landed, !updating, !(following && !touching) else { return nil }
        return layout.anchor(in: collectionView)
    }

    // MARK: Moves the person asked for

    /// Opening the chat landed on the end with the rows there measured: show the list.
    private func didLand() {
        reportAway()
        #if DEBUG
        ScrollProbe.shared.note("landed")
        #endif
        onLanded?()
    }

    /// Latest: an animated move to the end (it also stops a flick), then following holds it there.
    func scrollToEnd(animated: Bool) {
        let cv = collectionView
        follow = follow.applying(.follow)
        ScrollDiagnostics.shared.moved(.jump, touching: touching)
        cv.layoutIfNeeded()
        let end = layout.endOffset(in: cv)
        if animated, abs(end - cv.contentOffset.y) > 1 {
            animating = true
            cv.setContentOffset(CGPoint(x: 0, y: end), animated: true)
        } else {
            if #available(iOS 17.4, *) { cv.stopScrollingAndZooming() }
            pinEnd()
            reportAway()
        }
    }

    /// A pin or a Find hit: the row's center on the middle of the band (or its top on the top edge), measured first.
    func reveal(_ id: String, center: Bool) {
        let cv = collectionView
        guard layout.frame(of: id) != nil else { return }
        if cv.isDecelerating || cv.isDragging, #available(iOS 17.4, *) { cv.stopScrollingAndZooming() }
        readHistory()
        ScrollDiagnostics.shared.moved(.reveal, touching: touching)
        for _ in 0..<3 {
            guard let frame = layout.frame(of: id) else { return }
            let inset = cv.adjustedContentInset
            let band = cv.bounds.height - inset.top - inset.bottom
            var y = center ? frame.midY - inset.top - band / 2 : frame.minY - inset.top - 8
            y = min(max(y, -inset.top), layout.endOffset(in: cv))
            if abs(y - cv.contentOffset.y) <= 0.5 { break }
            cv.contentOffset = CGPoint(x: 0, y: y)
            cv.layoutIfNeeded()
        }
        reportAway()
    }

    // MARK: Scroll view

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
        if following { pinEnd() }
        reportAway()
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { finishNavigation() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { reportAway() }

    private func finishNavigation() {
        let cv = collectionView
        if let start = navigationStart, abs(cv.contentOffset.y - start) > 8 { ScrollDiagnostics.shared.gesture() }
        navigationStart = nil
        let gap = layout.endOffset(in: cv) - cv.contentOffset.y
        follow = follow.applying(.finishNavigation(atEnd: gap <= 1))
        reportAway()
    }

    private func reportAway() {
        let gap = layout.endOffset(in: collectionView) - collectionView.contentOffset.y
        let far = gap > awayThreshold
        if far != away { away = far; onAway?(far) }
    }

    // MARK: Swipe left for times

    @objc private func swiped(_ pan: UIPanGestureRecognizer) {
        let t = pan.translation(in: collectionView)
        let left = pan.state == .changed && t.x < -40 && abs(t.x) > abs(t.y) * 1.5 && !SidewaysScroll.active
        if left != sideways { sideways = left; onSideways?(left) }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Holds the reader's place across its own layout passes (see `TranscriptController.holdPlace`).
final class TranscriptCollectionView: UICollectionView {
    weak var owner: TranscriptController?

    override func layoutSubviews() {
        let place = owner?.place()
        super.layoutSubviews()
        owner?.holdPlace(from: place)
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
    #if DEBUG
    var rowID = ""
    #endif

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes)
        -> UICollectionViewLayoutAttributes {
        let fitted = attributes.copy() as! UICollectionViewLayoutAttributes
        let size = contentView.systemLayoutSizeFitting(CGSize(width: attributes.size.width, height: 0),
                                                       withHorizontalFittingPriority: .required,
                                                       verticalFittingPriority: .fittingSizeLevel)
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
        fitted.size.height = max(1, (size.height * scale).rounded(.up) / scale)
        return fitted
    }
}

/// The transcript inside SwiftUI: rows are built by the chat screen, insets come from its safe area (the bars, the
/// pinned bar, the message box and the keyboard), and the collection view scrolls under all of them.
struct TranscriptList: UIViewRepresentable {
    let controller: TranscriptController
    let ids: [String]
    var unanchored: Set<String> = []
    let insets: EdgeInsets
    let row: (String) -> AnyView

    func makeUIView(context: Context) -> TranscriptCollectionView { controller.collectionView }

    func updateUIView(_ cv: TranscriptCollectionView, context: Context) {
        let inset = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        if cv.contentInset != inset {
            let place = controller.place()
            cv.contentInset = inset
            cv.verticalScrollIndicatorInsets = inset
            cv.layoutIfNeeded()
            controller.holdPlace(from: place)
        }
        controller.update(ids: ids, unanchored: unanchored, environment: context.environment, row: row)
    }
}
