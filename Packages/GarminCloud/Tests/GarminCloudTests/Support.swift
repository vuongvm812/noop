import Foundation
@testable import GarminCloud

/// A transport that answers from a queue and records what was asked.
final class FakeTransport: GarminTransport, @unchecked Sendable {
    struct Reply {
        var status = 200
        var body = ""
        var headers: [String: String] = [:]
    }

    private let lock = NSLock()
    private var queue: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { queue = replies }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply: Reply = lock.withLock {
            requests.append(request)
            return queue.isEmpty ? Reply(status: 599) : queue.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.headers)!
        return (Data(reply.body.utf8), response)
    }

    func body(_ i: Int) -> String { String(decoding: requests[i].httpBody ?? Data(), as: UTF8.self) }
    func path(_ i: Int) -> String { requests[i].url!.path }
}

final class MemoryStorage: GarminTokenStorage, @unchecked Sendable {
    var tokens: GarminTokens?
    init(_ tokens: GarminTokens?) { self.tokens = tokens }
    func load() -> GarminTokens? { tokens }
    func save(_ tokens: GarminTokens) -> Bool { self.tokens = tokens; return true }
}
