import AppKit
import os
import SwiftUI
import SpacialShellKit
import SpacialShellProtocol

/// Owns the one hover card: its window, its placement beside the hovered tile, and the capture
/// that fills it in.
///
/// It is a window rather than a popover because the rail lives in a `PanelWindow` that can never
/// become key — an `NSPopover` anchored there would take key status and, with it, focus away from
/// the window the user is actually working in, which is the one thing the shell must never do.
/// A second non-activating panel has no such effect, so the card is furniture like the rail.
///
/// The card draws `WindowThumbnails` in its first frame (#90), stale or not, and only after the
/// hover delay re-captures what is stale and swaps it in. Leaving the tile cancels that capture and
/// hides the window. No stream and no timer, so a rail nobody is pointing at costs nothing but the
/// thumbnails' memory.
///
/// #179: resting the pointer on a preview rings it and, after `peekDwell`, peeks its window —
/// `.peek`, the real window shown centred with everything else hidden — until the pointer leaves
/// it, another preview takes over (a swap, never a restore in between), or the card goes.
///
/// #182: at most one card is ever on screen, and none once the pointer is on neither the rail nor
/// the card. SwiftUI's exit events alone cannot promise that — a tile removed from under the
/// pointer never reports one, and neither does a pointer that leaves across a screen edge — so
/// while the card shows, a pointer monitor hides it once the pointer has been outside both for
/// the hide grace, and the shell hides it when its row goes or moves, or the rail slides away.
@MainActor
final class RailHoverController {
    private let window = PanelWindow()
    private let host: CardHost
    /// The workspace the card is currently about — or `trayID` for the tray list; nil when hidden.
    private var shown: UUID?
    /// The tray (#73) is not a workspace, but it shares the card, its placement and its hide grace,
    /// so it takes a fixed id in the same slot.
    static let trayID = UUID()
    private var captureTask: Task<Void, Never>?
    private var captureGeneration: UInt64 = 0
    private var hideTask: Task<Void, Never>?
    private let send: @Sendable (Command) -> Void
    /// The card as last drawn, so a highlight change redraws it exactly as it is.
    private var drawn: (title: String, subtitle: String?, content: RailHoverCard.Content) = ("", nil, .message(""))
    /// #179: the preview under the pointer, and the window this card last asked to peek (nil once
    /// it asked for the peek to end).
    private var highlighted: SpacialShellProtocol.WindowRef?
    private var peeking: SpacialShellProtocol.WindowRef?
    private var peekTask: Task<Void, Never>?
    private let peekDwell: Duration
    private let hoverDelay: Duration
    private let hideGrace: Duration
    private let thumbs: WindowThumbnails
    private let screenRecordingGranted: () -> Bool
    private let capture: @Sendable ([SpacialShellProtocol.WindowRef]) async -> [WindowID: CGImage]
    /// #182: the row the shown workspace sat at, so a re-render can tell it has moved.
    private var shownIndex: Int?

    // #182 pointer safety net. The pointer and the clock are injected so a test can move them.
    private let pointer: () -> CGPoint
    private let now: () -> ContinuousClock.Instant
    /// Puts the card on screen. Tests pass a no-op: a test run that ordered real cards front left
    /// them on the user's display for as long as the runner lived (#182's "stuck card").
    private let present: (NSWindow) -> Void
    /// The rail panel the card was opened from, in screen coordinates; nil when it is off screen.
    var railFrame: () -> CGRect? = { nil }
    private var pointerMonitors: [Any] = []
    /// When the pointer was first seen outside both rail and card; nil while it is on either.
    private var outsideSince: ContinuousClock.Instant?
    /// Re-checks once the grace is up, since a pointer at rest outside sends no more events.
    private var pointerCheck: Task<Void, Never>?
    /// #227: true from when a preview drag begins until the drag ends and the card hides.
    private(set) var isDraggingPreview = false
    private var dragEndMonitors: [Any] = []
    private var dragEndTimer: Timer?
    private let isMousePressed: () -> Bool
    private let dragPollInterval: TimeInterval
    private static let log = Logger(subsystem: "sh.emu.SpacialShell", category: "hover")

