import XCTest
@testable import TDSCarKitCore

final class HandlebarVolumeModeTests: XCTestCase {
    func testModeToggleAndPersistenceRawValues() {
        XCTAssertEqual(HandlebarVolumeMode.nativeVolume.toggled, .carPlayControl)
        XCTAssertEqual(HandlebarVolumeMode.carPlayControl.toggled, .nativeVolume)
        XCTAssertEqual(HandlebarVolumeMode(rawValue: "nativeVolume"), .nativeVolume)
        XCTAssertEqual(HandlebarVolumeMode(rawValue: "carPlayControl"), .carPlayControl)
    }

    func testAutoRevertArmsOnlyFromCarPlayToNative() {
        var state = HandlebarVolumeModeState(mode: .nativeVolume, autoRevertSeconds: 10)
        XCTAssertFalse(state.isAutoRevertArmed)
        XCTAssertFalse(state.setMode(.nativeVolume, now: 100))
        XCTAssertFalse(state.isAutoRevertArmed)

        XCTAssertTrue(state.setMode(.carPlayControl, now: 101))
        XCTAssertFalse(state.isAutoRevertArmed)

        XCTAssertTrue(state.setMode(.nativeVolume, now: 105))
        XCTAssertTrue(state.isAutoRevertArmed)
        XCTAssertEqual(state.remainingRevertSeconds(now: 105), 10)
        XCTAssertEqual(state.remainingRevertSeconds(now: 108.2), 7)

        // Manual activity extends the deadline.
        XCTAssertTrue(state.noteNativeVolumeActivity(now: 112))
        XCTAssertEqual(state.remainingRevertSeconds(now: 112), 10)
        XCTAssertFalse(state.tick(now: 121.9))
        XCTAssertEqual(state.mode, .nativeVolume)

        XCTAssertTrue(state.tick(now: 122.0))
        XCTAssertEqual(state.mode, .carPlayControl)
        XCTAssertFalse(state.isAutoRevertArmed)
    }

    func testAutoRevertCancelAndZeroDuration() {
        var state = HandlebarVolumeModeState(mode: .carPlayControl, autoRevertSeconds: 15)
        state.setMode(.nativeVolume, now: 10)
        XCTAssertTrue(state.isAutoRevertArmed)

        state.cancelAutoRevert()
        XCTAssertFalse(state.isAutoRevertArmed)
        XCTAssertFalse(state.noteNativeVolumeActivity(now: 12))
        XCTAssertFalse(state.tick(now: 100))
        XCTAssertEqual(state.mode, .nativeVolume)

        state.setMode(.carPlayControl, now: 101)
        state.setMode(.nativeVolume, now: 102)
        state.updateAutoRevertSeconds(0, now: 103)
        XCTAssertFalse(state.isAutoRevertArmed)
        XCTAssertFalse(state.tick(now: 200))
    }

    func testAutoRevertDisabledWhenNotAllowed() {
        var state = HandlebarVolumeModeState(mode: .carPlayControl, autoRevertSeconds: 10)
        state.setMode(.nativeVolume, now: 50, allowAutoRevert: false)
        XCTAssertEqual(state.mode, .nativeVolume)
        XCTAssertFalse(state.isAutoRevertArmed)
        XCTAssertFalse(state.tick(now: 100))
    }

