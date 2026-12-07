import AppKit
import SwiftUI
import SpacialShellKit

@MainActor
final class SettingsWindowModel: ObservableObject {
    @Published var file: Config
    @Published var overrides: SettingsOverrides

    init(file: Config, overrides: SettingsOverrides) {
        self.file = file
        self.overrides = overrides
    }

    func applyFromUI(_ new: SettingsOverrides, onChange: (SettingsOverrides) -> Void) {
        guard new != overrides else { return }
        overrides = new
        onChange(new)
    }
}

struct SettingsWindowRootView: View {
    @ObservedObject var model: SettingsWindowModel
    let configPath: String
    let openConfigFile: () -> Void
    let checkForUpdates: (() -> Void)?
    let resetState: (() -> Void)?
    let reload: (() -> Void)?
    let karabiner: KarabinerBridge?
    let onChange: (SettingsOverrides) -> Void

    var body: some View {
        SettingsView(
            file: model.file,
            overrides: Binding(
                get: { model.overrides },
                set: { new in model.applyFromUI(new, onChange: onChange) }
            ),
            configPath: configPath,
            openConfigFile: openConfigFile,
            checkForUpdates: checkForUpdates,
            resetState: resetState,
            reload: reload,
            karabiner: karabiner
        )
    }
}

/// The settings window. The first window this app owns that can take focus — every panel is a
/// non-activating `PanelWindow` that can never become key — so it is an ordinary titled window
/// and behaves like one.
///
/// The shell will not try to tile it: the backend drops its own pid before it enumerates anything
/// (`RefreshSession`, `AXApp`), so SpacialShell's windows are invisible to SpacialShell. It simply
/// floats where it is put, centred on first open.
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    let model: SettingsWindowModel
    private let onChange: (SettingsOverrides) -> Void
    private let openConfigFile: () -> Void
    private let checkForUpdates: (() -> Void)?
    private let resetState: (() -> Void)?
    private let karabiner: KarabinerBridge?
    private let reload: (() -> Void)?
    private let configPath: String

    public init(file: Config, overrides: SettingsOverrides,
                configPath: String,
                openConfigFile: @escaping () -> Void,
                checkForUpdates: (() -> Void)? = nil,
                resetState: (() -> Void)? = nil,
                karabiner: KarabinerBridge? = nil,
                reload: (() -> Void)? = nil,
                onChange: @escaping (SettingsOverrides) -> Void) {
        self.resetState = resetState
        self.karabiner = karabiner
        self.reload = reload
        self.model = SettingsWindowModel(file: file, overrides: overrides)
        self.configPath = configPath
        self.openConfigFile = openConfigFile
        self.checkForUpdates = checkForUpdates
        self.onChange = onChange
    }

    /// The file changed on disk while the window is open — the baseline every control reads through
    /// to has moved, so re-render against it without replacing the hosting view.
    public func update(file: Config) {
        guard file != model.file else { return }
        model.file = file
    }

    /// Another editor of `settings.json` (the layouts popover and editor, #10) changed it.
    public func update(overrides: SettingsOverrides) {
        guard overrides != model.overrides else { return }
        model.overrides = overrides
    }

    public func toggle() {
        if let w = window, w.isVisible { w.close() } else { show() }
    }

    @discardableResult
    func loadWindowIfNeeded() -> NSWindow {
        if let window { return window }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "SpacialShell Settings"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = NSHostingView(rootView: makeRootView())
        w.center()
        window = w
        return w
    }

    public func show() {
        let w = loadWindowIfNeeded()
        // LSUIElement apps are not activated by ordering a window front, and an unactivated
        // settings window cannot take keyboard input — so ask for activation explicitly.
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func makeRootView() -> SettingsWindowRootView {
        SettingsWindowRootView(
            model: model,
            configPath: configPath,
            openConfigFile: openConfigFile,
            checkForUpdates: checkForUpdates,
            resetState: resetState,
            reload: reload,
            karabiner: karabiner,
            onChange: onChange
        )
    }

    public func windowWillClose(_ notification: Notification) {
        // Nothing to save: every edit is applied and written as it happens, so closing is not a
        // decision point and there is no dialog to put in the user's way.
    }
}