    /// Long enough that sweeping the rail to reach the tile you want does not fire a capture per
    /// tile on the way; the same 250 ms the design system gives every other hover label.
    static let hoverDelay = Duration.milliseconds(250)
    /// The pointer needs a moment to cross the gap from tile to card without the card vanishing.
    static let hideGrace = Duration.milliseconds(180)
    /// Between the tile and the card.
    private static let gap: CGFloat = 8
    /// #179: how long the pointer rests on a preview before its window is peeked, and on nothing
    /// before the peek ends — so crossing the card moves no windows, and crossing the gap between
    /// two previews swaps the peek without putting the first window back in between.
    static let peekDwell = Duration.milliseconds(150)

    /// #201: a preview's right-click menu, built by the shell controller (it has the world, the
    /// titles and the rail the menu's "Move to Workspace" lists). Nil: no menu.
    var windowMenu: (SpacialShellProtocol.WindowRef) -> NSMenu? = { _ in nil }

    init(send: @escaping @Sendable (Command) -> Void, peekDwell: Duration = RailHoverController.peekDwell,
         pointer: @escaping () -> CGPoint = { NSEvent.mouseLocation },
         now: @escaping () -> ContinuousClock.Instant = { .now },
         present: @escaping (NSWindow) -> Void = { $0.orderFrontRegardless() },
         hoverDelay: Duration = RailHoverController.hoverDelay,
         hideGrace: Duration = RailHoverController.hideGrace,
         thumbs: WindowThumbnails = .shared,
         screenRecordingGranted: @escaping () -> Bool = { ScreenRecordingAccess.isGranted },
         capture: @escaping @Sendable ([SpacialShellProtocol.WindowRef]) async -> [WindowID: CGImage] = {
             await WindowPreviewCapture.images(for: $0, longSide: WindowThumbnails.longSide)
         },
         isMousePressed: @escaping () -> Bool = { NSEvent.pressedMouseButtons != 0 },
         dragPollInterval: TimeInterval = 0.05) {
        self.send = send
        self.peekDwell = peekDwell
        self.pointer = pointer
        self.now = now
        self.present = present
        self.hoverDelay = hoverDelay
        self.hideGrace = hideGrace
        self.thumbs = thumbs
        self.screenRecordingGranted = screenRecordingGranted
        self.capture = capture
        self.isMousePressed = isMousePressed
        self.dragPollInterval = dragPollInterval
        host = CardHost(rootView: RailHoverCard(title: "", subtitle: nil,
                                                     content: .message(""), onGrantAccess: {}))
        window.contentView = host
        window.hasShadow = true
        // Above the rail it sits next to, and above the tiled windows it describes.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    }

    /// `tile` and `bounds` are screen coordinates (bottom-left origin, like `NSScreen`).
    func show(item: WorkspaceRailItem, tile: CGRect, railSide: RailSide, bounds: CGRect,
              metaFor: @escaping (Int32) -> AppMeta) {
        guard !isDraggingPreview else { return }
        hideTask?.cancel(); hideTask = nil
        guard shown != item.id else { return }
        captureTask?.cancel(); captureTask = nil
        captureGeneration &+= 1
        endPeek()   // #179: a peek belongs to the workspace the card was about
        shown = item.id
        shownIndex = item.index

        // #183: named as the spatial view names the row.
        let title = AppCategories.rowTitle(
            name: item.name,
            category: AppCategories.rowCategory(item.category, windows: item.windows) { metaFor($0).category },
            isTrailingEmpty: item.isTrailingEmpty)
        let subtitle = self.subtitle(item)
        let thumbs = self.thumbs
        // #128: a placeholder has no window to picture — and its id is its own, so a thumbnail
        // cached under the same number belongs to some real window. It shows its app's icon.
        let items = item.windows.map { ref in
            let meta = metaFor(ref.pid)
            return WindowPreviewItem(ref: ref, name: meta.name, icon: meta.icon,
                                     image: ref.isPlaceholder ? nil : thumbs.image(for: ref.id))
        }
        let card = content(for: item, items: items)
        render(title: title, subtitle: subtitle, content: card)
        place(near: tile, railSide: railSide, bounds: bounds)
        // #203: what a live update needs to draw this card again.
        anchor = (tile, railSide, bounds); shownWindows = item.windows; meta = metaFor
        appear("workspace \(item.index + 1)")
        startCaptureIfNeeded(for: item.id)
    }

    private func startCaptureIfNeeded(for workspaceID: UUID) {
        guard case .previews = drawn.content else { return }
        let thumbs = self.thumbs
        let stale = shownWindows.prefix(RailHoverCard.maxPreviews).filter { !$0.isPlaceholder && thumbs.isStale($0.id) }
        guard !stale.isEmpty else { return }
        let gen = captureGeneration
        let delay = hoverDelay
        let capture = self.capture
        captureTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let taken = ContinuousClock.now
            let images = await capture(stale)
            // Kept even if the hover has moved on: the next hover over this workspace is instant.
            await thumbs.add(Array(images), taken: taken)
            guard !Task.isCancelled, let self, !self.isDraggingPreview,
                  self.shown == workspaceID, self.captureGeneration == gen else { return }
            self.captureTask = nil
            // Merge captured pictures into the *current* live items so a window closed while the
            // capture was in flight is never resurrected on the card.
            guard case .previews(var live) = self.drawn.content else { return }
            for i in live.indices where !live[i].ref.isPlaceholder {
                if let img = thumbs.image(for: live[i].ref.id) {
                    live[i].image = img
                }
            }
            self.render(title: self.drawn.title, subtitle: self.drawn.subtitle, content: .previews(live))
        }
    }

