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
        // Notes which row a tap lands in, never consuming it: that row keeps its host (`trimHosts`).
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        cv.addGestureRecognizer(tap)
        return cv
    }()

    var ids: [String] { layout.ids }
    /// Disclosure state of every row, by ID, for rows whose host was let go (`MessageRow` reads and writes it).
    let rowState = RowStateStore()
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
    /// The row a pin or Find jump put on screen. A viewport resize right after it (the Find field's keyboard) keeps
    /// that row inside the band. The person scrolling, or a jump to the end, lets it go.
    private var revealed: String?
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
            guard let host = cell.row, hosts[host.id] === host, layout.frame(of: host.id) != nil else { continue }
            configure(host)
        }
    }

    private func hostedRow(_ id: String) -> AnyView {
        let view = row(id).fixedSize(horizontal: false, vertical: true).id(id)
        guard let environment else { return AnyView(view) }
        return AnyView(view.environment(\.self, environment))
    }

    // MARK: Row hosts

    /// One hosting controller per row ID. A reload or a reused cell gets the same host back, so a row keeps its state
    /// (an expanded tool list, a loaded photo, a scroll position) while rows around it come and go.
    private var hosts: [String: RowHost] = [:]
    /// Emptied hosts of evicted rows, reused for new rows like a cell's host used to be.
    private var spare: [UIHostingController<AnyView>] = []

    private func host(for id: String) -> RowHost {
        if let host = hosts[id] { return host }
        let host = RowHost(id: id, controller: spare.popLast() ?? RowHost.makeController())
        hosts[id] = host
        return host
    }

    /// Lets a row's host go: out of its cell and its parent, its view tree dropped. A row the person changed is
    /// measured again before it can come back on screen, so a rebuild without that change cannot jump.
    private func evict(_ id: String) {
        guard let host = hosts.removeValue(forKey: id) else { return }
        host.cell?.unmount()
        host.controller.rootView = AnyView(EmptyView())
        if host.kept { layout.remeasure(id) }
        if spare.count < 8 { spare.append(host.controller) }
    }

    private func configure(_ host: RowHost) {
        let id = host.id
        let view = hostedRow(id)
        host.controller.rootView = AnyView(
            // Keep the origin at the top even when content is temporarily taller than the reserved frame.
            // A flexible frame alone grows to fit its child, and the hosting view centers that overflow.
            Color.clear.overlay(alignment: .top) {
                view.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak self, weak host] height in
                    guard let self, let host, self.hosts[id] === host else { return }
                    let measured = self.rounded(height)
                    // A host that changes its own height after its first report holds state a rebuild would lose.
                    if let last = host.height, abs(last - measured) > 0.5 { host.kept = true }
                    host.height = measured
                    if let current = self.layout.frame(of: id), abs(current.height - measured) > 0.5 {
                        self.reportedSizes[id] = measured
                        self.collectionView.setNeedsLayout()
                    } else {
                        self.reportedSizes[id] = nil
                    }
                }
            }
        )
    }

    weak var host: UIViewController?

    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt path: IndexPath) {
        if let cell = cell as? TranscriptCell, let host { cell.mount(in: host) }
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt path: IndexPath) {
        // A reload can hand this cell's host to a new cell first. Then the host stays where it is.
        (cell as? TranscriptCell)?.unmount()
    }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { ids.count }

    func collectionView(_ cv: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TranscriptCell.reuse, for: path) as! TranscriptCell
        if ids.indices.contains(path.item) {
            let host = host(for: ids[path.item])
            configure(host)
            cell.show(host)
        }
        return cell
    }

    // MARK: Geometry transaction

    private func rounded(_ h: CGFloat) -> CGFloat {
        let scale = max(1, collectionView.traitCollection.displayScale)
        return max(1, (h * scale).rounded(.up) / scale)
    }

    /// Measure past the visible band before those rows can enter it, with one offscreen sizing host. Fill the margin
    /// again only if a shorter measurement exposed another estimated row.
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
        }

        geometry()
        let resting = restingOffset()
        var target = active ? resting : layout.clamp(resting, in: cv)
        if revealed.map({ layout.frame(of: $0) == nil }) == true { revealed = nil }
        if !active, !pin, viewportChanged, let id = revealed, let frame = layout.frame(of: id) {
            // The keyboard or a bar resized the viewport right after a pin or Find reveal. The top row holds as
            // always, then the revealed row is kept inside the band: its bottom above the keyboard, its top below the
            // bars (the top wins for a row taller than the band). Plain reading never clamps: the top row crosses the
            // band's edge by definition, and a composer that grows must not move it.
            let inset = cv.adjustedContentInset
            let bandBottom = cv.bounds.height - inset.bottom
            var y = target
            if frame.maxY - y > bandBottom { y = frame.maxY - bandBottom }
            if frame.minY - y < inset.top { y = frame.minY - inset.top }
            target = layout.clamp(y, in: cv)
        }
        // Reload identity changes only. Without it the cells keep the rows they showed at their old index paths:
        // a row appended before the working row left two working rows on screen, and a new reply never got a cell.
        // A collection batch takes its own count snapshots and cannot contain a separate geometry invalidation.
        // The reload re-binds cells, not rows: every row still in the list keeps its host (`hosts`), so its state,
        // loaded photos and inner scroll positions survive it. Content updates to the same rows keep their hosts too.
        if let newIDs {
            let alive = Set(newIDs)
            for id in Array(hosts.keys) where !alive.contains(id) { evict(id) }
            cv.reloadData()
        }
        if changed || viewportChanged || (pin && abs(target - oldY) > 0.25) {
            remap = target - cv.contentOffset.y
            layout.holdAnchor(offsetAdjustment: remap, sizeAdjustment: layout.contentHeight - cv.contentSize.height)
            if active, let start = navigationStart { navigationStart = start + remap }
        }
        if let jump, let y = destination(jump) {
            pendingJump = nil
            let move: ScrollDiagnostics.Move
            let animated: Bool
            switch jump {
            case .end(let animate):
                follow = follow.applying(.follow)
                revealed = nil
                move = .jump
                // Don't animate across unmeasured history. Reduce Motion disables the short jump too.
                animated = animate && abs(y - cv.contentOffset.y) <= cv.bounds.height
            case .row(let id, _):
                revealed = id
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
        for id in Array(hosts.keys) { evict(id) }
        spare.removeAll()
        onAway = nil
        onLanded = nil
        onSideways = nil
    }

    /// Rows within a screen of the visible band keep their hosts, so a reload or a short scroll back finds them as
    /// they were. Farther rows let theirs go, except up to `keptLimit` rows the person tapped, swiped sideways or
    /// resized (nearest first): about three screens of rows plus those hold a host at any time, whatever the chat's
    /// length, which keeps memory flat in a long chat.
    func trimHosts() {
        let cv = collectionView
        guard hosts.count > cv.visibleCells.count + 4, cv.bounds.height > 0 else { return }
        let low = cv.contentOffset.y - cv.bounds.height
        let high = cv.contentOffset.y + 2 * cv.bounds.height
        var kept: [(distance: CGFloat, id: String)] = []
        for (id, host) in hosts where host.controller.parent == nil {
            guard let frame = layout.frame(of: id) else { evict(id); continue }
            let distance = max(low - frame.maxY, frame.minY - high, 0)
            if distance == 0 { continue }
            if host.kept { kept.append((distance, id)) } else { evict(id) }
        }
        guard kept.count > Self.keptLimit else { return }
        for far in kept.sorted(by: { $0.distance < $1.distance }).dropFirst(Self.keptLimit) { evict(far.id) }
    }

    /// Rows the person changed keep their hosts this far: each holds one row's view tree, a photo at most.
    /// `-HMRowKeptLimit <n>` (DEBUG) lowers it, so a test can watch a released row come back from `RowStateStore`.
    static let keptLimit: Int = {
        #if DEBUG
        if UserDefaults.standard.object(forKey: "HMRowKeptLimit") != nil {
            return UserDefaults.standard.integer(forKey: "HMRowKeptLimit")
        }
        #endif
        return 24
    }()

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
        revealed = nil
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
        // A row's own sideways scroll (a wide table, photos) moved: that row keeps its host and its scroll position.
        if pan.state == .changed, SidewaysScroll.active { keepRow(at: pan.location(in: collectionView)) }
        if pan.state == .ended || pan.state == .cancelled { collectionView.setNeedsLayout() }
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        keepRow(at: tap.location(in: collectionView))
    }

    private func keepRow(at point: CGPoint) {
        guard let path = collectionView.indexPathForItem(at: point), ids.indices.contains(path.item) else { return }
        hosts[ids[path.item]]?.kept = true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

final class TranscriptCollectionView: UICollectionView {
    weak var owner: TranscriptController?

    override func layoutSubviews() {
        owner?.prepareFrame()
        super.layoutSubviews()
        owner?.didLayout()
        owner?.trimHosts()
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
    /// The row this cell shows. During a reload another cell can take the host over; `RowHost.cell` names the owner.
    private(set) var row: RowHost?
    /// The row whose host is in this cell right now.
    var rowID: String? { row.flatMap { $0.cell === self ? $0.id : nil } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("Use programmatic transcript cells") }

    /// Binds a row to this cell. Its view and containment follow in `mount`, when the cell is displayed.
    func show(_ host: RowHost) {
        if row === host { return }
        unmount()
        row = host
    }

    /// Puts this cell's row on screen: the host leaves any cell that still holds it and joins `parent`.
    func mount(in parent: UIViewController) {
        guard let host = row else { return }
        if let other = host.cell, other !== self { other.row = nil }
        host.cell = self
        let controller = host.controller
        if controller.parent !== parent {
            if controller.parent != nil {
                controller.willMove(toParent: nil)
                controller.removeFromParent()
            }
            parent.addChild(controller)
            place(controller.view)
            controller.didMove(toParent: parent)
        } else {
            place(controller.view)
        }
    }

    private func place(_ view: UIView) {
        if view.superview !== contentView { contentView.addSubview(view) }
        view.frame = contentView.bounds
    }

    /// Takes the row off screen, unless another cell has taken its host over. The host itself lives on.
    func unmount() {
        guard let host = row else { return }
        row = nil
        guard host.cell === self else { return }
        host.cell = nil
        unparent(host)
    }

    /// Leaves the row bound to this cell but out of its parent: the list is moving to a new parent controller.
    func unparent() {
        if let host = row, host.cell === self { unparent(host) }
    }

    private func unparent(_ host: RowHost) {
        let controller = host.controller
        guard controller.parent != nil || controller.view.superview != nil else { return }
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }
}

/// A row's SwiftUI host. It belongs to the row ID, not to a cell, so the row's state outlives cell reuse.
@MainActor
final class RowHost {
    let id: String
    let controller: UIHostingController<AnyView>
    /// The cell whose content view holds this host's view, if any.
    weak var cell: TranscriptCell?
    /// The person tapped, swiped or resized this row: it keeps its host farther from the screen (`trimHosts`).
    var kept = false
    /// The last height this host reported.
    var height: CGFloat?

    init(id: String, controller: UIHostingController<AnyView>) {
        self.id = id
        self.controller = controller
    }

    static func makeController() -> UIHostingController<AnyView> {
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        // The list insets describe the viewport. A row's safe area must not change as it crosses a bar.
        // UIHostingConfiguration takes the cell's moving safe area and shifts its content within the cell.
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return host
    }
}

/// What a person opened in a transcript row (a tool list, an activity card, a long message), by row ID. It lives
/// with the chat screen, like the rows' own state did in a lazy stack. A row built again (its host was let go far off
/// screen, or the sizing host measures it) starts from here, so it returns as it was and at the height it had.
@MainActor
final class RowStateStore {
    enum Flag { case tools, activity, full }
    private var open: [String: Set<Flag>] = [:]

    func isOn(_ flag: Flag, _ id: String) -> Bool { open[id]?.contains(flag) == true }

    func set(_ flag: Flag, _ id: String, _ on: Bool) {
        if on { open[id, default: []].insert(flag) } else { open[id]?.remove(flag) }
    }
}

/// The transcript sits below the bars in z-order and uses their safe area insets as its visible band.
struct TranscriptList: UIViewControllerRepresentable {
    let controller: TranscriptController
    let ids: [String]
    var unanchored: Set<String> = []
    let insets: EdgeInsets
    let onAway: (Bool) -> Void
    let onSideways: (Bool) -> Void
    let onLanded: () -> Void
    let row: (String) -> AnyView

    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        host.view.backgroundColor = .clear
        let cv = controller.collectionView
        // SwiftUI can replace this host while retaining the chat's state. The reused collection is a subview,
        // not a controller's root view, so UIKit can move it to the new host without a hierarchy collision.
        host.view.addSubview(cv)
        cv.frame = host.view.bounds
        cv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.host = host
        for case let cell as TranscriptCell in cv.visibleCells { cell.mount(in: host) }
        return host
    }

    static func dismantleUIViewController(_ host: UIViewController, coordinator: ()) {
        guard let cv = host.view.subviews.first(where: { $0 is TranscriptCollectionView }) as? TranscriptCollectionView,
              let controller = cv.owner, controller.host === host else { return }
        for case let cell as TranscriptCell in cv.visibleCells { cell.unparent() }
        cv.removeFromSuperview()
        controller.host = nil
        DispatchQueue.main.async { [weak controller] in
            if let controller, controller.host == nil { controller.disconnect() }
        }
    }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let cv = controller.collectionView
        controller.onAway = onAway
        controller.onSideways = onSideways
        controller.onLanded = onLanded
        let inset = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        if cv.contentInset != inset {
            cv.contentInset = inset
            cv.verticalScrollIndicatorInsets = inset
        }
        controller.update(ids: ids, unanchored: unanchored, environment: context.environment, row: row)
    }
}
