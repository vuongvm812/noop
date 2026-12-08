import XCTest
@testable import Strand

/// `redactPii` now compiles its rules once and skips the ones that cannot match. Its output must stay
/// byte-identical, so this keeps the previous implementation beside it and compares them.
final class RedactPiiParityTests: XCTestCase {

    private static let hexRun = try? NSRegularExpression(pattern: "[0-9a-fA-F]{16,}")

    private static func previousRedactPii(_ s: String) -> String {
        var out = s
        if let re = hexRun {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var rebuilt = ""
                var last = 0
                for m in matches {
                    rebuilt += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                    rebuilt += LiveState.redactHexDump(ns.substring(with: m.range))
                    last = m.range.location + m.range.length
                }
                rebuilt += ns.substring(from: last)
                out = rebuilt
            }
        }
        out = out.replacingOccurrences(
            of: "([0-9A-Fa-f]{2}):[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:([0-9A-Fa-f]{2})",
            with: "$1:••:••:••:••:$2", options: .regularExpression)
        out = out.replacingOccurrences(
            of: "WHOOP (?=[0-9A-Za-z]{6,})[0-9A-Za-z]*[0-9][0-9A-Za-z]*", with: "WHOOP <serial>", options: .regularExpression)
        out = out.replacingOccurrences(
            of: "(?![0-9A-Fa-f]{8}-(?:0000-1000-8000-00805f9b34fb|8d6d-82b8-614a-1c8cb0f8dcc6))[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}",
            with: "<device>", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(
            of: "whoop-([A-Za-z0-9]{3})[A-Za-z0-9-]{3,}(-noop)",
            with: "whoop-$1…$2", options: .regularExpression)
        out = out.replacingOccurrences(
            of: "whoop-([A-Za-z0-9]{3})[A-Za-z0-9-]{3,}",
            with: "whoop-$1…", options: .regularExpression)
        out = out.replacingOccurrences(
            of: "oura-([A-Za-z0-9]{3})[A-Za-z0-9-]{3,}(-noop)",
            with: "oura-$1…$2", options: .regularExpression)
        out = out.replacingOccurrences(
            of: "oura-([A-Za-z0-9]{3})[A-Za-z0-9-]{3,}",
            with: "oura-$1…", options: .regularExpression)
        out = out.replacingOccurrences(
            of: "[\\p{L}\\p{N}_.\\-]+(['\u{2019}]s\\s+(?i:whoop))",
            with: "<name>$1", options: .regularExpression)
        return out
    }

    /// Fragments around every rule's boundary, combined pairwise and in triples.
    private static let fragments = [
        "", " ", "-", ":", "'", "\u{2019}", "s ", "é", "e\u{301}", "👩‍👩‍👧", "\n", "\r\n",
        "AA:BB:CC:DD:EE:FF", "aa:bb:cc:dd:ee:0f", "12:34:56", "AA:BB:CC:DD:EE:FF:00",
        "WHOOP 4C1594026", "WHOOP MGB0779473", "WHOOP PUFFIN service 1150", "WHOOP 4.0", "whoop 4C1594026", "WHOOP ",
        "5A3B9C1D-1111-2222-3333-444455556666", "00002a37-0000-1000-8000-00805f9b34fb",
        "61080001-8d6d-82b8-614a-1c8cb0f8dcc6", "5a3b9c1d-1111-2222-3333-444455556666",
        "whoop-4C1594026", "whoop-4C1594026-noop", "my-whoop", "my-whoop-noop", "WHOOP-4C1594026",
        "oura-ABC1234567", "oura-ABC1234567-noop", "oura-ab",
        "Ryan's WHOOP", "Ryan\u{2019}s Whoop 4.0", "Ryan B's whoop", "José's WHOOP", "x's\u{301} whoop", "'s whoop",
        "frame=aa0150000100354143313539343032360000", "34433135393430323600", "4d4742303737393437330",
        "payload=01d740010003000000", "deadbeefdeadbeefdeadbeef",
        "[18:01:36] Backfill: hist clock chunk=4 offset=+0s", "strap: BLE: PullStats: Data: 60",
    ]

    func testOutputIsByteIdenticalToThePreviousImplementation() {
        let f = Self.fragments
        var checked = 0
        func check(_ line: String) {
            XCTAssertEqual(Array(LiveState.redactPii(line).utf8), Array(Self.previousRedactPii(line).utf8),
                           "differs for: \(line)")
            checked += 1
        }
        for a in f {
            check(a)
            for b in f {
                check(a + b)
                check(a + " " + b)
                for c in ["", "'s whoop", ":FF", "-noop", "0a"] { check(a + b + c) }
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
    }
}
