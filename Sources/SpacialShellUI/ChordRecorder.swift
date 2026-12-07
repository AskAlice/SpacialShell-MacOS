import AppKit
import SwiftUI
import SpacialShellKit
import SpacialShellPlatform
import os

/// Press a chord, get a chord. The only honest way to ask for a keybinding — typing `fn-shift-a`
/// into a text field asks the user to know our spelling of every key.
///
/// It captures with a **local** monitor, which only sees events aimed at this app's key window, and
/// suppresses `HotkeyTap` while active so a chord that is already bound reaches this recorder
/// instead of firing the shell command.
struct ChordRecorder: NSViewRepresentable {
    enum Evaluation: Equatable {
        case cancel
        case ignore
        case capture(Chord)
    }

    /// Modifier and hardware keys that are never complete chords on their own:
    /// 54...63 = Right/Left Command, Shift, CapsLock, Option, Control, Function;
    /// 179 (0xB3) = Apple keyboard Globe/Fn keyDown.
    static let bareModifierAndGlobeKeyCodes: Set<UInt16> = Set((54...63).map(UInt16.init) + [179])

    static var isRecordingActive: Bool { HotkeyTap.isRecordingShortcut }

    static func evaluate(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Evaluation {
        if bareModifierAndGlobeKeyCodes.contains(keyCode) {
            return .ignore
        }
        // Escape cancels rather than binding when pressed without real chord modifiers — strip
        // `.capsLock`, `.numericPad` and `.help` so Caps Lock + Esc still cancels, while keeping
        // `.function` / `.command` / `.option` / `.control` / `.shift` so `Fn+Esc` remains bindable.
        let realModifiers = modifierFlags.intersection([.command, .option, .control, .shift, .function])
        if keyCode == 53, realModifiers.isEmpty {
            return .cancel
        }
        let chord = Chord(
            keyCode: keyCode,
            // As `HotkeyTap.chord` (#31): macOS flags every arrow with fn,
            // and the tap ignores it there, so a recorded one must too.
            fn: modifierFlags.contains(.function) && !(123...126).contains(keyCode),
            control: modifierFlags.contains(.control),
            option: modifierFlags.contains(.option),
            shift: modifierFlags.contains(.shift),
            command: modifierFlags.contains(.command)
        )
        // A bare key is a real binding the shell would swallow globally, so it is refused
        // here rather than discovered later when "w" stops typing.
        guard chord.fn || chord.control || chord.option || chord.command else {
            return .ignore
        }
        // Refuse unmapped keyCodes so unparseable strings like "fn-179" / "cmd-999" never land.
        guard KeyBindings.format(chord) != nil else {
            return .ignore
        }
        return .capture(chord)
    }

    let onCapture: (Chord) -> Void
    let onCancel: () -> Void
    var onRecordingChange: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> NSView {
        let v = CaptureView()
        v.onCapture = onCapture
        v.onCancel = onCancel
        v.onRecordingChange = onRecordingChange
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let v = nsView as? CaptureView else { return }
        v.onCapture = onCapture
        v.onCancel = onCancel
        v.onRecordingChange = onRecordingChange
    }

    final class CaptureView: NSView {
        var onCapture: ((Chord) -> Void)?
        var onCancel: (() -> Void)?
        var onRecordingChange: ((Bool) -> Void)?
        private var monitor: Any?
        private let recordingToken = OSAllocatedUnfairLock(initialState: false)

        deinit {
            releaseRecordingSuppression()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Monitor token is torn down on leaving the window; `recordingToken` is `Sendable` so
            // both `stop()` and `deinit` guarantee `HotkeyTap` suppression is never left stuck on.
            if window == nil { stop() } else { start() }
        }

        func start() {
            guard monitor == nil else { return }
            acquireRecordingSuppression()
            onRecordingChange?(true)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                switch ChordRecorder.evaluate(keyCode: event.keyCode, modifierFlags: event.modifierFlags) {
                case .cancel:
                    self.stop()
                    self.onCancel?()
                    return nil
                case .ignore:
                    return nil
                case .capture(let chord):
                    self.stop()
                    self.onCapture?(chord)
                    return nil   // swallow it; this keystroke was the answer, not input
                }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if releaseRecordingSuppression() {
                onRecordingChange?(false)
            }
        }

        private nonisolated func acquireRecordingSuppression() {
            let acquired = recordingToken.withLock { active -> Bool in
                guard !active else { return false }
                active = true
                return true
            }
            if acquired { HotkeyTap.beginRecording() }
        }

        @discardableResult
        private nonisolated func releaseRecordingSuppression() -> Bool {
            let released = recordingToken.withLock { active -> Bool in
                guard active else { return false }
                active = false
                return true
            }
            if released { HotkeyTap.endRecording() }
            return released
        }
    }
}
