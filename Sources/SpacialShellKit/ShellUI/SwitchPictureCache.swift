import CoreGraphics
import Foundation

/// One display's share of a switch: which windows move, from where. A different arrangement of the
/// same windows is a different key, so pictures are never stretched over another layout.
public struct SwitchPictureKey: Equatable, Sendable {
    public let display: DisplayID, ids: [WindowID], from: [CGRect]
    public init(_ t: Transition) {
        let ms = t.moves.sorted { $0.ref.id < $1.ref.id }
        display = t.display; ids = ms.map(\.ref.id); from = ms.map(\.from)
    }
}

/// #77, #97: the switch overlay's memory of the pictures it flew and prefetched. Pure policy — the
/// images and their capture live in the UI layer's `SwitchOverlay`, which instantiates this.
///
/// Stale-while-revalidate (#97): a switch flies the newest set it has for its key, however old. A
/// slightly stale picture during a 200 ms slide is barely visible; a capture you can feel before
/// anything moves is worse. `needsRefresh` tells the prefetch, after landing, which sets to take
/// again. A key comes from the store's world, so its windows still exist; the memory a closed
/// window's set holds is bounded by `kept` and by `keepPrefetches`.
public struct SwitchPictureCache<Pictures> {
    public typealias Key = SwitchPictureKey

    /// How many sets that switches flew are kept, most recently used first.
    // ponytail: up to ~7 sets of full-viewport backdrops (tens of MB each on a 5K display); share
    // one backdrop per display if memory shows up.
    public static var kept: Int { 3 }
    /// Older than this, the prefetch takes a set again. It is still flown until then. The prefetch
    /// runs after every finished reconcile pass, which any window event starts: at 3 s it re-took
    /// every predicted switch every couple of seconds while idle (~140 captures a minute), each a
    /// screen-recording check in `tccd`, which piled them up, ran out of files and restarted —
    /// and its restarts put system prompts in front of the focused window (#207). The rail
    /// thumbnails' background `cadence` is the same trade.
    public static var freshFor: Duration { ThumbnailRefresh.cadence }

    private struct Entry { let key: Key; let pictures: Pictures; let taken: ContinuousClock.Instant }
    private var flown: [Entry] = []
    private var prefetched: [Entry] = []
    /// #210: when the prefetch last tried each key, whether or not a set came of it.
    private var tries: [(key: Key, at: ContinuousClock.Instant)] = []

    public init() {}

    private func newest(_ key: Key) -> Entry? {
        (flown + prefetched).filter { $0.key == key }.max { $0.taken < $1.taken }
    }

    /// The newest set for `key`, of any age. Reading it counts as flying it.
    public mutating func take(_ key: Key) -> Pictures? {
        guard let e = newest(key) else { return nil }
        prefetched.removeAll { $0.key == key }
        add(e.key, e.pictures, taken: e.taken)
        return e.pictures
    }

    /// No set for `key`, or only one taken `freshFor` or longer ago — and no try in that time
    /// either (#210): a capture that failed is not retried on every reconcile pass.
    public func needsRefresh(_ key: Key, now: ContinuousClock.Instant) -> Bool {
        if let t = tries.last(where: { $0.key == key }), now - t.at < Self.freshFor { return false }
        return newest(key).map { now - $0.taken >= Self.freshFor } ?? true
    }

    /// #210: the prefetch is about to capture `key`.
    public mutating func tried(_ key: Key, at: ContinuousClock.Instant) {
        tries.removeAll { $0.key == key }
        tries.append((key, at))
    }

    /// A set a switch flew or captured for itself, now the most recently used. A set taken before
    /// the one already held for its key (a slow capture landing late) does not replace it.
    public mutating func add(_ key: Key, _ pictures: Pictures, taken: ContinuousClock.Instant) {
        if let held = newest(key), held.taken > taken { return }
        flown.removeAll { $0.key == key }
        flown.insert(Entry(key: key, pictures: pictures, taken: taken), at: 0)
        flown = Array(flown.prefix(Self.kept))
    }

    /// A set taken ahead of time for a predicted switch.
    public mutating func prefetch(_ key: Key, _ pictures: Pictures, taken: ContinuousClock.Instant) {
        if let held = newest(key), held.taken > taken { return }
        prefetched.removeAll { $0.key == key }
        prefetched.append(Entry(key: key, pictures: pictures, taken: taken))
    }

    /// Drops the prefetches no prediction wants any more.
    public mutating func keepPrefetches(_ wanted: [Key]) {
        prefetched.removeAll { !wanted.contains($0.key) }
        tries.removeAll { !wanted.contains($0.key) }
    }

}

/// Component-level picture cache for `SwitchOverlay`: caches each window's texture by `(WindowID,
/// pointSize)` and each display's backdrop by `(DisplayID, viewport, stationaryWindows)` rather than
/// keying monolithic bundles by virtual off-screen `m.from` origins.
///
/// Consequences:
/// - Reversing direction (`Fn+D` then `Fn+A`, `Fn+S` then `Fn+W`), wrapping around a row, jumping
///   multiple tabs, and rapid mid-flight horizontal repeats (`w1 -> w2 -> w3 -> w4`) hit cached
///   window and backdrop images in `0 ms`.
/// - Prefetching all four `WASD` directions captures the display backdrop and active window at most
///   once instead of four times, cutting post-switch ScreenCaptureKit work by 4x-10x.
public struct SwitchWindowKey: Hashable, Sendable {
    public let id: WindowID
    public let width: Int
    public let height: Int
    public init(id: WindowID, size: CGSize) {
        self.id = id
        self.width = max(1, Int(size.width.rounded()))
        self.height = max(1, Int(size.height.rounded()))
    }
}

