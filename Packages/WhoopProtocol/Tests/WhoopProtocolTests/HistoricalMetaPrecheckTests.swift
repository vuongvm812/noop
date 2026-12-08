import XCTest
@testable import WhoopProtocol

/// The offload path classifies by type byte before it parses. That must give the same answer as the full
/// parse on every frame, and the reject classifier must not change when it is handed the parse.
final class HistoricalMetaPrecheckTests: XCTestCase {

    private func bytes(_ hex: String) -> [UInt8]? {
        let c = Array(hex)
        guard c.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let b = UInt8(String(c[i...i + 1]), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }

    /// Every hex frame in every JSON fixture of this test target, plus hand-built history metadata.
    private func corpus() throws -> [[UInt8]] {
        var frames: [[UInt8]] = []
        func walk(_ any: Any) {
            if let s = any as? String {
                if s.count >= 16, s.lowercased().hasPrefix("aa"), let b = bytes(s) { frames.append(b) }
            } else if let a = any as? [Any] {
                a.forEach(walk)
            } else if let d = any as? [String: Any] {
                d.values.forEach(walk)
            }
        }
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources")
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        where url.pathExtension == "json" {
            walk(try JSONSerialization.jsonObject(with: Data(contentsOf: url)))
        }
        XCTAssertGreaterThan(frames.count, 100, "the fixture corpus did not load")

        // Real WHOOP 5 HISTORY_END and HISTORY_START (the Whoop5HistoricalTests fixtures).
        for hex in ["aa011c00010023d1316a0284a3266a0a373d00000041b601001000000000000044d21e3d",
                    "aa012c0001002cd1312c0184a3266ad7230d0000005200000000000000320000002600000001000000000000000b010034497926"] {
            frames.append(try XCTUnwrap(bytes(hex)))
        }
        let data: [UInt8] = [1, 0, 0, 0x65, 0, 0, 0, 0, 0, 0, 0x10, 0x27, 0, 0, 0x10, 0, 0, 0]
        for meta in UInt8(1)...3 {
            frames.append(frameFromPayload(data, type: 49, seq: 1, cmd: meta))
            frames.append(puffinCommandFrame(cmd: meta, seq: 1, payload: data, type: 49))
            frames.append(puffinCommandFrame(cmd: meta, seq: 1, payload: data, type: 56))
        }
        // Damaged and truncated variants: the integrity gate must still apply.
        for f in frames.suffix(9) {
            var bad = f; bad[bad.count - 1] ^= 0xFF
            frames.append(bad)
            var header = f; header[3] ^= 0xFF
            frames.append(header)
            frames.append(Array(f.prefix(9)))
        }
        return frames
    }

    func testTypeByteShortcutAgreesWithTheFullParse() throws {
        var seen = Set<String>()
        for frame in try corpus() {
            for family in [DeviceFamily.whoop4, .whoop5] {
                let full = classifyHistoricalMeta(parseFrame(frame, family: family))
                XCTAssertEqual(classifyHistoricalMeta(frame: frame, family: family), full)
                seen.insert(String(describing: full).components(separatedBy: "(")[0])
            }
        }
        XCTAssertEqual(seen, ["start", "end", "complete", "other"])
    }

    func testRejectClassifierIsUnchangedWhenHandedTheParse() throws {
        let frames = try corpus()
        for family in [DeviceFamily.whoop4, .whoop5] {
            let parsed = frames.map { parseFrame($0, family: family) }
            XCTAssertEqual(rejectedHistoricalRecords(frames, family: family, parsed: parsed),
                           rejectedHistoricalRecords(frames, family: family))
        }
    }
}
