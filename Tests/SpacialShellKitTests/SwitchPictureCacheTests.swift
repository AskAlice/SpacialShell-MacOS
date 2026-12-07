import Testing
import Foundation
@testable import SpacialShellKit

/// #97: stale-while-revalidate and the capture budget.
@Suite struct SwitchPictureCacheTests {
    typealias Cache = SwitchPictureCache<String>
    let t0 = ContinuousClock.now

    func key(_ id: WindowID, x: CGFloat = 0, display: DisplayID = "D1") -> SwitchPictureKey {
        let r = CGRect(x: x, y: 0, width: 100, height: 100)
        return SwitchPictureKey(Transition(display: display, viewport: r,
                                           moves: [.init(ref: WindowRef(id: id, pid: 1), from: r, to: r)]))
    }

    @Test func aSetOfAnyAgeFliesButIsRefreshed() {
        var c = Cache()
        c.add(key(1), "old", taken: t0)
        #expect(!c.needsRefresh(key(1), now: t0 + .seconds(1)))
        // #207: the prefetch follows every reconcile pass; a set seconds old is not taken again.
        #expect(!c.needsRefresh(key(1), now: t0 + .seconds(10)))
        #expect(c.needsRefresh(key(1), now: t0 + Cache.freshFor), "the prefetch takes it again")
        #expect(c.take(key(1)) == "old", "however old, it still flies")
        #expect(c.needsRefresh(key(2), now: t0), "never seen")
    }

    @Test func aDifferentArrangementIsADifferentKey() {
        var c = Cache()
        c.add(key(1), "a", taken: t0)
        #expect(c.take(key(1, x: 50)) == nil)
        #expect(c.take(key(1, display: "D2")) == nil)
    }

    @Test func theNewestSetWinsAndALateOneDoesNotReplaceIt() {
        var c = Cache()
        c.add(key(1), "flown", taken: t0)
        c.prefetch(key(1), "refreshed", taken: t0 + .seconds(5))
        #expect(c.take(key(1)) == "refreshed", "a stale flown set must not shadow a fresh prefetch")
        c.add(key(1), "late", taken: t0 + .seconds(1))
        #expect(c.take(key(1)) == "refreshed")
    }

    @Test func flownSetsAreCappedMostRecentlyUsedFirst() {
        var c = Cache()
        for i in 1...WindowID(Cache.kept) { c.add(key(i), "\(i)", taken: t0) }
        _ = c.take(key(1))                                  // 2 is now the least recently used
        c.add(key(99), "new", taken: t0)
        #expect(c.take(key(2)) == nil)
        #expect(c.take(key(1)) == "1")
        #expect(c.take(key(99)) == "new")
    }

    @Test func prefetchesNoPredictionWantsGo() {
        var c = Cache()
        c.prefetch(key(1), "a", taken: t0)
        c.prefetch(key(2), "b", taken: t0)
        c.keepPrefetches([key(2)])
        #expect(c.take(key(1)) == nil)
        #expect(c.take(key(2)) == "b")
    }

    /// #210: the prefetch follows every reconcile pass, and the backstop refresh makes one every
    /// 2 s. A key whose capture failed (a window the window server does not list, one picture that
    /// did not come back) was tried again on every one of them — two window-server listings each,
    /// most of the shell's idle CPU. A try counts like a picture: not again for `freshFor`.
    @Test func aFailedTryIsNotRetriedUntilFreshForHasPassed() {
        var c = Cache()
        c.tried(key(1), at: t0)
        #expect(!c.needsRefresh(key(1), now: t0 + .seconds(2)), "retried on the next pass")
        #expect(c.needsRefresh(key(1), now: t0 + Cache.freshFor))
        #expect(c.needsRefresh(key(2), now: t0 + .seconds(2)), "only that key")
    }

    /// #210: a stale set whose re-take just failed is not retried every pass either.
    @Test func aStaleSetWithAFailedRetakeWaits() {
        var c = Cache()
        c.prefetch(key(1), "old", taken: t0)
        c.tried(key(1), at: t0 + Cache.freshFor)
        #expect(!c.needsRefresh(key(1), now: t0 + Cache.freshFor + .seconds(2)))
        #expect(c.take(key(1)) == "old", "still flies")
    }