public struct SwitchBackdropKey: Hashable, Sendable {
    public struct Stationary: Hashable, Sendable {
        public let id: WindowID
        public let x: Int, y: Int, w: Int, h: Int
        public init(id: WindowID, frame: CGRect) {
            self.id = id
            self.x = Int(frame.origin.x.rounded()); self.y = Int(frame.origin.y.rounded())
            self.w = Int(frame.size.width.rounded()); self.h = Int(frame.size.height.rounded())
        }
    }
    public let display: DisplayID
    public let x: Int, y: Int, w: Int, h: Int
    public let stationary: [Stationary]

    public init(_ t: Transition) {
        self.display = t.display
        self.x = Int(t.viewport.origin.x.rounded()); self.y = Int(t.viewport.origin.y.rounded())
        self.w = Int(t.viewport.size.width.rounded()); self.h = Int(t.viewport.size.height.rounded())
        self.stationary = t.stationary.keys.sorted().compactMap { id in
            t.stationary[id].map { Stationary(id: id, frame: $0) }
        }
    }
}

public struct SwitchComponentCache<Image> {
    public static var windowCapacity: Int { 32 }
    public static var backdropCapacity: Int { 8 }
    public static var freshFor: Duration { ThumbnailRefresh.cadence }

    private struct Entry<K: Hashable> {
        let key: K
        var image: Image
        var taken: ContinuousClock.Instant
        var used: UInt64
    }

    private var windows: [SwitchWindowKey: Entry<SwitchWindowKey>] = [:]
    private var backdrops: [SwitchBackdropKey: Entry<SwitchBackdropKey>] = [:]
    private var windowTries: [SwitchWindowKey: ContinuousClock.Instant] = [:]
    private var backdropTries: [SwitchBackdropKey: ContinuousClock.Instant] = [:]
    private var tick: UInt64 = 0

    public init() {}

    public mutating func window(_ key: SwitchWindowKey) -> Image? {
        guard windows[key] != nil else { return nil }
        tick &+= 1
        windows[key]!.used = tick
        return windows[key]!.image
    }

    public mutating func backdrop(_ key: SwitchBackdropKey) -> Image? {
        guard backdrops[key] != nil else { return nil }
        tick &+= 1
        backdrops[key]!.used = tick
        return backdrops[key]!.image
    }

    public func needsWindowRefresh(_ key: SwitchWindowKey, now: ContinuousClock.Instant) -> Bool {
        if let t = windowTries[key], now - t < Self.freshFor { return false }
        guard let e = windows[key] else { return true }
        return now - e.taken >= Self.freshFor
    }

    public func needsBackdropRefresh(_ key: SwitchBackdropKey, now: ContinuousClock.Instant) -> Bool {
        if let t = backdropTries[key], now - t < Self.freshFor { return false }
        guard let e = backdrops[key] else { return true }
        return now - e.taken >= Self.freshFor
    }

    public mutating func triedWindow(_ key: SwitchWindowKey, at: ContinuousClock.Instant) {
        windowTries[key] = at
    }

    public mutating func triedBackdrop(_ key: SwitchBackdropKey, at: ContinuousClock.Instant) {
        backdropTries[key] = at
    }

    public mutating func putWindow(_ key: SwitchWindowKey, _ image: Image, taken: ContinuousClock.Instant) {
        tick &+= 1
        if let held = windows[key], held.taken > taken { windows[key]!.used = tick; return }
        windows[key] = Entry(key: key, image: image, taken: taken, used: tick)
        while windows.count > Self.windowCapacity,
              let oldest = windows.min(by: { $0.value.used < $1.value.used })?.key {
            windows[oldest] = nil
            windowTries[oldest] = nil
        }
    }

    public mutating func putBackdrop(_ key: SwitchBackdropKey, _ image: Image, taken: ContinuousClock.Instant) {
        tick &+= 1
        if let held = backdrops[key], held.taken > taken { backdrops[key]!.used = tick; return }
        backdrops[key] = Entry(key: key, image: image, taken: taken, used: tick)
        while backdrops.count > Self.backdropCapacity,
              let oldest = backdrops.min(by: { $0.value.used < $1.value.used })?.key {
            backdrops[oldest] = nil
            backdropTries[oldest] = nil
        }
    }
}

extension Task where Failure == Never, Success: Sendable {
    /// #97: the task's value if it finishes within `budget`, else nil. Either way the task runs on
    /// to the end — the caller stops waiting, it does not cancel.
    public func value(within budget: Duration) async -> Success? {
        let once = Once<Success?>()
        return await withCheckedContinuation { c in
            once.arm(c)
            Task<Void, Never> { once.resume(await self.value) }
            Task<Void, Never> { try? await Task<Never, Never>.sleep(for: budget); once.resume(nil) }
        }
    }
}

/// A continuation resumed by whichever side comes first.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var c: CheckedContinuation<T, Never>?
    func arm(_ continuation: CheckedContinuation<T, Never>) { lock.withLock { c = continuation } }
    func resume(_ value: T) {
        let taken = lock.withLock { () -> CheckedContinuation<T, Never>? in defer { c = nil }; return c }
        taken?.resume(returning: value)
    }
}
