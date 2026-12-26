import Foundation
import XCTest
@testable import TDSCarKitCore

final class SpeedVolumeRuleTests: XCTestCase {
    func testDefaultsMatchUserRequest() {
        let settings = SpeedVolumeSettings()
        XCTAssertTrue(settings.enabled)
        XCTAssertEqual(settings.lowSpeedKmh, 10)
        XCTAssertEqual(settings.highSpeedKmh, 12)
        XCTAssertEqual(settings.lowVolumePercent, 20)
        XCTAssertEqual(settings.highVolumePercent, 70)
        XCTAssertEqual(settings.lowVolume, 0.20, accuracy: 0.001)
        XCTAssertEqual(settings.highVolume, 0.70, accuracy: 0.001)
    }

    func testDropsTo20AtOrBelow10AndRisesTo70AboveThreshold() {
        let settings = SpeedVolumeSettings()
        var engine = SpeedVolumeEngine()

        // First valid riding sample at 25 km/h enters .high -> 70%.
        let startAction = engine.ingest(
            speedMetersPerSecond: 25.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 0,
            settings: settings
        )
        XCTAssertEqual(startAction?.band, .high)
        XCTAssertEqual(startAction?.targetPercent, 70)

        // Braking to 9 km/h begins EMA convergence toward <= 10 km/h.
        XCTAssertNil(engine.ingest(
            speedMetersPerSecond: 9.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 5.0,
            settings: settings
        ))
        // Smoothed speed crosses <= 10 km/h and starts confirmation timer.
        XCTAssertNil(engine.ingest(
            speedMetersPerSecond: 9.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 6.0,
            settings: settings
        ))
        // Sustained <= 10 km/h for >= 0.8s -> drops to 20%.
        let lowAction = engine.ingest(
            speedMetersPerSecond: 9.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 7.0,
            settings: settings
        )
        XCTAssertEqual(lowAction?.band, .low)
        XCTAssertEqual(lowAction?.targetPercent, 20)

        // Accelerating to 15 km/h starts confirmation window.
        XCTAssertNil(engine.ingest(
            speedMetersPerSecond: 15.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 10.0,
            settings: settings
        ))
        // Sustained >= 12 km/h for >= 0.8s -> rises back to 70%.
        let highAction = engine.ingest(
            speedMetersPerSecond: 15.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 11.0,
            settings: settings
        )
        XCTAssertEqual(highAction?.band, .high)
        XCTAssertEqual(highAction?.targetPercent, 70)
    }

    func testHysteresisPreventsJitterAround10Kmh() {
        let settings = SpeedVolumeSettings()
        var engine = SpeedVolumeEngine()

        // Start parked at 0 km/h -> .low (20%).
        let initial = engine.ingest(
            speedMetersPerSecond: 0,
            speedAccuracy: 0.5,
            horizontalAccuracy: 8.0,
            sampleAgeSeconds: 0.1,
            now: 0,
            settings: settings
        )
        XCTAssertEqual(initial?.band, .low)

        // Small GPS drift to 10.8 km/h and 11.4 km/h stays below 12 km/h recovery threshold.
        for offset in stride(from: 1.0, through: 6.0, by: 1.0) {
            XCTAssertNil(engine.ingest(
                speedMetersPerSecond: 11.2 / 3.6,
                speedAccuracy: 1.0,
                horizontalAccuracy: 10.0,
                sampleAgeSeconds: 0.2,
                now: offset,
                settings: settings
            ))
        }
        XCTAssertEqual(engine.band, .low)

        // Accelerate cleanly to 20 km/h and hold.
        _ = engine.ingest(speedMetersPerSecond: 20.0 / 3.6, speedAccuracy: 1.0, horizontalAccuracy: 10.0, sampleAgeSeconds: 0.2, now: 10.0, settings: settings)
        let enteredHigh = engine.ingest(speedMetersPerSecond: 20.0 / 3.6, speedAccuracy: 1.0, horizontalAccuracy: 10.0, sampleAgeSeconds: 0.2, now: 11.2, settings: settings)
        XCTAssertEqual(enteredHigh?.band, .high)

        // Brief 0.4s single-sample dip to 6 km/h does not drop volume back to 20%.
        XCTAssertNil(engine.ingest(
            speedMetersPerSecond: 6.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 15.0,
            settings: settings
        ))
        XCTAssertNil(engine.ingest(
            speedMetersPerSecond: 20.0 / 3.6,
            speedAccuracy: 1.0,
            horizontalAccuracy: 10.0,
            sampleAgeSeconds: 0.2,
            now: 15.4,
            settings: settings
        ))
        XCTAssertEqual(engine.band, .high)
    }

    func testInvalidGPSReadingsAreIgnored() {
        let settings = SpeedVolumeSettings()
        var engine = SpeedVolumeEngine()

        XCTAssertNil(engine.ingest(speedMetersPerSecond: -1, speedAccuracy: 1, horizontalAccuracy: 10, sampleAgeSeconds: 0, now: 1, settings: settings))
        XCTAssertNil(engine.ingest(speedMetersPerSecond: 5, speedAccuracy: 1, horizontalAccuracy: 100, sampleAgeSeconds: 0, now: 2, settings: settings))
        XCTAssertNil(engine.ingest(speedMetersPerSecond: 5, speedAccuracy: 12, horizontalAccuracy: 10, sampleAgeSeconds: 0, now: 3, settings: settings))
        XCTAssertNil(engine.ingest(speedMetersPerSecond: 5, speedAccuracy: 1, horizontalAccuracy: 10, sampleAgeSeconds: 15, now: 4, settings: settings))
        XCTAssertNil(engine.ingest(speedMetersPerSecond: 5, speedAccuracy: -1, horizontalAccuracy: 40, sampleAgeSeconds: 0, now: 5, settings: settings))
        XCTAssertEqual(engine.band, .unknown)
        XCTAssertNil(engine.smoothedSpeedKmh)
    }

    func testBatchedLocationsWithSequentialTimestampsTriggerCleanly() {
        let settings = SpeedVolumeSettings()
        var engine = SpeedVolumeEngine()

        // Simulate iOS delivering sequential timestamps together in one batch.
        let batch: [(speedKmh: Double, age: TimeInterval, sampleNow: TimeInterval)] = [
            (25, 7.0, 100.0),
            (9, 2.0, 105.0),
            (9, 1.0, 106.0),
            (9, 0.0, 107.0)
        ]

        var actions: [SpeedVolumeAction] = []
        for item in batch {
            if let action = engine.ingest(
                speedMetersPerSecond: item.speedKmh / 3.6,
                speedAccuracy: 1.0,
                horizontalAccuracy: 10.0,
                sampleAgeSeconds: item.age,
                now: item.sampleNow,
                settings: settings
            ) {
                actions.append(action)
            }
        }
        XCTAssertEqual(actions.map(\.band), [.high, .low])
        XCTAssertEqual(actions.map(\.targetPercent), [70, 20])
    }
}
