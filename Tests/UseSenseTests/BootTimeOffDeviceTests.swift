import XCTest
import CoreMedia
@testable import UseSenseSDK

/// Apple's System Boot Time rules (reason 35F9.1): the time since boot, or
/// anything derived from it, may be used on the device only. These tests pin
/// that the SDK sends only durations and declares the API in its manifest.
final class BootTimeOffDeviceTests: XCTestCase {

    /// A host-clock reading typical of a phone up for a few days.
    private let bootHost: CFTimeInterval = 345_678.912

    // MARK: Device signals

    func testChannelIntegrityHasNoUptime() {
        let signals = DeviceSignalCollector().collectChannelIntegrity()
        XCTAssertNil(signals["uptime_ms"])
        XCTAssertFalse(signals.keys.contains { $0.lowercased().contains("uptime") || $0.lowercased().contains("boot") },
                       "no boot-relative key may leave the device: \(signals.keys.sorted())")
    }

    func testSensorSampleTimesAreRelative() {
        let collector = DeviceSignalCollector()
        collector.startSensorCollection()
        // Let a sample land where the hardware has a sensor (none on the simulator).
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        let signals = collector.collectChannelIntegrity()
        collector.stopSensorCollection()
        for key in ["accelerometer_data", "gyroscope_data"] {
            let samples = signals[key] as? [[String: Any]] ?? []
            for s in samples {
                let t = (s["t"] as? Int64) ?? Int64((s["t"] as? Int) ?? -1)
                XCTAssertGreaterThanOrEqual(t, 0, key)
                XCTAssertLessThan(t, 60_000, "\(key) t must be ms since collection start, not since boot")
            }
        }
    }

    // MARK: Capture clock

    func testCaptureClockStartsAtZeroAndCountsDurations() {
        let origin = bootHost
        XCTAssertEqual(CaptureClock.ms(host: origin, origin: origin), 0)
        XCTAssertEqual(CaptureClock.ms(host: origin + 0.0333, origin: origin), 33)
        XCTAssertEqual(CaptureClock.ms(host: origin + 2.5, origin: origin), 2500)
        // Never negative, never the raw boot-relative value.
        XCTAssertEqual(CaptureClock.ms(host: origin - 1, origin: origin), 0)
        XCTAssertEqual(CaptureClock.ms(host: .nan, origin: origin), 0)
    }

    func testFrameTimesSentAreSmallRelativeValues() {
        // The capture delegate feeds every uploaded frame time through the
        // capture clock: challenge `frame_timestamps`, mesh `timestamp_ms`,
        // the frames manifest and the verification package.
        let hosts = (0..<10).map { bootHost + Double($0) / 12 }
        let ms = hosts.map { CaptureClock.ms(host: $0, origin: hosts[0]) }
        XCTAssertEqual(ms.first, 0)
        XCTAssertTrue(ms.allSatisfy { $0 < 1_000 }, "\(ms)")
    }

    // MARK: V4 video

    func testVideoTimelineStartsAtZero() {
        let origin = CMTime(seconds: bootHost, preferredTimescale: 600)
        XCTAssertEqual(VideoEncoder.relativeTime(origin, origin: origin), .zero)
        let later = CMTime(seconds: bootHost + 1, preferredTimescale: 600)
        XCTAssertEqual(CMTimeGetSeconds(VideoEncoder.relativeTime(later, origin: origin)), 1, accuracy: 0.01)
        XCTAssertEqual(VideoEncoder.relativeTime(.invalid, origin: origin), .zero)
    }

    // MARK: Privacy manifest

    func testPrivacyManifestDeclaresSystemBootTimeFor35F9_1() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UseSense/Resources/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let types = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let boot = types.first { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategorySystemBootTime" }
        XCTAssertNotNil(boot, "the SDK reads the boot clock on device and must declare it")
        XCTAssertEqual(boot?["NSPrivacyAccessedAPITypeReasons"] as? [String], ["35F9.1"])
    }
}