    /// #210: tries of keys no prediction wants are forgotten with their prefetches.
    @Test func triesNoPredictionWantsAreForgotten() {
        var c = Cache()
        c.tried(key(1), at: t0)
        c.keepPrefetches([key(2)])
        #expect(c.needsRefresh(key(1), now: t0 + .seconds(1)))
    }

    @Test func aTaskWithinBudgetGivesItsValue() async {
        let fast = Task { 7 }
        #expect(await fast.value(within: .seconds(5)) == 7)
    }

    @Test func anOverrunReturnsNilAtTheBudgetAndTheTaskRunsOn() async {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let slow = Task { () -> Int in
            for await _ in gate { break }
            return 7
        }
        let started = ContinuousClock.now
        #expect(await slow.value(within: .milliseconds(50)) == nil)
        // A hang detector, not a latency check: waiting for `slow` would never end, since the gate
        // only opens below. 5 s flaked on a loaded CI runner where the whole suite stalled ~5 s.
        #expect(ContinuousClock.now - started < .seconds(30), "it stopped waiting at the budget")
        open.yield(); open.finish()
        #expect(await slow.value == 7, "the late value still arrives, for the cache")
    }

    @Test func componentCacheReusesWindowAndBackdropAcrossDirectionsAndTabs() {
        var c = SwitchComponentCache<String>()
        let vp = CGRect(x: 48, y: 34, width: 1392, height: 866)
        let full = CGRect(x: 56, y: 42, width: 1376, height: 850)
        let step = full.width + 8

        // Fn+D: w1 -> w2 (w1 leaves left, w2 arrives from right).
        let right = Transition(display: "D1", viewport: vp, moves: [
            .init(ref: WindowRef(id: 1, pid: 1), from: full, to: full.offsetBy(dx: -step, dy: 0)),
            .init(ref: WindowRef(id: 2, pid: 1), from: full.offsetBy(dx: step, dy: 0), to: full),
        ])
        c.putBackdrop(SwitchBackdropKey(right), "bg-D1", taken: t0)
        c.putWindow(SwitchWindowKey(id: 1, size: full.size), "img-1", taken: t0)
        c.putWindow(SwitchWindowKey(id: 2, size: full.size), "img-2", taken: t0)

        // Fn+A back: w2 -> w1 (opposite `from` origins, yet identical window sizes and backdrop).
        let left = Transition(display: "D1", viewport: vp, moves: [
            .init(ref: WindowRef(id: 2, pid: 1), from: full, to: full.offsetBy(dx: step, dy: 0)),
            .init(ref: WindowRef(id: 1, pid: 1), from: full.offsetBy(dx: -step, dy: 0), to: full),
        ])
        #expect(c.backdrop(SwitchBackdropKey(left)) == "bg-D1")
        #expect(c.window(SwitchWindowKey(id: 1, size: full.size)) == "img-1")
        #expect(c.window(SwitchWindowKey(id: 2, size: full.size)) == "img-2")

        // Fn+S to another workspace on D1 shares the exact same empty-stationary backdrop.
        let down = Transition(display: "D1", viewport: vp, moves: [
            .init(ref: WindowRef(id: 2, pid: 1), from: full, to: full.offsetBy(dx: 0, dy: -vp.height)),
            .init(ref: WindowRef(id: 9, pid: 2), from: full.offsetBy(dx: 0, dy: vp.height), to: full),
        ])
        #expect(c.backdrop(SwitchBackdropKey(down)) == "bg-D1")

        // A stationary floating window produces a distinct backdrop key so it never leaks across rows.
        let withFloat = Transition(display: "D1", viewport: vp, moves: right.moves,
                                   stationary: [99: CGRect(x: 200, y: 200, width: 400, height: 300)])
        #expect(c.backdrop(SwitchBackdropKey(withFloat)) == nil)
    }
}