    /// The rail tray (#73): the windows no tab brings back, as rows of icon + title. Rows show the
    /// app's name at once and swap in the window title when AX answers, like a preview landing.
    func showTray(_ refs: [SpacialShellProtocol.WindowRef], tile: CGRect, railSide: RailSide, bounds: CGRect,
                  metaFor: (Int32) -> AppMeta) {
        guard !isDraggingPreview else { return }
        hideTask?.cancel(); hideTask = nil
        guard shown != Self.trayID else { return }
        captureTask?.cancel(); captureTask = nil
        captureGeneration &+= 1
        endPeek()
        shown = Self.trayID
        anchor = (tile, railSide, bounds); shownWindows = []; meta = nil

        let items = refs.map { ref in
            let meta = metaFor(ref.pid)
            return WindowPreviewItem(ref: ref, name: meta.name, icon: meta.icon, image: nil)
        }
        let title = "Hidden windows and popups"
        let subtitle = refs.count == 1 ? "1 window · click to bring it back" : "\(refs.count) windows · click one to bring it back"
        render(title: title, subtitle: subtitle, content: .windows(items))
        place(near: tile, railSide: railSide, bounds: bounds)
        appear("tray")

        let gen = captureGeneration
        let shownRefs = Array(refs.prefix(RailHoverCard.maxRows))
        captureTask = Task { [weak self] in
            let titles = await WindowTitles.titles(for: shownRefs)
            guard !Task.isCancelled, !titles.isEmpty, let self, self.shown == Self.trayID, self.captureGeneration == gen else { return }
            self.captureTask = nil
            guard case .windows(let live) = self.drawn.content else { return }
            let named = live.map { WindowPreviewItem(ref: $0.ref, name: titles[$0.ref.id] ?? $0.name, icon: $0.icon, image: $0.image) }
            self.render(title: self.drawn.title, subtitle: self.drawn.subtitle, content: .windows(named))
        }
    }

