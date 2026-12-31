import Foundation

/// Two mutually exclusive modes for Bluetooth handlebar volume keys.
public enum HandlebarVolumeMode: String, CaseIterable, Equatable, Sendable {
    case nativeVolume
    case carPlayControl

    public var title: String {
        switch self {
        case .nativeVolume: return CWL("原车调音量")
        case .carPlayControl: return CWL("CarPlay 按键")
        }
    }

    public var shortTitle: String {
        switch self {
        case .nativeVolume: return CWL("原车音量")
        case .carPlayControl: return CWL("CarPlay 按键")
        }
    }

    public var toggled: HandlebarVolumeMode {
        self == .nativeVolume ? .carPlayControl : .nativeVolume
    }
}

/// Hardware volume-key gesture that switches between native volume and CarPlay control modes.
public enum HandlebarModeSwitchGesture: String, CaseIterable, Equatable, Sendable {
    case off
    case alternatePair
    case alternateTriple

    public var title: String {
        switch self {
        case .off: return CWL("关闭")
        case .alternatePair: return CWL("快按 音量＋/－ 交替")
        case .alternateTriple: return CWL("交替连按 3 下（＋－＋）")
        }
    }
}

/// Tracks the active volume-key mode and the optional inactivity auto-revert countdown.
public struct HandlebarVolumeModeState: Equatable, Sendable {
    public static let autoRevertOptions: [Int] = [0, 5, 10, 15, 30]

    public private(set) var mode: HandlebarVolumeMode
    public var autoRevertSeconds: Int
    public private(set) var revertDeadline: TimeInterval?

    public var isAutoRevertArmed: Bool {
        mode == .nativeVolume && revertDeadline != nil
    }

    public init(mode: HandlebarVolumeMode = .nativeVolume, autoRevertSeconds: Int = 0) {
        self.mode = mode
        self.autoRevertSeconds = max(0, autoRevertSeconds)
        self.revertDeadline = nil
    }

    /// Switches to `newMode`. Returns `true` when the active mode actually changed.
    /// Auto-revert is only armed when transitioning from `.carPlayControl` into `.nativeVolume`.
    @discardableResult
    public mutating func setMode(_ newMode: HandlebarVolumeMode, now: TimeInterval, allowAutoRevert: Bool = true) -> Bool {
        let previous = mode
        if newMode == previous {
            if newMode == .nativeVolume && !allowAutoRevert {
                revertDeadline = nil
            }
            return false
        }
        mode = newMode
        if previous == .carPlayControl && newMode == .nativeVolume && allowAutoRevert && autoRevertSeconds > 0 {
            revertDeadline = now + TimeInterval(autoRevertSeconds)
        } else {
            revertDeadline = nil
        }
        return true
    }

    @discardableResult
    public mutating func toggle(now: TimeInterval, allowAutoRevert: Bool = true) -> HandlebarVolumeMode {
        let next = mode.toggled
        _ = setMode(next, now: now, allowAutoRevert: allowAutoRevert)
        return next
    }

    /// Extends the pending auto-revert countdown when the user manually adjusts native volume.
    @discardableResult
    public mutating func noteNativeVolumeActivity(now: TimeInterval) -> Bool {
        guard mode == .nativeVolume, revertDeadline != nil, autoRevertSeconds > 0 else { return false }
        revertDeadline = now + TimeInterval(autoRevertSeconds)
        return true
    }

    /// Advances the countdown clock. Returns `true` when it automatically reverted to `.carPlayControl`.
    @discardableResult
    public mutating func tick(now: TimeInterval) -> Bool {
        guard mode == .nativeVolume, let deadline = revertDeadline, now >= deadline else { return false }
        mode = .carPlayControl
        revertDeadline = nil
        return true
    }

    public func remainingRevertSeconds(now: TimeInterval) -> Int? {
        guard mode == .nativeVolume, let deadline = revertDeadline else { return nil }
        return max(0, Int(ceil(deadline - now)))
    }

    public mutating func updateAutoRevertSeconds(_ seconds: Int, now: TimeInterval) {
        autoRevertSeconds = max(0, seconds)
        if autoRevertSeconds == 0 {
            revertDeadline = nil
        } else if isAutoRevertArmed {
            revertDeadline = now + TimeInterval(autoRevertSeconds)
        }
    }

    public mutating func cancelAutoRevert() {
        revertDeadline = nil
    }

    public mutating func clearAutoRevert() {
        revertDeadline = nil
    }
}

/// Pure tap/gesture recognizer for both native-volume and CarPlay-control modes.
public struct HandlebarVolumeGestureEngine: Equatable, Sendable {
    public static let doubleTapWindow: TimeInterval = 0.28
    public static let alternateWindow: TimeInterval = 0.38

    public enum NativeTapResult: Equatable, Sendable {
        case passthrough
        case toggleMode
    }

    public enum CarPlayTapEvent: Equatable, Sendable {
        case single(up: Bool)
        case double(up: Bool)
    }

    public struct CarPlayTapResult: Equatable, Sendable {
        public let events: [CarPlayTapEvent]
        public let toggleMode: Bool
        public let pendingDelay: TimeInterval?

        public init(events: [CarPlayTapEvent] = [], toggleMode: Bool = false, pendingDelay: TimeInterval? = nil) {
            self.events = events
            self.toggleMode = toggleMode
            self.pendingDelay = pendingDelay
        }
    }

