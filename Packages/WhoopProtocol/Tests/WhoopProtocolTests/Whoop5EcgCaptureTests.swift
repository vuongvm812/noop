import XCTest
@testable import WhoopProtocol

/// `EcgRecord` decode and the capture grouping rule.
final class Whoop5EcgCaptureTests: XCTestCase {

    private func storedR16(count: Int, slots: [(UInt8, UInt8, UInt8)]) -> [UInt8] {
        var inner = [UInt8](repeating: 0, count: Whoop5Ecg.r16InnerLength)
        inner[0] = Whoop5Ecg.storedRecordType
        inner[1] = Whoop5Ecg.r16Revision
        inner[3] = 7                     // sequence
        inner[7] = 100                   // strapSeconds
        inner[12] = 0x40                 // subseconds = 16384
        inner[13] = 3                    // quality
        inner[14] = 0x08                 // presence
        inner[19] = 64                   // averageHR
        inner[24] = UInt8(count)
        for (i, s) in slots.enumerated() {
            let o = Whoop5Ecg.r16SampleStart + i * Whoop5Ecg.r16SampleSlotBytes
            inner[o] = s.0; inner[o + 1] = s.1; inner[o + 2] = s.2
        }
        return inner
    }

    func testStoredR16DecodesToSamplesFlagsAndClock() throws {
        let inner = storedR16(count: 2, slots: [(0x00, 0x00, 0x01), (0x00, 0x00, 0x02)])
        let record = try XCTUnwrap(EcgRecord.fromStoredR16(inner))
        let wire = try XCTUnwrap(Whoop5Ecg.parseR16(inner: inner))
        XCTAssertEqual(record.kind, .r16)
        XCTAssertEqual(record.samples, wire.samples)
        XCTAssertEqual(record.samples.count, 2)
        XCTAssertEqual(record.sampleFlags, wire.sampleTags.map { ($0 >> 6) & 0x03 })
        XCTAssertEqual(record.sequence, 7)
        XCTAssertEqual(record.time, 100.5)
        XCTAssertEqual(record.averageHR, 64)
        XCTAssertTrue(record.contact)
    }

    func testAShortStoredRecordIsRefused() {
        XCTAssertNil(EcgRecord.fromStoredR16([UInt8](repeating: 0, count: 40)))
    }

    func testRecordsGroupByTheGapRule() {
        XCTAssertEqual(EcgCaptureAssembler.groups(timestamps: []), [])
        XCTAssertEqual(EcgCaptureAssembler.groups(timestamps: [5]), [0..<1])
        XCTAssertEqual(EcgCaptureAssembler.groups(timestamps: [0, 1, 11, 22, 23]), [0..<3, 3..<5])
    }
}
