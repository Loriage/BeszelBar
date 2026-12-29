import Foundation

enum HubURL {
    static func normalized(_ value: String?) -> String? {
        guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func baseURL(_ value: String) -> URL? {
        guard let value = normalized(value),
              let url = URL(string: value, encodingInvalidCharacters: false),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return url
    }

    static func isValidFallback(_ value: String) -> Bool {
        normalized(value) == nil || baseURL(value) != nil
    }
}

/// A header the user adds to every request for one hub, e.g. for Cloudflare Access.
struct CustomHeader: Identifiable {
    let id = UUID()
    var name = ""
    var value = ""

    // Set by the app or URLSession; a custom value could never work.
    private static let reservedNames: Set<String> = ["authorization", "host", "content-length"]
    private static let nameCharacters = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~")

    static func list(_ headers: [String: String]) -> [CustomHeader] {
        headers.sorted { $0.key < $1.key }.map { CustomHeader(name: $0.key, value: $0.value) }
    }

    /// Drops unusable or incomplete headers, and names repeated with a different case.
    static func normalized(_ headers: [CustomHeader]) -> [String: String] {
        var seen = reservedNames
        var result: [String: String] = [:]
        for header in headers {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty, name.unicodeScalars.allSatisfy(nameCharacters.contains),
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  seen.insert(name.lowercased()).inserted else { continue }
            result[name] = value
        }
        return result
    }

    static func send(_ request: URLRequest, adding headers: [String: String], in session: URLSession) async throws -> (Data, URLResponse) {
        try await session.data(for: apply(headers, to: request), delegate: RedirectDelegate(headers: headers))
    }

    /// Headers already set by the app (Authorization, Content-Type) always win.
    static func apply(_ headers: [String: String], to request: URLRequest) -> URLRequest {
        var result = request
        for (name, value) in headers where request.value(forHTTPHeaderField: name) == nil {
            result.setValue(value, forHTTPHeaderField: name)
        }
        return result
    }

    /// True for the same origin, or its upgrade from HTTP to HTTPS on default ports.
    static func keepsHeaders(from original: URL?, to redirected: URL?) -> Bool {
        guard let original, let redirected,
              let host = original.host?.lowercased(), host == redirected.host?.lowercased(),
              let oldScheme = original.scheme?.lowercased(), let newScheme = redirected.scheme?.lowercased() else { return false }
        let defaultPorts = ["http": 80, "https": 443]
        let oldPort = original.port ?? defaultPorts[oldScheme], newPort = redirected.port ?? defaultPorts[newScheme]
        if oldScheme == newScheme { return oldPort == newPort }
        return oldScheme == "http" && newScheme == "https" && oldPort == 80 && newPort == 443
    }

    /// Follows redirects, but keeps custom headers away from other servers.
    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        private let headers: [String: String]

        init(headers: [String: String]) { self.headers = headers }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard !CustomHeader.keepsHeaders(from: task.originalRequest?.url, to: request.url) else { return request }
            var result = request
            for name in headers.keys { result.setValue(nil, forHTTPHeaderField: name) }
            return result
        }
    }
}

/// One hub, two explicitly configured addresses, and the same security-configured
/// session. Only connectivity failures can select the alternate address.
actor HubConnection {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let baseURL: String
    private let fallbackURL: String?
    private let retryPrimaryAfter: Duration
    private let send: Send
    private var fallbackUntil: ContinuousClock.Instant?
    private(set) var currentEndpoint: URL?

    init(baseURL: String, fallbackURL: String? = nil, retryPrimaryAfter: Duration = .seconds(60), send: @escaping Send) {
        self.baseURL = baseURL
        self.fallbackURL = HubURL.normalized(fallbackURL)
        self.retryPrimaryAfter = retryPrimaryAfter
        self.send = send
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard let fallbackURL else {
            let result = try await send(request)
            currentEndpoint = HubURL.baseURL(baseURL)
            return result
        }
        guard let primary = HubURL.baseURL(baseURL), let fallback = HubURL.baseURL(fallbackURL) else {
            throw URLError(.badURL)
        }
        guard primary != fallback else {
            let result = try await send(request)
            currentEndpoint = primary
            return result
        }

        // Validate scope before sending even a probe: never rebase unrelated URLs.
        _ = try rebased(request, from: primary, to: primary)
        let method = (request.httpMethod ?? "GET").uppercased()
        if method == "GET" || method == "HEAD" {
            let (data, response, _) = try await read(request, primary: primary, fallback: fallback)
            return (data, response)
        }

        // A timed-out POST/PATCH may already have succeeded. Select a reachable
        // address with a read-only probe, then send the actual mutation only once.
        let probe = URLRequest(
            url: primary.appendingPathComponent("api/health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 4
        )
        let (_, _, endpoint) = try await read(probe, primary: primary, fallback: fallback)
        try Task.checkCancellation()
        do {
            let result = try await send(rebased(request, from: primary, to: endpoint))
            try Task.checkCancellation()
            return result
        } catch {
            if Self.isConnectivityFailure(error) { fallbackUntil = nil }
            throw error
        }
    }

    private func read(_ request: URLRequest, primary: URL, fallback: URL) async throws -> (Data, URLResponse, URL) {
        let prefersFallback = fallbackUntil.map { ContinuousClock.now < $0 } ?? false
        let first = prefersFallback ? fallback : primary
        let second = prefersFallback ? primary : fallback

        do {
            return try await read(request, primary: primary, endpoint: first)
        } catch {
            try Task.checkCancellation()
            guard Self.isConnectivityFailure(error) else { throw error }
            return try await read(request, primary: primary, endpoint: second, rememberFallback: second == fallback)
        }
    }

    private func read(_ request: URLRequest, primary: URL, endpoint: URL, rememberFallback: Bool = false) async throws -> (Data, URLResponse, URL) {
        try Task.checkCancellation()
        var request = try rebased(request, from: primary, to: endpoint)
        // Bound the initial LAN wait. Keep normal timeouts for actual fallback
        // reads; the small health probe has its own four-second timeout.
        if endpoint == primary { request.timeoutInterval = min(request.timeoutInterval, 4) }
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        // HTTP errors still prove connectivity and must be handled by the caller,
        // not hidden by switching hosts (especially authentication failures).
        if endpoint == primary {
            fallbackUntil = nil
        } else if rememberFallback {
            fallbackUntil = ContinuousClock.now.advanced(by: retryPrimaryAfter)
        }
        currentEndpoint = endpoint
        return (data, response, endpoint)
    }

    private func rebased(_ request: URLRequest, from primary: URL, to endpoint: URL) throws -> URLRequest {
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let primaryComponents = URLComponents(url: primary, resolvingAgainstBaseURL: false),
              let endpointComponents = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == primaryComponents.scheme?.lowercased(),
              components.host?.lowercased() == primaryComponents.host?.lowercased(),
              components.port == primaryComponents.port,
              components.user == nil, components.password == nil,
              components.percentEncodedPath.hasPrefix(primaryComponents.percentEncodedPath + "/") else {
            throw URLError(.badURL)
        }
        let path = components.percentEncodedPath.dropFirst(primaryComponents.percentEncodedPath.count)
        components.scheme = endpointComponents.scheme
        components.host = endpointComponents.host
        components.port = endpointComponents.port
        components.percentEncodedPath = endpointComponents.percentEncodedPath + String(path)
        guard let rebasedURL = components.url else { throw URLError(.badURL) }
        var result = request
        result.url = rebasedURL
        return result
    }

    private nonisolated static func isConnectivityFailure(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }
}
