import XCTest
@testable import WhoopStore

/// The coverage gate for `.noopbak`: every database table travels because the file is copied whole, and
/// every UserDefaults key the Apple sources use is either carried in `settings.json` or listed, with a
/// reason, in `Resources/backup_key_exclusions.json`. A new key in neither fails here.
final class BackupKeyRegistryTests: XCTestCase {

    private struct Exclusions: Decodable {
        struct Computed: Decodable { let sites: [String] }
        let excluded: [String: [String]]
        let computedKeys: Computed
    }

    private static let repoRoot: URL = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
        url.deletingLastPathComponent()
    }

    private static let sourceRoots = ["Strand", "StrandiOS", "StrandiOSShared", "StrandiOSWidgets",
                                      "NOOPWatch", "NOOPWatchComplications", "Packages"]

    private func exclusions() throws -> Exclusions {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "backup_key_exclusions", withExtension: "json"))
        return try JSONDecoder().decode(Exclusions.self, from: Data(contentsOf: url))
    }

    func testEveryDefaultsKeyIsBackedUpOrExcluded() throws {
        let (keys, computed) = try scan()
        let excluded = try exclusions()
        let backedUp = Set(BackupSettings.appleDefaultsKey.values)
        let listed = Set(excluded.excluded.values.joined())

        XCTAssertGreaterThan(keys.count, 200, "the scan found too little: it is broken, not the app")
        XCTAssertEqual(keys.subtracting(backedUp).subtracting(listed).sorted(), [],
                       "add each to BackupSettings.whitelist (both platforms) or to backup_key_exclusions.json")
        XCTAssertEqual(computed.subtracting(excluded.computedKeys.sites).sorted(), [],
                       "review each run-time key, then add the site to computedKeys")
        XCTAssertEqual(backedUp.intersection(listed).sorted(), [], "a key cannot be both carried and excluded")
    }

    func testEveryMigratedTableIsInTheSharedSchema() async throws {
        let store = try await WhoopStore.inMemory()
        let tables = try await store.registryWriter.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table'
                AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'
                """)
        }
        for table in ["workout", "unmatchedRoute", "caffeineIntake", "hydrationEntry", "moment", "sleepMark",
                      "dismissedSleep", "dismissedWorkout", "dismissedSuggestion"] {
            XCTAssertTrue(tables.contains(table), "\(table) must be a database table, so the backup carries it")
        }
    }

    // MARK: - Source scan

    /// One `name = "literal"`, with an optional `: String`.
    private static let declarator = #"(\w+)\s*(?::\s*String)?\s*=\s*"([^"\\\n]*)""#

    /// Every string constant declared in `text`, including each of `let a = "x", b = "y"`.
    private static func declarations(_ text: String) -> [(name: String, value: String, at: Int)] {
        let one = #"\w+\s*(?::\s*String)?\s*=\s*"[^"\\\n]*""#
        let list = #"\b(?:let|var)\s+"# + one + #"(?:\s*,\s*"# + one + ")*"
        return matches(list, text).flatMap { statement in
            matches(declarator, statement[0]).map { (name: $0[1], value: $0[2], at: Int(statement.last!)!) }
        }
    }

    func testEveryDeclaratorOfOneStatementIsRead() {
        let found = Self.declarations(#"static let sex = "profile.sex", weight: String = "profile.weightKg""#)
        XCTAssertEqual(found.map(\.name), ["sex", "weight"])
        XCTAssertEqual(found.map(\.value), ["profile.sex", "profile.weightKg"])
    }

    private static func matches(_ pattern: String, _ text: String) -> [[String]] {
        let regex = try! NSRegularExpression(pattern: pattern)
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map {
                match.range(at: $0).location == NSNotFound ? "" : ns.substring(with: match.range(at: $0))
            } + [String(match.range.location)]
        }
    }

    private func sources() throws -> [(name: String, text: String)] {
        var out: [(String, String)] = []
        for root in Self.sourceRoots {
            let base = Self.repoRoot.appendingPathComponent(root)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = url.path
                if path.contains("/.build") || path.contains("/Tests") || path.contains("/build/") { continue }
                let code = try String(contentsOf: url, encoding: .utf8)
                    .components(separatedBy: "\n")
                    .filter { line in
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        return !trimmed.hasPrefix("//") && !trimmed.hasPrefix("*") && !trimmed.hasPrefix("/*")
                    }
                    .joined(separator: "\n")
                out.append((url.lastPathComponent, code))
            }
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// Literal keys, and "File.swift: expression" for keys built at run time.
    private func scan() throws -> (keys: Set<String>, computed: Set<String>) {
        let expr = #"("(?:\\\([^)]*\)|[^"\\\n])*"|[A-Za-z_$][\w.$]*(?:\([^()\n]*\))?(?:\s*\+\s*[\w.]+)?)"#
        let typeName = #"\b(?:enum|struct|class|extension|actor)\s+(\w+)"#
        let uses = [
            #"@AppStorage\(\s*(?:wrappedValue:[^,\n]+,\s*)?"# + expr,
            #"\.(?:set|bool|string|integer|double|float|data|array|stringArray|object|dictionary|url|removeObject)\([^\n]*?forKey:\s*"# + expr,
        ]
        let files = try sources()
        var qualified: [String: String] = [:]
        var byName: [String: Set<String>] = [:]
        for file in files {
            let types = Self.matches(typeName, file.text).map { (at: Int($0.last!)!, name: $0[1]) }
            for constant in Self.declarations(file.text) {
                if let type = types.last(where: { $0.at < constant.at }) {
                    qualified["\(type.name).\(constant.name)"] = constant.value
                }
                byName[constant.name, default: []].insert(constant.value)
            }
        }
        var keys: Set<String> = []
        var computed: Set<String> = []
        for file in files {
            var local: [String: String] = [:]
            for constant in Self.declarations(file.text) { local[constant.name] = constant.value }
            for pattern in uses {
                for match in Self.matches(pattern, file.text) {
                    let e = match[1].trimmingCharacters(in: .whitespaces)
                    if e.hasPrefix("\"") {
                        keys.insert(e.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                            .replacingOccurrences(of: #"\\\([^)]*\)"#, with: "*", options: .regularExpression))
                        continue
                    }
                    if e.range(of: #"^[\w.]+$"#, options: .regularExpression) != nil {
                        let parts = e.components(separatedBy: ".")
                        let name = parts.last!
                        var value: String?
                        if parts.count > 1, !["K", "Keys"].contains(parts[parts.count - 2]) {
                            value = qualified["\(parts[parts.count - 2]).\(name)"]
                        }
                        if value == nil { value = local[name] }
                        if value == nil, byName[name]?.count == 1 { value = byName[name]?.first }
                        if let value { keys.insert(value); continue }
                    }
                    computed.insert("\(file.name): \(e)")
                }
            }
        }
        return (keys, computed)
    }
}
