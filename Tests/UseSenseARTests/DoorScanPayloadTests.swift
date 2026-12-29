import XCTest
@testable import UseSenseAR

/// The payload text (contract section 4) from synthetic frames.
final class DoorScanPayloadTests: XCTestCase {
    static let start = Date(timeIntervalSince1970: 1_796_317_924) // 2026-12-03T17:12:04Z

    static func recorded() -> DoorScanRecorder {
        let r = DoorScanRecorder(limits: DoorScanLimits(block: ["retries_left": 2]))
        r.frame(boot: 100.0, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 212)
        r.frame(boot: 100.05, wallClock: start, p: [0.01, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 200)
        r.frame(boot: 100.1, wallClock: start, p: [1.0000004, -0.2, -1], q: [0, 0.7071068, 0, 0.7071068], tracking: .normal, features: 180)
        r.frame(boot: 100.2, wallClock: start, p: [1.0000004, -0.2, -1], q: [0, 0.7071068, 0, 0.7071068], tracking: .limited, features: 40)
        r.fix(at: start, lat: 6.6401234567, lng: 3.37129, accM: 9.46, mock: false)
        r.fix(at: start.addingTimeInterval(0.5), lat: 6.64, lng: 3.37, accM: 5, mock: false)
        r.fix(at: start.addingTimeInterval(1.0), lat: 6.7, lng: 3.4, accM: 3, mock: true)
        r.heading(at: start, deg: 41.04, accDeg: 12)
        r.pressure(boot: 100.0, hpa: 1009.8)
        r.planesHorizontal = 3
        r.planesVertical = 2
        r.groundY = -1.42
        return r
    }

    static func payload(_ r: DoorScanRecorder) -> DoorScanPayload {
        r.payload(
            scanId: "11111111-2222-4333-8444-555555555555", capability: "scan_depth", worldAlignment: "gravity_and_heading",
            door: DoorScanDoor(p: [3.1, -0.2, -17.6], planeNormal: [0.1, 0, 0.99], source: "hit_test"),
            depth: DoorScanDepth(mode: "lidar", doorDistanceM: 1.3, rangeM: 6.8, planarity: 0.21),
            keyframes: [
                DoorScanKeyframe(role: "start", t: 0, documentId: "doc_a"),
                DoorScanKeyframe(role: "mid", t: 100, documentId: "doc_b"),
                DoorScanKeyframe(role: "door", t: 200, documentId: "doc_c"),
            ],
            retry: 0, device: DoorScanDevice(model: "iPhone15,2", os: "17.5")
        )
    }

    static let golden = #"{"kind":"door_scan","version":1,"scan_id":"11111111-2222-4333-8444-555555555555","capability":"scan_depth","started_at":"2026-12-03T17:12:04.000Z","duration_ms":200,"world_alignment":"gravity_and_heading","poses":[{"t":0,"p":[0,0,0],"q":[0,0,0,1],"tracking":"normal","features":212},{"t":100,"p":[1,-0.2,-1],"q":[0,0.707107,0,0.707107],"tracking":"normal","features":180},{"t":200,"p":[1,-0.2,-1],"q":[0,0.707107,0,0.707107],"tracking":"limited","features":40}],"gps":[{"t":0,"lat":6.640123,"lng":3.37129,"acc_m":9.5,"provider":"core_location","mock":false},{"t":1000,"provider":"core_location","mock":true}],"heading":[{"t":0,"deg":41,"acc_deg":12}],"pressure":[{"t":0,"hpa":1009.8}],"planes":{"horizontal":3,"vertical":2,"ground_y":-1.42},"door":{"p":[3.1,-0.2,-17.6],"plane_normal":[0.1,0,0.99],"source":"hit_test"},"depth":{"mode":"lidar","door_distance_m":1.3,"range_m":6.8,"planarity":0.21},"keyframes":[{"role":"start","t":0,"document_id":"doc_a"},{"role":"mid","t":100,"document_id":"doc_b"},{"role":"door","t":200,"document_id":"doc_c"}],"path_length_m":1.414,"retry":0,"device":{"platform":"ios","manufacturer":"Apple","model":"iPhone15,2","os":"17.5"}}"#

    func testGoldenText() {
        XCTAssertEqual(Self.payload(Self.recorded()).text(), Self.golden)
    }

    func testTextIsValidJSONWithTheContractKeys() throws {
        let text = Self.payload(Self.recorded()).text()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), [
            "kind", "version", "scan_id", "capability", "started_at", "duration_ms", "world_alignment", "poses", "gps",
            "heading", "pressure", "planes", "door", "depth", "keyframes", "path_length_m", "retry", "device",
        ])
        XCTAssertEqual((json["keyframes"] as? [Any])?.count, 3)
    }

    func testMockedFixCarriesNoPosition() {
        let text = Self.payload(Self.recorded()).text()
        XCTAssertTrue(text.contains(#"{"t":1000,"provider":"core_location","mock":true}"#))
        XCTAssertFalse(text.contains("6.7"))
    }

    func testNoDepthWritesNulls() {
        var p = Self.payload(Self.recorded())
        p.depth = .none
        p.door.planeNormal = nil
        p.groundY = nil
        let text = p.text()
        XCTAssertTrue(text.contains(#""depth":{"mode":"none","door_distance_m":null,"range_m":null,"planarity":null}"#))
        XCTAssertTrue(text.contains(#""plane_normal":null"#))
        XCTAssertTrue(text.contains(#""ground_y":null"#))
    }

    func testNumberFormatting() {
        XCTAssertEqual(DoorScanPayload.number(-0.0000001, 6), "0")
        XCTAssertEqual(DoorScanPayload.number(1.23456789, 6), "1.234568")
        XCTAssertEqual(DoorScanPayload.number(2.5, 0), "3")
        XCTAssertEqual(DoorScanPayload.number(-2.25, 1), "-2.3")
        XCTAssertEqual(DoorScanPayload.number(10, 3), "10")
        XCTAssertEqual(DoorScanPayload.number(.nan, 3), "null")
        XCTAssertEqual(DoorScanPayload.string("a\"b\\c\n"), #""a\"b\\c\n""#)
    }

    func testSizeCapIs512KiBAndFullCapsFit() {
        let r = DoorScanRecorder(limits: DoorScanLimits(block: ["max_duration_s": 1000, "max_path_m": 10000]))
        for i in 0..<2000 {
            r.frame(boot: Double(i) * 0.1, wallClock: Self.start, p: [Double(i) * 0.123456, -1.234567, Double(i) * -0.654321],
                    q: [0.123456, -0.654321, 0.111111, 0.999999], tracking: .normal, features: 1234)
        }
        for i in 0..<300 { r.fix(at: Self.start.addingTimeInterval(Double(i)), lat: -33.123456, lng: 151.123456, accM: 12.3, mock: false) }
        XCTAssertEqual(r.poses.count, DoorScanRecorder.maxPoses)
        XCTAssertEqual(r.gps.count, DoorScanRecorder.maxFixes)
        XCTAssertLessThanOrEqual(Self.payload(r).text().utf8.count, DoorScanPayload.maxBytes)
        XCTAssertEqual(DoorScanPayload.maxBytes, 524_288)
    }
}
