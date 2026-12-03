import XCTest

final class APITests: XCTestCase {
    func testPaginationSubpathHistoryAndAuthenticationReuse() async throws {
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            recorder.append(request)
            let path = request.url!.path
            if path.hasSuffix("auth-with-password") {
                return Data(#"{"token":"test-token"}"#.utf8)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let page = items.first { $0.name == "page" }?.value ?? "1"
            if path.hasSuffix("systems/records") {
                return Data(#"{"page":\#(page),"perPage":1,"totalPages":2,"totalItems":2,"items":[{"id":"server\#(page)","name":"Server \#(page)"}]}"#.utf8)
            }
            return Data(#"{"page":1,"perPage":500,"totalPages":1,"totalItems":0,"items":[]}"#.utf8)
        }
        defer { StubURLProtocol.handler = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = BeszelAPIService(instance: Instance(name: "Hub", url: "https://hub.example/beszel/",
                                                        email: "test@example.com", credential: "password"), session: session)
        let systems = try await service.fetchSystems()
        _ = try await service.fetchHistory(systemID: "server2", range: .day, now: Date(timeIntervalSince1970: 0))
        let requests = recorder.requests
        XCTAssertEqual(systems.map(\.id), ["server1", "server2"])
        XCTAssertEqual(requests.filter { $0.url!.path.hasSuffix("auth-with-password") }.count, 1)
        XCTAssertTrue(requests.allSatisfy { $0.url!.path.hasPrefix("/beszel/api/") })
        let filter = URLComponents(url: requests.last!.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "filter" }!.value!
        XCTAssertTrue(filter.contains("system = 'server2'"))
        XCTAssertTrue(filter.contains("type = '20m'"))
        XCTAssertTrue(filter.contains("created >="))
    }

    func testTokenExpiryReadsTheExpClaim() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(TokenExpiry.needsRenewal(token(expiringAt: now.addingTimeInterval(2 * 86_400)), now: now))
        XCTAssertTrue(TokenExpiry.needsRenewal(token(expiringAt: now.addingTimeInterval(600)), now: now))
        XCTAssertTrue(TokenExpiry.needsRenewal(token(expiringAt: now.addingTimeInterval(-60)), now: now))
        XCTAssertFalse(TokenExpiry.needsRenewal("eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IngifQ.sig", now: now)) // no exp claim
        XCTAssertFalse(TokenExpiry.needsRenewal("password", now: now))
    }

    func testPasswordLoginRenewsATokenAboutToExpire() async throws {
        let recorder = RequestRecorder()
        let shortLived = token(expiringAt: Date().addingTimeInterval(600))
        let longLived = token(expiringAt: Date().addingTimeInterval(86_400))
        StubURLProtocol.handler = { request in
            recorder.append(request)
            if request.url!.path.hasSuffix("auth-with-password") {
                let logins = recorder.requests.filter { $0.url!.path.hasSuffix("auth-with-password") }.count
                return Data(#"{"token":"\#(logins == 1 ? shortLived : longLived)"}"#.utf8)
            }
            return Data(#"{"page":1,"perPage":500,"totalPages":1,"totalItems":0,"items":[]}"#.utf8)
        }
        defer { StubURLProtocol.handler = nil }
        let (service, session) = makeService(credential: "password")
        defer { session.invalidateAndCancel() }
        for _ in 0..<3 { _ = try await service.fetchSystems() }
        let requests = recorder.requests
        XCTAssertEqual(requests.filter { $0.url!.path.hasSuffix("auth-with-password") }.count, 2)
        XCTAssertEqual(requests.last!.value(forHTTPHeaderField: "Authorization"), "Bearer \(longLived)")
    }

    func testPastedTokenIsRenewedFromTheNewestToken() async throws {
        let recorder = RequestRecorder()
        let pasted = token(expiringAt: Date().addingTimeInterval(86_400))
        let shortLived = token(expiringAt: Date().addingTimeInterval(600))
        let longLived = token(expiringAt: Date().addingTimeInterval(2 * 86_400))
        StubURLProtocol.handler = { request in
            recorder.append(request)
            if request.url!.path.hasSuffix("auth-refresh") {
                let refreshes = recorder.requests.filter { $0.url!.path.hasSuffix("auth-refresh") }.count
                return Data(#"{"token":"\#(refreshes == 1 ? shortLived : longLived)"}"#.utf8)
            }
            return Data(#"{"page":1,"perPage":500,"totalPages":1,"totalItems":0,"items":[]}"#.utf8)
        }
        defer { StubURLProtocol.handler = nil }
        let (service, session) = makeService(credential: pasted)
        defer { session.invalidateAndCancel() }
        _ = try await service.fetchSystems()
        _ = try await service.fetchSystems()
        let refreshes = recorder.requests.filter { $0.url!.path.hasSuffix("auth-refresh") }
        XCTAssertEqual(refreshes.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer \(pasted)", "Bearer \(shortLived)"])
    }

    /// A token whose base64url payload needs padding, like the hub's.
    private func token(expiringAt date: Date) -> String {
        let payload = Data(#"{"id":"user1","exp":\#(Int(date.timeIntervalSince1970))}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJIUzI1NiJ9.\(payload).sig"
    }

    private func makeService(credential: String) -> (BeszelAPIService, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let service = BeszelAPIService(instance: Instance(name: "Hub", url: "https://hub.example",
                                                        email: "test@example.com", credential: credential), session: session)
        return (service, session)
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { storage.append(request) } }
    var requests: [URLRequest] { lock.withLock { storage } }
}

private final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> Data)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let data = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
