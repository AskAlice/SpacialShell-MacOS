import Foundation

/// Spec §7.4, #190: the way out's restore, without the AX. `frames` decides where every parked
/// window goes; `run` makes every write at once and waits for all of them within one deadline.
/// The backend supplies the write; `AXWindowBackend.restoreAllForTermination` is the caller.
public enum TerminationRestore {
    /// Answers a write: called once, from any thread, with what the write came to.
    public typealias Done = @Sendable (Result<Void, BackendError>) -> Void
    public typealias Write = (WindowRef, CGRect, @escaping Done) -> Void

    static let fallbackSize = CGSize(width: 800, height: 600)

    /// Every window in `parked`, centred on its screen's visible frame at the size last observed
    /// (800×600 when none was), and every window in `stranded` (retired while parked, so in no
    /// workspace) at its recorded size on the main display. A window whose display has gone, or
    /// that no workspace holds, goes to the main display rather than being skipped. The size is
    /// clamped to the visible frame, so every frame lies inside one.
    ///
    /// Only parked windows move: a tiled window is already where the user can reach it.
    public static func frames(world: World, displays: [DisplayInfo], observed: [WindowRef: CGRect],
                              stranded: [WindowRef: CGRect], parked: Set<WindowRef>,
                              prePark: [WindowRef: CGRect] = [:]) -> [WindowRef: CGRect] {
        let validMain = displays.first { $0.isMain && $0.visibleFrame.width > 0 && $0.visibleFrame.height > 0 }
            ?? displays.first { $0.visibleFrame.width > 0 && $0.visibleFrame.height > 0 }
        guard let main = validMain else {
            // #235: when displays are offline/empty at quit, restore any saved `prePark`/`stranded`
            // frames we have; with none, return `[:]` cleanly.
            var out: [WindowRef: CGRect] = stranded
            for ref in parked {
                if let pre = prePark[ref] { out[ref] = pre }
            }
            return out
        }
        func centred(_ size: CGSize, on display: DisplayInfo) -> CGRect {
            let visible = display.visibleFrame
            return Reconciler.centered(size: CGSize(width: min(size.width, visible.width), height: min(size.height, visible.height)),
                                       in: visible)
        }
        var out: [WindowRef: CGRect] = [:]
        for (ref, frame) in stranded { out[ref] = centred(frame.size, on: main) }
        for ref in parked {
            let display = world.screenContaining(ref).flatMap { id in
                displays.first { $0.id == id && $0.visibleFrame.width > 0 && $0.visibleFrame.height > 0 }
            } ?? main
            out[ref] = centred(observed[ref]?.size ?? fallbackSize, on: display)
        }
        return out
    }

    /// One window's write, judged by where the window ends up rather than by the first AX error:
    /// `write` sets the frame (size, position, size), or only the position when the size is nil;
    /// `origin` reads where the window is. A window that refused the resize but took the move is
    /// back. One that answered with an error and did not move gets a position-only retry, and if
    /// that does not move it either, the retry's error is the answer: the app refused. A timeout or a
    /// window gone is final — a retry would only spend the deadline the app's other windows share.
    public static func place(_ frame: CGRect, write: (CGPoint, CGSize?) -> Result<Void, BackendError>,
                             origin: () -> CGPoint?) -> Result<Void, BackendError> {
        func landed() -> Bool { origin().map { abs($0.x - frame.minX) <= 1 && abs($0.y - frame.minY) <= 1 } ?? false }
        let first = write(frame.origin, frame.size)
        guard case .failure(.ax) = first else { return first }
        if landed() { return .success(()) }
        let retry = write(frame.origin, nil)
        return landed() ? .success(()) : retry
    }

    /// Hands every write out before waiting on any, then waits for them all until `deadline`
    /// (seconds) has passed. Returns each window whose write failed, with its error, or had not
    /// answered by then (`.timeout`); empty when every window is back. Nothing to write returns at
    /// once.
    public static func run(_ frames: [WindowRef: CGRect], deadline: TimeInterval, write: Write) -> [WindowRef: BackendError] {
        guard !frames.isEmpty else { return [:] }
        let outcome = Outcome(pending: Set(frames.keys))
        let group = DispatchGroup()
        for (ref, frame) in frames {
            group.enter()
            write(ref, frame) { result in
                outcome.answer(ref, result)
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + deadline)
        return outcome.failures
    }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: Set<WindowRef>
        private var failed: [WindowRef: BackendError] = [:]
        init(pending: Set<WindowRef>) { self.pending = pending }

        func answer(_ ref: WindowRef, _ result: Result<Void, BackendError>) {
            lock.withLock {
                pending.remove(ref)
                if case .failure(let e) = result { failed[ref] = e }
            }
        }

        var failures: [WindowRef: BackendError] {
            lock.withLock { failed.merging(pending.map { ($0, .timeout) }) { f, _ in f } }
        }
    }
}
