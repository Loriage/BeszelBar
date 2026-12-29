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

    func testCustomHeadersReachEveryRequestIncludingProbesAndFallback() async throws {
        let jwt = "eyJ.test.jwt"
        for credential in ["password", jwt] {
            let recorder = RequestRecorder()
            StubURLProtocol.handler = { request in
                recorder.append(request)
                if request.url!.host == "lan.example" { throw URLError(.cannotConnectToHost) }
                if request.url!.path.contains("/users/auth-") { return Data(#"{"token":"test-token"}"#.utf8) }
                return Data(#"{"page":1,"perPage":500,"totalPages":1,"totalItems":0,"items":[]}"#.utf8)
            }
            defer { StubURLProtocol.handler = nil }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let service = BeszelAPIService(instance: Instance(
                name: "Hub", url: "http://lan.example", email: "test@example.com", credential: credential,
                fallbackURL: "https://remote.example",
                customHeaders: ["CF-Access-Client-Id": "id", "CF-Access-Client-Secret": "secret",
                                "authorization": "custom", "content-type": "text/plain", "Host": "other.example"]), session: session)
            _ = try await service.fetchSystems()

            let requests = recorder.requests
            let login = credential == jwt ? "/api/collections/users/auth-refresh" : "/api/collections/users/auth-with-password"
            XCTAssertEqual(requests.map { $0.url!.host! + $0.url!.path }, [
                "lan.example/api/health", "remote.example/api/health", "remote.example" + login,
                "remote.example/api/collections/systems/records"
            ])
            for request in requests {
                XCTAssertEqual(request.value(forHTTPHeaderField: "CF-Access-Client-Id"), "id")
                XCTAssertEqual(request.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "secret")
                XCTAssertNotEqual(request.value(forHTTPHeaderField: "Host"), "other.example")
            }
            XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))
            if credential == jwt {
                XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer " + jwt)
            } else {
                XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Content-Type"), "application/json")
            }
            XCTAssertEqual(requests[3].value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        }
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
