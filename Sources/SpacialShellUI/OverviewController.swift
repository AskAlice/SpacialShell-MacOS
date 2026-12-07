import AppKit
import SwiftUI
import SpacialShellKit
import SpacialShellPlatform
import SpacialShellProtocol

/// Owns the overview/launcher overlay. Toggled by `toggle-overview` (`Fn+Tab`), which AppRuntime
/// routes here instead of the store — opening a search box is not a model mutation. Selections
/// re-enter the ordinary pipeline: a window cell sends `.focusWindowRef`, an app cell launches via
/// `NSWorkspace` and the new window is adopted by the store like any other window that appears.
@MainActor
public final class OverviewController {
    private let panel = OverviewPanel()
    private var host: NSHostingView<OverviewView>?
    private let appMeta: AppMetaCache
    private let send: @Sendable (Command) -> Void
    private var world: World?
    private var titles: [SpacialShellProtocol.WindowRef: String] = [:]
    private(set) var isOpen = false
    /// Test seam: overrides ordering the panel on screen so unit tests never flash a real window.
    var presentPanel: ((NSPanel, NSRect?) -> Void)?
    /// #205: opened with Fn (or ⌃⌥) still down, held like alt-tab until it is let go.
    private var hold: OverviewHold?
    private var driver = OverviewDriver()
    /// #205: binds Tab and ⇧Tab in the hotkey tap while held, ahead of the normal table.
    public var onModal: ([Chord: Command]) -> Void = { _ in }
    /// The modifiers physically down now. Tests pass `{ [] }` (as #188's switcher does).
    public var keyboard: () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) }
    /// URL → item, kept across opens; the directory listing is cheap, the icon loads are not.
    private var appCache: [URL: OverviewAppItem] = [:]

    /// Four thumbnail columns (#189), with the applications starting in view.
    static let panelSize = NSSize(width: 800, height: 560)
    private static let appDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                                  NSHomeDirectory() + "/Applications"]

    public init(appMeta: AppMetaCache, send: @escaping @Sendable (Command) -> Void) {
        self.appMeta = appMeta
        self.send = send
        panel.onDismiss = { [weak self] in self?.close() }
    }

    public func update(world: World, snapshot: ShellSnapshot) {
        self.world = world
        titles = snapshot.titles
        appMeta.note(placeholders: world.placeholders)
        guard isOpen, let host else { return }
        let windows = buildSections(world)
        host.rootView.windows = windows
        host.rootView.thumbnails = Self.thumbnails(for: windows)
        let thumbs = WindowThumbnails.shared
        ThumbnailRefresher.shared.refresh(
            ThumbnailRefresh.onOverview(windows.map(\.ref), in: world, isStale: thumbs.isStale)) { [weak self] in
            guard let self, self.isOpen, let host = self.host else { return }
            host.rootView.thumbnails = Self.thumbnails(for: host.rootView.windows)
        }
    }

    var displayedWindows: [OverviewWindowItem] { host?.rootView.windows ?? [] }

    public func toggle() {
        isOpen ? close() : open()
    }

    private func open() {
        guard let world else { return }
        isOpen = true
        let windows = buildSections(world)
        let thumbs = WindowThumbnails.shared
        driver = OverviewDriver()
        hold = OverviewHold(held: keyboard())
        if let hold { onModal(hold.stepChords) }
        let view = OverviewView(
            windows: windows,
            apps: installedApps(),
            thumbnails: Self.thumbnails(for: windows),
            onSelectWindow: { [weak self] ref in
                self?.close(restoreFocus: false)   // the selection is the focus; a restore could race it
                self?.send(.focusWindowRef(ref))
            },
            onLaunchApp: { [weak self] url in
                self?.close(restoreFocus: false)   // the launched app takes focus when its window adopts
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            },
            driver: driver)
        // A fresh hosting view per open: state (query text, scroll) must not leak between opens,
        // and a fresh identity is also what re-fires `onAppear`, which focuses the search field.
        let host = NSHostingView(rootView: view)
        self.host = host
        panel.contentView = host

        // Centred in the upper half of the focused screen, Spotlight-style. NSScreen coordinates
        // (bottom-left y-up) — the overview never touches AX geometry.
        let screen = NSScreen.screens.first { DisplayTopology.uuid(for: $0) == world.focus.screen }
            ?? NSScreen.main ?? NSScreen.screens.first
        let targetFrame: NSRect? = screen.map { s in
            let vf = s.visibleFrame
            let sz = Self.panelSize
            return NSRect(x: vf.midX - sz.width / 2, y: vf.minY + vf.height * 0.62 - sz.height / 2,
                          width: sz.width, height: sz.height)
        }
        if let presentPanel {
            presentPanel(panel, targetFrame)
        } else {
            if let targetFrame { panel.setFrame(targetFrame, display: true) }
            panel.makeKeyAndOrderFront(nil)
        }

        // #189: after the first frame is drawn from the cache, take what is missing or stale, a
        // few windows at a time, and swap each batch's pictures in as it lands. A landing from an
        // earlier open only re-reads the cache for what is on screen now.
        ThumbnailRefresher.shared.refresh(
            ThumbnailRefresh.onOverview(windows.map(\.ref), in: world, isStale: thumbs.isStale)) { [weak self] in
            guard let self, self.isOpen, let host = self.host else { return }
            host.rootView.thumbnails = Self.thumbnails(for: host.rootView.windows)
        }
    }

    /// The cached picture of every window that has one. A placeholder (#128) has no window, and its
    /// id is its own, so a picture cached under the same number belongs to some real window.
    private static func thumbnails(for windows: [OverviewWindowItem]) -> [SpacialShellProtocol.WindowRef: NSImage] {
        var out: [SpacialShellProtocol.WindowRef: NSImage] = [:]
        for item in windows where !item.ref.isPlaceholder {
            out[item.ref] = WindowThumbnails.shared.image(for: item.ref.id)
        }
        return out
    }

    /// #205: Tab or ⇧Tab with the held modifier.
    public func step(reverse: Bool) {
        guard isOpen, hold != nil else { return }
        hold?.stepped()
        driver.step(reverse: reverse)
    }

    /// #205: fed from the tap's `onFlags`. Let go after stepping: the selection opens; let go
    /// without: the overview stays for searching and the Tab bindings go.
    public func flagsChanged(_ flags: CGEventFlags) {
        guard isOpen, var h = hold else { return }
        let release = h.flagsChanged(flags)
        hold = h
        switch release {
        case .holding: return
        case .open: endHold(); driver.open()
        case .letGo: endHold()
        }
    }

    private func endHold() {
        guard hold != nil else { return }
        hold = nil
        onModal([:])
    }

    private func close(restoreFocus: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        endHold()
        // #189: the open's captures are left to finish (a few windows, once; they stay in the
        // cache). `cancelRefresh` would cancel whichever request is current, maybe the spatial view's.
        panel.orderOut(nil)   // fires resignKey → onDismiss → this method; the flag above ends the loop
        panel.contentView = nil
        host = nil
        // Taking key focus for the search field took it from whoever had it; on a plain dismissal
        // hand it back to the window the model says is focused, so the overview leaves no trace.
        // Skipped when a selection follows — its own focus command must not race a restore.
        if restoreFocus, let f = world?.focus.window {
            send(.focusWindowRef(f))
        }
    }

    // MARK: - Data

    static func isDefaultWorkspaceName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "Workspace" { return true }
        if trimmed.hasPrefix("Workspace ") {
            let rest = trimmed.dropFirst("Workspace ".count)
            return !rest.isEmpty && rest.allSatisfy(\.isNumber)
        }
        return false
    }

    static func workspaceLabel(_ ws: Workspace, categoryOf: (Int32) -> AppCategory?) -> String {
        guard isDefaultWorkspaceName(ws.name) else { return ws.name }
        let category = AppCategories.rowCategory(ws.category, windows: ws.windows, categoryOf: categoryOf)
        return AppCategories.rowTitle(name: ws.name, category: category, isTrailingEmpty: false)
    }

    func buildSections(_ world: World, categoryOverride: ((Int32) -> AppCategory?)? = nil) -> [OverviewWindowItem] {
        appMeta.note(placeholders: world.placeholders)
        let lookupCategory = categoryOverride ?? { [appMeta] pid in appMeta.meta(for: pid).category }
        var out: [OverviewWindowItem] = []
        for (n, sid) in world.screenOrder.enumerated() {
            guard let screen = world.screens[sid] else { continue }
            for ws in screen.workspaces {
                let wsTitle = Self.workspaceLabel(ws, categoryOf: lookupCategory)
                // Filter out unseen placeholders (`!w.isPlaceholder`) and attached child sheets
                // (`world.owner(of: w) == nil`, matching `world.tabs(in:)`).
                for w in world.tabs(in: ws) where !w.isPlaceholder && world.owner(of: w) == nil {
                    let meta = appMeta.meta(for: w.pid)
                    let place = world.screenOrder.count > 1 ? "\(wsTitle) · screen \(n + 1)" : wsTitle
                    out.append(OverviewWindowItem(ref: w, name: titles[w] ?? meta.name, app: meta.name, detail: place, icon: meta.icon))
                }
            }
        }
        for w in world.ephemeral.sorted(by: { $0.id < $1.id }) where !w.isPlaceholder && world.owner(of: w) == nil {
            let meta = appMeta.meta(for: w.pid)
            out.append(OverviewWindowItem(ref: w, name: titles[w] ?? meta.name, app: meta.name, detail: "visitor", icon: meta.icon))
        }
        return out
    }

    private func installedApps() -> [OverviewAppItem] {
        var out: [URL: OverviewAppItem] = [:]
        let fm = FileManager.default
        for dir in Self.appDirs {
            let urls = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir),
                                                    includingPropertiesForKeys: nil,
                                                    options: .skipsHiddenFiles)) ?? []
            for url in urls where url.pathExtension == "app" {
                if let cached = appCache[url] { out[url] = cached; continue }
                let name = url.deletingPathExtension().lastPathComponent
                let item = OverviewAppItem(url: url, name: name, icon: NSWorkspace.shared.icon(forFile: url.path))
                appCache[url] = item
                out[url] = item
            }
        }
        return out.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
