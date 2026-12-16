import Foundation

public enum SpeedVolumeBand: String, Equatable, Sendable {
    case unknown
    case low
    case high
}

public struct SpeedVolumeSettings: Equatable, Sendable {
    public var enabled: Bool
    public var lowSpeedKmh: Double
    public var hysteresisKmh: Double
    public var lowVolumePercent: Int
    public var highVolumePercent: Int
    public var confirmationDelaySeconds: TimeInterval
    public var minimumSwitchInterval: TimeInterval
    public var smoothingAlpha: Double

    public var highSpeedKmh: Double {
        lowSpeedKmh + max(0, hysteresisKmh)
    }

    public var lowVolume: Float {
        Float(min(max(lowVolumePercent, 0), 100)) / 100
    }

    public var highVolume: Float {
        Float(min(max(highVolumePercent, 0), 100)) / 100
    }

    public init(
        enabled: Bool = true,
        lowSpeedKmh: Double = 10,
        hysteresisKmh: Double = 2,
        lowVolumePercent: Int = 20,
        highVolumePercent: Int = 70,
        confirmationDelaySeconds: TimeInterval = 0.8,
        minimumSwitchInterval: TimeInterval = 2.0,
        smoothingAlpha: Double = 0.8
    ) {
        self.enabled = enabled
        self.lowSpeedKmh = max(0, lowSpeedKmh)
        self.hysteresisKmh = max(0, hysteresisKmh)
        self.lowVolumePercent = min(max(lowVolumePercent, 0), 100)
        self.highVolumePercent = min(max(highVolumePercent, 0), 100)
        self.confirmationDelaySeconds = max(0, confirmationDelaySeconds)
        self.minimumSwitchInterval = max(0, minimumSwitchInterval)
        self.smoothingAlpha = min(max(smoothingAlpha, 0.1), 1.0)
    }
}

public struct SpeedVolumeAction: Equatable, Sendable {
    public let band: SpeedVolumeBand
    public let targetVolume: Float
    public let targetPercent: Int
    public let speedKmh: Double
}

public struct SpeedVolumeEngine: Equatable, Sendable {
    public private(set) var band: SpeedVolumeBand = .unknown
    public private(set) var smoothedSpeedKmh: Double?
    private var pendingBand: SpeedVolumeBand?
    private var pendingSince: TimeInterval?
    private var lastSwitchAt: TimeInterval?

    public init() {}

    public mutating func reset() {
        band = .unknown
        smoothedSpeedKmh = nil
        pendingBand = nil
        pendingSince = nil
        lastSwitchAt = nil
    }

    public mutating func ingest(
        speedMetersPerSecond: Double,
        speedAccuracy: Double,
        horizontalAccuracy: Double,
        sampleAgeSeconds: TimeInterval,
        now: TimeInterval,
        settings: SpeedVolumeSettings
    ) -> SpeedVolumeAction? {
        guard settings.enabled else { return nil }
        guard speedMetersPerSecond >= 0,
              horizontalAccuracy >= 0, horizontalAccuracy <= 65,
              abs(sampleAgeSeconds) <= 10 else {
            return nil
        }
        if speedAccuracy >= 0 && speedAccuracy > 8 {
            return nil
        }
        if speedAccuracy < 0 && horizontalAccuracy > 35 {
            return nil
        }

        let rawKmh = max(0, speedMetersPerSecond * 3.6)
        let smoothed: Double
        if let previous = smoothedSpeedKmh {
            let alpha = settings.smoothingAlpha
            smoothed = previous * (1 - alpha) + rawKmh * alpha
        } else {
            smoothed = rawKmh
        }
        smoothedSpeedKmh = smoothed

        let desired: SpeedVolumeBand
        switch band {
        case .unknown, .high:
            desired = smoothed <= settings.lowSpeedKmh ? .low : .high
        case .low:
            desired = smoothed >= settings.highSpeedKmh ? .high : .low
        }

        guard desired != band else {
            pendingBand = nil
            pendingSince = nil
            return nil
        }

        if band == .unknown {
            return commit(desired, at: now, speedKmh: smoothed, settings: settings)
        }

        if pendingBand != desired {
            pendingBand = desired
            pendingSince = now
            guard settings.confirmationDelaySeconds <= 0, cooldownElapsed(at: now, settings: settings) else {
                return nil
            }
            return commit(desired, at: now, speedKmh: smoothed, settings: settings)
        }

        let heldFor = now - (pendingSince ?? now)
        guard heldFor >= settings.confirmationDelaySeconds,
              cooldownElapsed(at: now, settings: settings) else {
            return nil
        }
        return commit(desired, at: now, speedKmh: smoothed, settings: settings)
    }

    private func cooldownElapsed(at now: TimeInterval, settings: SpeedVolumeSettings) -> Bool {
        guard let lastSwitchAt else { return true }
        return (now - lastSwitchAt) >= settings.minimumSwitchInterval
    }

    private mutating func commit(
        _ newBand: SpeedVolumeBand,
        at now: TimeInterval,
        speedKmh: Double,
        settings: SpeedVolumeSettings
    ) -> SpeedVolumeAction {
        band = newBand
        lastSwitchAt = now
        pendingBand = nil
        pendingSince = nil
        let targetVolume = newBand == .low ? settings.lowVolume : settings.highVolume
        let targetPercent = newBand == .low ? settings.lowVolumePercent : settings.highVolumePercent
        return SpeedVolumeAction(
            band: newBand,
            targetVolume: targetVolume,
            targetPercent: targetPercent,
            speedKmh: speedKmh
        )
    }
}
