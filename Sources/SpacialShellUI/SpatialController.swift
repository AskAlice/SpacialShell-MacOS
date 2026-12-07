import AppKit
import SwiftUI
import SpacialShellKit
import SpacialShellPlatform
import SpacialShellProtocol

/// #132 (M3 B9): owns the spatialisation view. Two ways in:
///
/// - `toggle-spatial-view` (`Fn+Z`) opens it until the chord again, a click, or a jump.
/// - **Holding** `Fn+W` / `Fn+S` (an autorepeat from the hotkey tap) opens it the ⌘Tab way:
///   keep Fn down and tap W/S to ride between rows — each tap is the ordinary command, so the
///   world moves and the camera follows — and let go of Fn to land where you are.
///
/// App-layer, like the overview: opening it changes nothing in the model, and every click in it
/// re-enters the store as a `Command`. Covers the focused display, in a non-activating panel
/// above the shell's own, so the window you were in keeps key focus throughout.
///
/// #181: the chips draw `WindowThumbnails`' pictures in the first frame, and opening the view (or
/// the camera moving to another row) asks `ThumbnailRefresher` to take every chip in view whose
/// picture is missing or stale; each row's pictures swap in as they land.
@MainActor
public final class SpatialController {
    private let panel = PanelWindow()
    private var host: NSHostingView<SpatialStripView>?
    private let appMeta: AppMetaCache
    private let send: @Sendable (Command) -> Void
    private var config: Config
    private var world: World?
    private var titles: [SpacialShellProtocol.WindowRef: String] = [:]
    public private(set) var isOpen = false
    /// #185: told when the view opens, so the cheat sheet gets out of its way.
    public var onOpen: () -> Void = {}
    /// #242: registers/clears the spatial view's `Esc` modal handler in `HotkeyTap`.
    public var onModal: ((@Sendable (CGKeyCode, CGEventFlags) -> Bool)?) -> Void = { _ in }
    /// Live modifier state, overridable by unit/story tests (matching `OverviewController.keyboard`).
    public var keyboard: () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) }
    /// Test seam: overrides ordering the panel on screen so unit tests never flash a real window.
    var presentPanel: ((PanelWindow, NSRect) -> Void)?
    /// Opened by holding the workspace keys: it closes when the modifier is let go.
    private var held = false
    private var heldModifiers: CGEventFlags = []
    private var escMonitor: Any?
    /// #181: what the last thumbnail refresh was asked for — the display, the row the camera
    /// centred and the chips in view; nil when none has been asked for since the view opened.
    private var refreshedFor: RefreshKey?
    private struct RefreshKey: Equatable {
        let display: SpacialShellProtocol.DisplayID
        let active: Int
        let chips: Set<SpacialShellProtocol.WindowRef>
    }

    public init(config: Config, appMeta: AppMetaCache, send: @escaping @Sendable (Command) -> Void) {
        self.config = config
        self.appMeta = appMeta
        self.send = send
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)   // over the rail and the bar
    }

    public func update(world: World, snapshot: ShellSnapshot) {
        self.world = world
        titles = snapshot.titles
        if isOpen { render() }
    }

    public func update(config: Config) {
        self.config = config
        if isOpen { render() }
    }

    public func attach(hotkeyTap: HotkeyTap) {
        onModal = { [weak hotkeyTap] handler in
            hotkeyTap?.setModal("spatial", handler)
        }
    }

    public func toggle() {
        if isOpen { close() } else { open(held: false) }
    }

    public func dismiss() {
        close()
    }

    /// Returns the modifier chord keeping the spatial view held open (`Fn` or `⌃⌥`, ignoring added
    /// `⇧`/`⌥` so `Fn+⇧W/S` and `⌃⌥⇧↑/↓` keep the hold active), or `nil` when already released.
    public nonisolated static func activeHoldModifiers(_ flags: CGEventFlags, preset: KeybindingPreset) -> CGEventFlags? {
        switch preset {
        case .fn:
            if flags.contains(.maskSecondaryFn) { return .maskSecondaryFn }
            if flags.contains([.maskControl, .maskAlternate]) { return [.maskControl, .maskAlternate] }
            return nil
        case .ctrlAlt:
            return flags.contains([.maskControl, .maskAlternate]) ? [.maskControl, .maskAlternate] : nil
        }
    }

    /// Commands that operate inside the spatial map and must refresh rather than dismiss it.
    public nonisolated static func keepsOverlayOpen(_ command: Command) -> Bool {
        switch command {
        case .focusWorkspace, .focusWorkspaceID, .focusWorkspaceIndex,
             .moveWindow, .moveWindowToWorkspace, .moveWindowToWorkspaceIndex, .moveAppToWorkspace,
             .focusWindow, .focusPreviousWindow,
             .cycleLayout, .cycleLayoutReverse, .setLayout,
             .resizeWindow, .balance, .adjustSplitColumns:
            return true
        default:
            return false
        }
    }

    public nonisolated static func isEscape(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        keyCode == 53 && flags.isDisjoint(with: [.maskCommand, .maskShift])
    }

    private nonisolated static func cgFlags(from flags: NSEvent.ModifierFlags) -> CGEventFlags {
        var out: CGEventFlags = []
        if flags.contains(.function) { out.insert(.maskSecondaryFn) }
        if flags.contains(.control) { out.insert(.maskControl) }
        if flags.contains(.option) { out.insert(.maskAlternate) }
        if flags.contains(.shift) { out.insert(.maskShift) }
        if flags.contains(.command) { out.insert(.maskCommand) }
        return out
    }

    /// An autorepeat of a workspace chord: verify the modifier chord is still physically held so a
    /// fast tap/release race before main-actor delivery never strands the overlay open.
    public func holdStarted() {
        guard !isOpen else { return }
        guard let mods = Self.activeHoldModifiers(keyboard(), preset: config.keybindingPreset) else { return }
        heldModifiers = mods
        open(held: true)
    }

    /// Fed from the tap's `onFlags`. A held-open view lands when the modifier chord that opened it
    /// goes; adding `⇧` (`Fn+⇧W/S` or `⌃⌥⇧↑/↓` for `moveWindow` / `moveWindowToWorkspace`) keeps it up.
    public func flagsChanged(_ flags: CGEventFlags) {
        guard isOpen, held else { return }
        let required = heldModifiers.isEmpty
            ? (config.keybindingPreset == .fn ? CGEventFlags.maskSecondaryFn : [.maskControl, .maskAlternate])
            : heldModifiers
        guard !flags.contains(required) else { return }
        close()
    }

    /// Notifies the spatial controller of a dispatched command: `moveWindow` / `moveWindowToWorkspace`
    /// and workspace/layout navigation refresh the spatial map in place instead of dismissing it.
    public func handle(command: Command) {
        guard isOpen else { return }
        if command == .toggleSpatialView {
            close()
            return
        }
        if Self.keepsOverlayOpen(command) {
            render()
            return
        }
        if !held {
            close()
        }
    }

    private func open(held: Bool) {
        guard world != nil else { return }
        self.held = held
        if !held { heldModifiers = [] }
        isOpen = true
        onOpen()
        installEscapeHandlers()
        render()
        if presentPanel == nil {
            panel.orderFrontRegardless()
        }
    }

    private func installEscapeHandlers() {
        if escMonitor == nil {
            escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isOpen else { return event }
                let flags = event.cgEvent?.flags ?? Self.cgFlags(from: event.modifierFlags)
                guard Self.isEscape(keyCode: event.keyCode, flags: flags) else { return event }
                self.close()
                return nil
            }
        }
        onModal { [weak self] keyCode, flags in
            guard Self.isEscape(keyCode: UInt16(keyCode), flags: flags) else { return false }
            Task { @MainActor [weak self] in self?.dismiss() }
            return true
        }
    }

    private func close() {
        guard isOpen else { return }
        isOpen = false
        held = false
        heldModifiers = []
        refreshedFor = nil
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
            self.escMonitor = nil
        }
        onModal(nil)
        ThumbnailRefresher.shared.cancelRefresh()
        panel.orderOut(nil)
        panel.contentView = nil
        host = nil
    }

    private func render() {
        guard let world else { return }
        let screen = NSScreen.screens.first { DisplayTopology.uuid(for: $0) == world.focus.screen }
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        // The mini-desktops are the tiling area's shape: the visible frame less the panels and the gap.
        let panels = config.showPanels && !world.zen
        let vf = screen.visibleFrame
        let viewport = CGSize(width: vf.width - (panels && !config.railAutohide ? config.panelWidth : 0) - 2 * config.gap,
                              height: vf.height - (panels ? config.panelHeight : 0) - 2 * config.gap)
        guard let state = SpatialView.state(for: world.focus.screen, in: world, layouts: LayoutCatalogue(config: config),
                                            titles: titles, viewport: viewport, gap: config.gap) else { return }
        let thumbs = WindowThumbnails.shared
        let view = SpatialStripView(state: state, metaFor: appMeta.meta(for:), send: { [send] in send($0) },
                                    thumbnails: Self.thumbnails(for: state, from: thumbs),
                                    dismiss: { [weak self] in self?.close() },
                                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if let host {
            host.rootView = view     // the same view identity: the camera animates to the new row
        } else {
            let host = NSHostingView(rootView: view)
            self.host = host
            panel.contentView = host
        }
        if let presentPanel {
            presentPanel(panel, vf)
        } else if panel.frame != vf {
            panel.setFrame(vf, display: true)
        }

        // After the frame is drawn from the cache, never before it. Asked again only when what is
        // in view changes (another row, another display, a window arriving), not per render: a
        // render follows every landing.
        let visible = SpatialView.visibleRows(count: state.rows.count, active: state.activeIndex,
                                              rowHeight: SpatialStripView.rowHeight(in: vf.size, aspect: state.aspect),
                                              spacing: SpatialStripView.spacing, viewHeight: vf.height)
        let key = RefreshKey(display: state.display, active: state.activeIndex,
                             chips: Set(state.rows[visible].flatMap(\.windows)))
        guard refreshedFor != key else { return }
        refreshedFor = key
        ThumbnailRefresher.shared.refresh(ThumbnailRefresh.onOpen(
            state, visible: visible, skip: world.hidden.union(world.offSpace).union(world.fullscreen), isStale: thumbs.isStale)) {
            [weak self] in
            guard let self, self.isOpen else { return }
            self.render()
        }
    }

    /// The cached picture of every chip, and (#197) every other tab beside it, that has one. A
    /// placeholder (#128) has no window, and its id is its own, so a picture cached under the same
    /// number belongs to some real window.
    private static func thumbnails(for state: SpatialState,
                                   from thumbs: WindowThumbnails) -> [SpacialShellProtocol.WindowRef: NSImage] {
        var out: [SpacialShellProtocol.WindowRef: NSImage] = [:]
        for ref in state.rows.flatMap(\.windows) where !ref.isPlaceholder {
            out[ref] = thumbs.image(for: ref.id)
        }
        return out
    }
}