    private struct Tap: Equatable, Sendable {
        let up: Bool
        let at: TimeInterval
    }

    // Native mode tracking
    private var nativeLastTap: Tap?
    private var nativeAlternateStreak: Int = 0

    // CarPlay mode tracking (up to 2 buffered taps when waiting for a 3-tap alternate gesture)
    private var carPlayPending: [Tap] = []

    public init() {}

    public mutating func reset() {
        nativeLastTap = nil
        nativeAlternateStreak = 0
        carPlayPending = []
    }

    public mutating func ingestNativeTap(
        up: Bool,
        now: TimeInterval,
        gesture: HandlebarModeSwitchGesture
    ) -> NativeTapResult {
        switch gesture {
        case .off:
            nativeLastTap = nil
            nativeAlternateStreak = 0
            return .passthrough

        case .alternatePair:
            defer { nativeLastTap = Tap(up: up, at: now) }
            if let last = nativeLastTap, last.up != up, (now - last.at) <= Self.alternateWindow {
                nativeLastTap = nil
                nativeAlternateStreak = 0
                return .toggleMode
            }
            return .passthrough

        case .alternateTriple:
            if let last = nativeLastTap, last.up != up, (now - last.at) <= Self.alternateWindow {
                nativeAlternateStreak += 1
                if nativeAlternateStreak >= 3 {
                    nativeLastTap = nil
                    nativeAlternateStreak = 0
                    return .toggleMode
                }
                nativeLastTap = Tap(up: up, at: now)
            } else {
                nativeAlternateStreak = 1
                nativeLastTap = Tap(up: up, at: now)
            }
            return .passthrough
        }
    }

    public mutating func ingestCarPlayTap(
        up: Bool,
        now: TimeInterval,
        hasDoubleForCurrent: Bool,
        hasDoubleForOpposite: Bool,
        gesture: HandlebarModeSwitchGesture
    ) -> CarPlayTapResult {
        var flushed: [CarPlayTapEvent] = []
        if let last = carPlayPending.last {
            let maxWindow = gesture == .off ? Self.doubleTapWindow : Self.alternateWindow
            if (now - last.at) > maxWindow {
                flushed.append(contentsOf: carPlayPending.map { .single(up: $0.up) })
                carPlayPending = []
            }
        }

        switch gesture {
        case .off:
            if let first = carPlayPending.first {
                carPlayPending = []
                if first.up == up {
                    if hasDoubleForCurrent {
                        flushed.append(.double(up: up))
                    } else {
                        flushed.append(.single(up: first.up))
                        flushed.append(.single(up: up))
                    }
                    return CarPlayTapResult(events: flushed)
                }
                flushed.append(.single(up: first.up))
            }
            if hasDoubleForCurrent {
                carPlayPending = [Tap(up: up, at: now)]
                return CarPlayTapResult(events: flushed, pendingDelay: Self.doubleTapWindow)
            }
            flushed.append(.single(up: up))
            return CarPlayTapResult(events: flushed)

        case .alternatePair:
            if let first = carPlayPending.first {
                carPlayPending = []
                if first.up != up {
                    // Alternating pair cancels the buffered single tap and toggles mode.
                    return CarPlayTapResult(events: flushed, toggleMode: true)
                }
                if hasDoubleForCurrent {
                    flushed.append(.double(up: up))
                } else {
                    flushed.append(.single(up: first.up))
                    flushed.append(.single(up: up))
                }
                return CarPlayTapResult(events: flushed)
            }
            carPlayPending = [Tap(up: up, at: now)]
            return CarPlayTapResult(events: flushed, pendingDelay: Self.doubleTapWindow)

        case .alternateTriple:
            if carPlayPending.isEmpty {
                carPlayPending = [Tap(up: up, at: now)]
                return CarPlayTapResult(events: flushed, pendingDelay: Self.doubleTapWindow)
            }
            if carPlayPending.count == 1 {
                let first = carPlayPending[0]
                if first.up == up {
                    carPlayPending = []
                    if hasDoubleForCurrent {
                        flushed.append(.double(up: up))
                    } else {
                        flushed.append(.single(up: first.up))
                        flushed.append(.single(up: up))
                    }
                    return CarPlayTapResult(events: flushed)
                }
                carPlayPending.append(Tap(up: up, at: now))
                return CarPlayTapResult(events: flushed, pendingDelay: Self.alternateWindow)
            }
            let first = carPlayPending[0]
            let second = carPlayPending[1]
            carPlayPending = []
            if second.up != up {
                // First -> Second -> Third all alternate (+-+ or -+-).
                return CarPlayTapResult(events: flushed, toggleMode: true)
            }
            // Pattern like +--, flush the first tap and resolve the trailing pair.
            flushed.append(.single(up: first.up))
            if hasDoubleForCurrent {
                flushed.append(.double(up: up))
            } else {
                flushed.append(.single(up: second.up))
                flushed.append(.single(up: up))
            }
            return CarPlayTapResult(events: flushed)
        }
    }

    public mutating func flushCarPlayTimeout(now: TimeInterval) -> [CarPlayTapEvent] {
        guard !carPlayPending.isEmpty else { return [] }
        let events = carPlayPending.map { CarPlayTapEvent.single(up: $0.up) }
        carPlayPending = []
        return events
    }
}