    /// #109: the cog's problem list. Same card, placement and hide grace as the tray; nothing to
    /// capture, so it is drawn at once.
    static let problemsID = UUID()
    func showProblems(_ problems: [Problem], tile: CGRect, railSide: RailSide, bounds: CGRect) {
        guard !isDraggingPreview else { return }
        hideTask?.cancel(); hideTask = nil
        guard shown != Self.problemsID else { return }
        captureTask?.cancel(); captureTask = nil
        captureGeneration &+= 1
        endPeek()
        shown = Self.problemsID
        anchor = (tile, railSide, bounds); shownWindows = []; meta = nil
        render(title: problems.count == 1 ? "1 problem" : "\(problems.count) problems",
               subtitle: "Each clears itself once it is fixed", content: .problems(problems))
        place(near: tile, railSide: railSide, bounds: bounds)
        appear("problems")
    }

    /// The pointer left `item`. Hides after a grace period, unless it has landed on the card
    /// itself — without which the "Open Screen Recording settings…" button could never be
    /// reached. A late exit for a tile the card has already moved on from is ignored.
    func hide(_ item: UUID) {
        guard shown == item, !isDraggingPreview else { return }
        hideAfterGrace("left the tile")
    }

    private func hideAfterGrace(_ reason: String) {
        guard !isDraggingPreview else { return }
        // Keep `captureTask` running across the grace window: leaving the tile to cross onto the
        // card calls `hideAfterGrace`, then cancels `hideTask` on arrival; cancelling the capture
        // here would leave the card open with blank thumbnails. `hideNow` cancels when hiding.
        hideTask?.cancel()
        let grace = hideGrace
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, !self.isDraggingPreview, !self.pointerOnCard else { return }
            self.hideNow(reason)
        }
    }

    /// `reason` is for the trace (#182): `log stream --level debug --predicate 'category == "hover"'`.
    func hideNow(_ reason: String = "dismissed") {
        if let shown { Self.log.debug("hover card hide \(shown, privacy: .public) \(reason, privacy: .public)") }
        captureTask?.cancel(); captureTask = nil
        captureGeneration &+= 1
        hideTask?.cancel(); hideTask = nil
        endPeek()
        stopWatchingPointer()
        stopWatchingPreviewDragEnd()
        isDraggingPreview = false
        shown = nil
        shownIndex = nil
        anchor = nil
        shownWindows = []
        meta = nil
        window.orderOut(nil)
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        // Let go of the card's images; the thumbnails themselves stay in `WindowThumbnails`.
        render(title: "", subtitle: nil, content: .message(""))
    }

    /// A preview was clicked: the same command as clicking its tab, which activates the window's
    /// workspace and focuses it there. The card goes with the click — it describes a workspace
    /// the user has just left or entered, and would otherwise outlive the switch.
    ///
    /// A tray row sends `.recoverWindow` instead (#73): it also un-minimizes a popup and brings one
    /// back from off every display, and like the tab click it never re-files the window.
    ///
    /// #179: the click ends a peek by itself (every command but `.peek` does), and the window it
    /// focuses stays on screen; no `.peek(nil)` follows it to race the focus.
    func select(_ ref: SpacialShellProtocol.WindowRef) {
        Self.log.notice("hover card select \(ref.id, privacy: .public)")
        peekTask?.cancel(); peekTask = nil
        peeking = nil
        send(shown == Self.trayID ? .recoverWindow(ref) : .focusWindowRef(ref))
        hideNow("clicked")
    }

    /// #182: the rail `state` was drawn afresh. A tile removed or moved by that never reports an
    /// exit, so a card about a workspace that has gone, or moved to another row, would be left
    /// beside a tile that is no longer it; and one about a tray that has emptied, beside nothing.
    func railChanged(_ state: ScreenShellState) {
        guard let shown, !isDraggingPreview else { return }
        switch shown {
        case Self.problemsID:
            return   // `ShellController.update(problems:)` owns this one
        case Self.trayID:
            if state.tray.isEmpty { hideNow("tray emptied") }
        default:
            guard let row = state.rail.first(where: { $0.id == shown }) else { return hideNow("workspace gone") }
            if row.index != shownIndex { return hideNow("workspace moved") }
            if row.windows != shownWindows { follow(row) }
        }
    }

    /// #203: the card's row gained or lost a window while it is open — say it closed from the
    /// card. It is drawn again from the cache (a new window's picture follows as for any preview),
    /// and the window slides to its new size beside the same tile.
    private var anchor: (tile: CGRect, side: RailSide, bounds: CGRect)?
    private var shownWindows: [SpacialShellProtocol.WindowRef] = []
    private var meta: ((Int32) -> AppMeta)?
    private func follow(_ row: WorkspaceRailItem) {
        guard let anchor, let meta else { return }
        shownWindows = row.windows
        if let h = highlighted, !row.windows.contains(h) {
            endPeek()
        } else if let p = peeking, !row.windows.contains(p) {
            peeking = nil
            if peekTask == nil { send(.peek(nil)) }
        }
        let thumbs = self.thumbs
        let items = row.windows.map { ref in
            let m = meta(ref.pid)
            return WindowPreviewItem(ref: ref, name: m.name, icon: m.icon,
                                     image: ref.isPlaceholder ? nil : thumbs.image(for: ref.id))
        }
        let title = AppCategories.rowTitle(
            name: row.name,
            category: AppCategories.rowCategory(row.category, windows: row.windows) { meta($0).category },
            isTrailingEmpty: row.isTrailingEmpty)
        render(title: title, subtitle: subtitle(row), content: content(for: row, items: items))
        place(near: anchor.tile, railSide: anchor.side, bounds: anchor.bounds, animated: true)
        if captureTask == nil { startCaptureIfNeeded(for: row.id) }
    }

    // MARK: - #182 pointer safety net

    /// On screen, and watching the pointer until it is hidden again.
    private func appear(_ what: String) {
        Self.log.debug("hover card show \(self.shown?.uuidString ?? "-", privacy: .public) \(what, privacy: .public)")
        stopWatchingPreviewDragEnd()
        isDraggingPreview = false
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        present(window)
        guard pointerMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPointer() }
        }) { pointerMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.checkPointer() }
            return event
        }) { pointerMonitors.append(m) }
    }

    private func stopWatchingPointer() {
        pointerMonitors.forEach(NSEvent.removeMonitor); pointerMonitors = []
        pointerCheck?.cancel(); pointerCheck = nil
        outsideSince = nil
    }

    /// The pointer moved (or the grace ran out). Hides the card once the pointer has been off both
    /// the rail and the card for the hide grace, whatever exits SwiftUI did or did not deliver.
    func checkPointer() {
        guard shown != nil, !isDraggingPreview else { return }
        let p = pointer()
        if pointerOnCard || railFrame()?.contains(p) == true {
            outsideSince = nil
            pointerCheck?.cancel(); pointerCheck = nil
            return
        }
        let t = now()
        let grace = hideGrace
        guard let since = outsideSince else {
            outsideSince = t
            pointerCheck = Task { [weak self] in
                try? await Task.sleep(for: grace)
                guard !Task.isCancelled else { return }
                self?.checkPointer()
            }
            return
        }
        if t - since >= grace { hideNow("pointer off rail and card") }
    }

    /// #224, #241: on the card, or in the 8 pt bridge strip the pointer crosses directly from the
    /// hovered tile to reach the card — never on the far side of the card, and never on empty rail
    /// space above or below the tile (where a 32 pt tile's 8 pt rail padding sits beside the card).
    private var pointerOnCard: Bool {
        let p = pointer()
        let card = window.frame
        if card.contains(p) { return true }
        guard let anchor else { return false }
        let inBridgeX = anchor.side == .left
            ? (p.x >= card.minX - Self.gap && p.x <= card.minX)
            : (p.x >= card.maxX && p.x <= card.maxX + Self.gap)
        guard inBridgeX else { return false }
        return p.y >= card.minY && p.y <= card.maxY
            && p.y >= anchor.tile.minY && p.y <= anchor.tile.maxY
    }

    /// #179: the pointer entered or left a preview. Entering rings it at once and peeks its window
    /// after `peekDwell`; leaving takes the ring off and ends the peek after the same dwell, unless
    /// another preview is entered first — then that one's peek replaces it directly. A late exit
    /// from a preview the pointer has already left for another is ignored.
    func previewHovered(_ ref: SpacialShellProtocol.WindowRef, inside: Bool) {
        guard !isDraggingPreview else { return }
        if inside {
            highlighted = ref
        } else {
            guard highlighted == ref else { return }
            highlighted = nil
        }
        redraw()
        schedulePeek(highlighted)
    }

    private func schedulePeek(_ ref: SpacialShellProtocol.WindowRef?) {
        guard !isDraggingPreview else { return }
        peekTask?.cancel(); peekTask = nil
        // Nothing to end. A preview is always asked for again, even the one peeked: a hotkey may
        // have ended that peek in the model since.
        guard ref != nil || peeking != nil else { return }
        peekTask = Task { [weak self, peekDwell] in
            try? await Task.sleep(for: peekDwell)
            guard !Task.isCancelled, let self else { return }
            self.peekTask = nil
            self.peeking = ref
            self.send(.peek(ref))
        }
    }

    /// #179: the model's peek, on every publish. One this card no longer wants, and is not about
    /// to ask for, is ended: commands leave for the store in separate tasks, so a `.peek` can land
    /// after the click or the `.peek(nil)` that should have ended it, and a `.peek(nil)` sent while
    /// the screen was locked was refused.
    func modelPeeked(_ peek: SpacialShellProtocol.WindowRef?) {
        guard peek != nil, peeking == nil, peekTask == nil else { return }
        send(.peek(nil))
    }

    /// Ends a peek now, without the dwell: the card is going, or is about something else now.
    private func endPeek() {
        peekTask?.cancel(); peekTask = nil
        highlighted = nil
        if peeking != nil { peeking = nil; send(.peek(nil)) }
    }

    /// #227: a preview drag started. Ends any active peek and lets the card vanish visually and
    /// stop intercepting drops without calling `orderOut` or destroying `host.rootView` mid-start.
    func previewDragBegan(_ ref: SpacialShellProtocol.WindowRef) {
        Self.log.notice("hover card drag began \(ref.id, privacy: .public)")
        endPeek()
        hideTask?.cancel(); hideTask = nil
        captureTask?.cancel(); captureTask = nil
        captureGeneration &+= 1
        pointerCheck?.cancel(); pointerCheck = nil
        outsideSince = nil
        isDraggingPreview = true
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        watchPreviewDragEnd()
    }

    private func watchPreviewDragEnd() {
        stopWatchingPreviewDragEnd()
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkPreviewDragEnded() }
        }) { dragEndMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] event in
            Task { @MainActor [weak self] in self?.checkPreviewDragEnded() }
            return event
        }) { dragEndMonitors.append(m) }
        let timer = Timer(timeInterval: dragPollInterval, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            MainActor.assumeIsolated { self.checkPreviewDragEnded() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragEndTimer = timer
    }

    private func stopWatchingPreviewDragEnd() {
        dragEndMonitors.forEach(NSEvent.removeMonitor); dragEndMonitors = []
        dragEndTimer?.invalidate(); dragEndTimer = nil
    }

    private func checkPreviewDragEnded() {
        guard isDraggingPreview, !isMousePressed() else { return }
        hideNow("preview drag ended")
    }

    /// Waits out the pending peek dwell, for tests.
    func peekSettled() async { await peekTask?.value }

    /// Waits out the pending thumbnail capture, for tests.
    func captureSettled() async { await captureTask?.value }

    /// Waits out the pending hide grace, for tests.
    func hideSettled() async { await hideTask?.value }

    /// The card's last rendered payload, for tests.
    var drawnSnapshot: (title: String, subtitle: String?, content: RailHoverCard.Content) { drawn }

    /// The preview ringed and the window peeked, for tests.
    var peekState: (highlighted: SpacialShellProtocol.WindowRef?, peeking: SpacialShellProtocol.WindowRef?) { (highlighted, peeking) }

    /// The workspace the card is about, for tests; nil when hidden.
    var shownWorkspace: UUID? { shown }

    /// Card window visibility and hit-testing state, for tests.
    var cardWindowState: (alphaValue: CGFloat, ignoresMouseEvents: Bool) {
        (window.alphaValue, window.ignoresMouseEvents)
    }

    // MARK: - drawing

    private func render(title: String, subtitle: String?, content: RailHoverCard.Content) {
        drawn = (title, subtitle, content)
        redraw()
    }

    private func redraw() {
        host.rootView = RailHoverCard(
            title: drawn.title, subtitle: drawn.subtitle, content: drawn.content,
            onGrantAccess: { ScreenRecordingAccess.request() },
            onHoverCard: { [weak self] inside in
                guard let self, !self.isDraggingPreview else { return }
                if inside { self.hideTask?.cancel(); self.hideTask = nil } else { self.hideAfterGrace("left the card") }
            },
            onSelect: { [weak self] in self?.select($0) },
            highlighted: highlighted,
            onHoverPreview: { [weak self] ref, inside in self?.previewHovered(ref, inside: inside) },
            onPreviewMenu: { [weak self] ref in
                guard let self, let menu = self.windowMenu(ref) else { return }
                self.endPeek()   // the menu is a decision about the window, not a look at it
                menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            },
            onPreviewClose: { [weak self] ref in self?.send(.closeWindowRef(ref)) },
            onPreviewDragBegan: { [weak self] ref in self?.previewDragBegan(ref) },
            onProblemAction: { [weak self] command in
                self?.send(command)
                self?.hideNow("clicked")   // the dialog it opens is where the user's attention goes
            })
        host.layoutSubtreeIfNeeded()
    }

    private func content(for item: WorkspaceRailItem, items: [WindowPreviewItem]) -> RailHoverCard.Content {
        if item.isTrailingEmpty {
            return .message("Opens a new workspace — or drop a tab here to move its window into one.")
        }
        if items.isEmpty {
            return .message("Nothing here yet. Drop a tab on this tile, or open something from the launcher.")
        }
        guard screenRecordingGranted() else { return .needsScreenRecording }
        return .previews(items)
    }

    /// The window count. The category is the title now (#183), so it is not repeated here.
    private func subtitle(_ item: WorkspaceRailItem) -> String? {
        if item.isTrailingEmpty { return nil }
        return item.windowCount == 1 ? "1 window" : "\(item.windowCount) windows"
    }

    /// Beside the tile, on the side the rail is not: vertically centred on the tile, then nudged
    /// back inside the screen so a card next to the bottom tile is not half off the display.
    private func place(near tile: CGRect, railSide: RailSide, bounds: CGRect, animated: Bool = false) {
        let size = host.fittingSize
        let gap = Self.gap
        let x = railSide == .left ? tile.maxX + gap : tile.minX - gap - size.width
        var y = tile.midY - size.height / 2
        y = min(max(y, bounds.minY + gap), bounds.maxY - size.height - gap)
        let frame = NSRect(x: min(max(x, bounds.minX), bounds.maxX - size.width), y: y,
                           width: size.width, height: size.height)
        // #203: a live change slides the card to its new size; a fresh show lands at once.
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return window.setFrame(frame, display: true)
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(frame, display: true)
        }
    }
}

/// #222: the shell is never the active app, so every click on the card is a "first mouse", and
/// AppKit only delivers one to a view that accepts it. Without this a preview's click just
/// brought the card forward, and neither the preview's tap nor its × ever fired.
private final class CardHost: NSHostingView<RailHoverCard> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