    func testNativeModeGesturesNeverInterfereWithSameDirection() {
        var engine = HandlebarVolumeGestureEngine()
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 1.0, gesture: .off), .passthrough)
        XCTAssertEqual(engine.ingestNativeTap(up: false, now: 1.1, gesture: .off), .passthrough)

        engine.reset()
        // Same-direction spam never toggles.
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 1.0, gesture: .alternatePair), .passthrough)
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 1.1, gesture: .alternatePair), .passthrough)
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 1.2, gesture: .alternatePair), .passthrough)

        // Opposite outside window does not toggle.
        XCTAssertEqual(engine.ingestNativeTap(up: false, now: 2.0, gesture: .alternatePair), .passthrough)
        // Opposite inside window toggles.
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 2.2, gesture: .alternatePair), .toggleMode)
        // State must be reset after toggle so an immediate opposite tap does not re-trigger.
        XCTAssertEqual(engine.ingestNativeTap(up: false, now: 2.3, gesture: .alternatePair), .passthrough)

        // Triple alternate requires 3 alternating taps.
        engine.reset()
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 1.0, gesture: .alternateTriple), .passthrough)
        XCTAssertEqual(engine.ingestNativeTap(up: false, now: 1.2, gesture: .alternateTriple), .passthrough)
        XCTAssertEqual(engine.ingestNativeTap(up: true, now: 1.4, gesture: .alternateTriple), .toggleMode)
    }

    func testCarPlayModeOffMatchesLegacyBehavior() {
        var engine = HandlebarVolumeGestureEngine()
        // No double action -> immediate single tap.
        let r1 = engine.ingestCarPlayTap(up: true, now: 1.0, hasDoubleForCurrent: false, hasDoubleForOpposite: false, gesture: .off)
        XCTAssertEqual(r1.events, [.single(up: true)])
        XCTAssertNil(r1.pendingDelay)
        XCTAssertFalse(r1.toggleMode)

        // With double action -> buffered then double.
        let r2 = engine.ingestCarPlayTap(up: true, now: 2.0, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .off)
        XCTAssertTrue(r2.events.isEmpty)
        XCTAssertNotNil(r2.pendingDelay)
        let r3 = engine.ingestCarPlayTap(up: true, now: 2.15, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .off)
        XCTAssertEqual(r3.events, [.double(up: true)])
        XCTAssertNil(r3.pendingDelay)

        // Opposite tap flushes first single and fires second immediately if no double.
        let r4 = engine.ingestCarPlayTap(up: true, now: 3.0, hasDoubleForCurrent: true, hasDoubleForOpposite: false, gesture: .off)
        XCTAssertTrue(r4.events.isEmpty)
        let r5 = engine.ingestCarPlayTap(up: false, now: 3.1, hasDoubleForCurrent: false, hasDoubleForOpposite: true, gesture: .off)
        XCTAssertEqual(r5.events, [.single(up: true), .single(up: false)])
    }

    func testCarPlayModeAlternatePairCancelsSingleAndToggles() {
        var engine = HandlebarVolumeGestureEngine()
        // Even without double mapping, alternatePair buffers the first tap.
        let r1 = engine.ingestCarPlayTap(up: true, now: 1.0, hasDoubleForCurrent: false, hasDoubleForOpposite: false, gesture: .alternatePair)
        XCTAssertTrue(r1.events.isEmpty)
        XCTAssertNotNil(r1.pendingDelay)

        // Opposite tap within alternateWindow cancels single tap and toggles mode.
        let r2 = engine.ingestCarPlayTap(up: false, now: 1.2, hasDoubleForCurrent: false, hasDoubleForOpposite: false, gesture: .alternatePair)
        XCTAssertTrue(r2.events.isEmpty)
        XCTAssertTrue(r2.toggleMode)
        XCTAssertNil(r2.pendingDelay)

        // Single tap emits after timeout.
        let r3 = engine.ingestCarPlayTap(up: false, now: 2.0, hasDoubleForCurrent: false, hasDoubleForOpposite: false, gesture: .alternatePair)
        XCTAssertTrue(r3.events.isEmpty)
        XCTAssertEqual(engine.flushCarPlayTimeout(now: 2.3), [.single(up: false)])

        // Same-direction pair fires double when mapped.
        _ = engine.ingestCarPlayTap(up: true, now: 3.0, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternatePair)
        let r4 = engine.ingestCarPlayTap(up: true, now: 3.15, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternatePair)
        XCTAssertEqual(r4.events, [.double(up: true)])
        XCTAssertFalse(r4.toggleMode)
    }

    func testCarPlayModeAlternateTripleToggleAndTimeoutFlush() {
        var engine = HandlebarVolumeGestureEngine()
        let r1 = engine.ingestCarPlayTap(up: true, now: 1.0, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternateTriple)
        XCTAssertTrue(r1.events.isEmpty)
        let r2 = engine.ingestCarPlayTap(up: false, now: 1.15, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternateTriple)
        XCTAssertTrue(r2.events.isEmpty)
        XCTAssertFalse(r2.toggleMode)
        let r3 = engine.ingestCarPlayTap(up: true, now: 1.3, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternateTriple)
        XCTAssertTrue(r3.events.isEmpty)
        XCTAssertTrue(r3.toggleMode)

        // Timeout after 2 alternating taps flushes both singles in order.
        _ = engine.ingestCarPlayTap(up: false, now: 2.0, hasDoubleForCurrent: false, hasDoubleForOpposite: false, gesture: .alternateTriple)
        _ = engine.ingestCarPlayTap(up: true, now: 2.15, hasDoubleForCurrent: false, hasDoubleForOpposite: false, gesture: .alternateTriple)
        XCTAssertEqual(engine.flushCarPlayTimeout(now: 2.6), [.single(up: false), .single(up: true)])

        // + - - flushes first single and double-taps the trailing pair.
        _ = engine.ingestCarPlayTap(up: true, now: 3.0, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternateTriple)
        _ = engine.ingestCarPlayTap(up: false, now: 3.1, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternateTriple)
        let r4 = engine.ingestCarPlayTap(up: false, now: 3.25, hasDoubleForCurrent: true, hasDoubleForOpposite: true, gesture: .alternateTriple)
        XCTAssertEqual(r4.events, [.single(up: true), .double(up: false)])
        XCTAssertFalse(r4.toggleMode)
    }
}
