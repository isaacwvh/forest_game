import Foundation
import CryptoKit

struct APIError: Error, LocalizedError {
    let status: Int
    let code: String
    let message: String
    var errorDescription: String? { message }
}

private struct APIErrorEnvelope: Decodable {
    struct Detail: Decodable { let code: String; let message: String }
    let error: Detail
}

/// A confirmed historical action or obsolete control. Never treat this as a
/// rejected request or issue a replacement reward UUID.
struct RequestRecovery: Error, Decodable {
    struct Outcome: Decodable {
        let gardenId: UUID?
        let controlSequence: Int64?
        let visits: String?
        let tokens: String?
        var gardenStateVersion: Int64? = nil
    }
    let version: Int
    let status: String
    let requestId: UUID
    let operation: String
    let acceptedAt: Date?
    let outcome: Outcome
    let refreshRequired: Bool
    func validate(id: UUID, operation: String, control: Bool = false) throws {
        guard version == 1, requestId == id, self.operation == operation,
              refreshRequired, status == "completed" || (control && status == "stale_control"),
              status != "completed" || acceptedAt != nil else {
            throw ForestError.invalidData("The saved completion could not be verified. Your request is retained.")
        }
    }
}

private struct RequestRecoveryEnvelope: Decodable { let recovery: RequestRecovery }

@MainActor
protocol TokenProviding {
    func token() async throws -> String
    func refreshedToken() async throws -> String
    func validate() throws
}

extension TokenProviding {
    func validate() throws { }
    func refreshedToken() async throws -> String {
        throw APIError(status: 401, code: "session_required", message: "Sign in again to resume your saved requests.")
    }
}

struct FixedTokenProvider: TokenProviding {
    let value: String
    func token() throws -> String { value }
}

@MainActor
protocol HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HTTPTransport {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

struct APIClient {
    let baseURL: URL
    let tokens: any TokenProviding
    let transport: any HTTPTransport
    var diagnosticScope: String? = nil

    @MainActor
    init(baseURL: URL, tokens: any TokenProviding) {
        self.init(baseURL: baseURL, tokens: tokens, transport: URLSessionTransport())
    }

    init(baseURL: URL, tokens: any TokenProviding, transport: any HTTPTransport) {
        self.baseURL = baseURL; self.tokens = tokens; self.transport = transport
    }

    static func validatedURL(_ text: String) throws -> URL {
        guard var components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "https", components.host != nil, components.user == nil,
              components.password == nil, components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw ForestError.invalidData("Use an HTTPS server address without a path, query or credentials.")
        }
        components.path = ""
        components.host = components.host?.lowercased()
        if components.port == 443 { components.port = nil }
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }

    @MainActor
    func request<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil,
                               query: [URLQueryItem] = [], authenticated: Bool = true) async throws -> T {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Recovery")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Woodland")
        request.setValue("2", forHTTPHeaderField: "X-Forest-Discovery")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Milestones")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Expeditions")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Items")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Item-Commerce")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Item-Rotations")
        request.setValue("1", forHTTPHeaderField: "X-Forest-Snapshot")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let tokenStarted = Date.timeIntervalSinceReferenceDate
        if authenticated {
            request.setValue("Bearer \(try await tokens.token())", forHTTPHeaderField: "Authorization")
            try tokens.validate()
        }
        let tokenMs = Int((Date.timeIntervalSinceReferenceDate - tokenStarted) * 1000)
        let started = Date.timeIntervalSinceReferenceDate
        var (data, response) = try await transport.send(request)
        if authenticated {
            try tokens.validate() // An old account's response cannot reach a new account.
            if response.statusCode == 401 {
                request.setValue("Bearer \(try await tokens.refreshedToken())", forHTTPHeaderField: "Authorization")
                try tokens.validate()
                // Keep the exact URL, method, body and mutation UUID on this one retry.
                (data, response) = try await transport.send(request)
                try tokens.validate()
            }
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data)
            DiagnosticHistory.shared.record("HTTP", "\(method) \(path) failed: \(response.statusCode) \(detail?.error.code ?? "http_error")", scope: diagnosticScope)
            throw APIError(status: response.statusCode, code: detail?.error.code ?? "http_error",
                           message: detail?.error.message ?? "The server could not complete this request (\(response.statusCode)).")
        }
        let elapsed = Int((Date.timeIntervalSinceReferenceDate - started) * 1000)
        DiagnosticHistory.shared.record("HTTP", "\(method) \(path) response: \(response.statusCode), \(elapsed) ms, token \(tokenMs) ms", scope: diagnosticScope)
        if let envelope = try? ActivityWire.decoder().decode(RequestRecoveryEnvelope.self, from: data) {
            throw envelope.recovery
        }
        return try ActivityWire.decoder().decode(T.self, from: data)
    }
}

@MainActor
protocol ActivityServing {
    var serverID: String { get }
    func activityStatus() async throws -> APIActivityStatus
    func enrol(body: Data) async throws -> APIActivityEnrolment
    func sync(body: Data) async throws -> APIActivitySyncResult
    func sync(body: Data, receipt: ActivityReceiptMode?) async throws -> APIActivitySyncResult
    func sync(body: Data, receipt: ActivityReceiptMode?, gardenBase: String?) async throws -> APIActivitySyncResult
    func recaps(after: UUID?) async throws -> APIRewardRecaps
    func acknowledge(recap: UUID, body: Data) async throws -> APIRecapAcknowledgement
}

extension ActivityServing {
    func sync(body: Data, receipt: ActivityReceiptMode?, gardenBase: String?) async throws -> APIActivitySyncResult {
        try await sync(body: body, receipt: receipt)
    }

    func sync(body: Data, receipt: ActivityReceiptMode?) async throws -> APIActivitySyncResult {
        try await sync(body: body)
    }
}

struct APIActivityRepository: ActivityServing {
    let client: APIClient
    var serverID: String { client.baseURL.absoluteString }
    func activityStatus() async throws -> APIActivityStatus { try await client.request("v1/me/activity") }
    func enrol(body: Data) async throws -> APIActivityEnrolment {
        try await client.request("v1/activity/enrolments", method: "POST", body: body)
    }
    func sync(body: Data) async throws -> APIActivitySyncResult {
        try await sync(body: body, receipt: nil)
    }
    func sync(body: Data, receipt: ActivityReceiptMode?) async throws -> APIActivitySyncResult {
        try await sync(body: body, receipt: receipt, gardenBase: nil)
    }
    func sync(body: Data, receipt: ActivityReceiptMode?, gardenBase: String?) async throws -> APIActivitySyncResult {
        var query = receipt.map { [URLQueryItem(name: "receipt", value: $0.rawValue)] } ?? []
        if let gardenBase { query.append(URLQueryItem(name: "gardenBase", value: gardenBase)) }
        return try await client.request("v1/activity/sync", method: "POST", body: body, query: query)
    }
    func recaps(after: UUID?) async throws -> APIRewardRecaps {
        var query = [URLQueryItem(name: "limit", value: "100")]
        if let after = after { query.append(URLQueryItem(name: "after", value: after.uuidString)) }
        return try await client.request("v1/me/reward-recaps", query: query)
    }
    func acknowledge(recap: UUID, body: Data) async throws -> APIRecapAcknowledgement {
        try await client.request("v1/reward-recaps/\(recap.uuidString)/ack", method: "POST", body: body)
    }
}

@MainActor
protocol GardenServing {
    var serverID: String { get }
    func profile() async throws -> APIProfile
    func catalogue() async throws -> APICatalogue
    func garden() async throws -> APIGarden
    func inventory(after: UUID?) async throws -> APIInventory
    func edit(body: Data) async throws -> GardenEditResult
    func edit(body: Data, knownInventoryStateVersion: Int64?) async throws -> GardenEditResult
    func preview(body: Data) async throws -> GardenStrategyEvaluation
    func compactStrategySignature(_ signature: String) -> String?
    func items(after: UUID?) async throws -> APIItemInventory
    func snapshot(catalogVersion: String?) async throws -> APIGardenSnapshot?
    func snapshot(catalogVersion: String?, ifCurrent: String?) async throws -> APIGardenRefresh?
}

extension GardenServing {
    func snapshot(catalogVersion: String?, ifCurrent: String?) async throws -> APIGardenRefresh? {
        try await snapshot(catalogVersion: catalogVersion).map(APIGardenRefresh.snapshot)
    }

    func compactStrategySignature(_ signature: String) -> String? { nil }
    func edit(body: Data, knownInventoryStateVersion: Int64?) async throws -> GardenEditResult {
        try await edit(body: body)
    }
    func snapshot(catalogVersion: String?) async throws -> APIGardenSnapshot? { nil }
    func preview(body: Data) async throws -> GardenStrategyEvaluation {
        throw ForestError.invalidData("Garden preview is unavailable. Update the server.")
    }
    func items(after: UUID?) async throws -> APIItemInventory {
        APIItemInventory(items: [], nextCursor: nil, capacity: nil)
    }
}

struct APIGardenRepository: GardenServing {
    let client: APIClient
    var serverID: String { client.baseURL.absoluteString }
    func compactStrategySignature(_ signature: String) -> String? {
        "sha256:" + SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func profile() async throws -> APIProfile { try await client.request("v1/me") }
    func catalogue() async throws -> APICatalogue { try await client.request("v1/catalog") }
    func garden() async throws -> APIGarden { try await client.request("v1/me/garden") }
    func snapshot(catalogVersion: String?) async throws -> APIGardenSnapshot? {
        let query = catalogVersion.map { [URLQueryItem(name: "catalogVersion", value: $0)] } ?? []
        do { return try await client.request("v1/me/garden/snapshot", query: query) }
        catch let error as APIError where error.status == 404 { return nil }
    }
    func snapshot(catalogVersion: String?, ifCurrent: String?) async throws -> APIGardenRefresh? {
        var query = catalogVersion.map { [URLQueryItem(name: "catalogVersion", value: $0)] } ?? []
        if let ifCurrent { query.append(URLQueryItem(name: "ifCurrent", value: ifCurrent)) }
        do { return try await client.request("v1/me/garden/snapshot", query: query) }
        catch let error as APIError where error.status == 404 { return nil }
    }
    func inventory(after: UUID?) async throws -> APIInventory {
        var query = [URLQueryItem(name: "limit", value: String(APIInventory.pageSize))]
        if let after = after { query.append(URLQueryItem(name: "after", value: after.uuidString)) }
        return try await client.request("v1/me/inventory", query: query)
    }
    func edit(body: Data) async throws -> GardenEditResult {
        try await edit(body: body, knownInventoryStateVersion: nil)
    }
    func edit(body: Data, knownInventoryStateVersion: Int64?) async throws -> GardenEditResult {
        let query = knownInventoryStateVersion.map {
            [URLQueryItem(name: "knownInventoryStateVersion", value: String($0))]
        } ?? []
        return try await client.request("v1/me/garden/edits", method: "POST", body: body, query: query)
    }
    func preview(body: Data) async throws -> GardenStrategyEvaluation {
        try await client.request("v1/me/garden/preview", method: "POST", body: body)
    }
    func items(after: UUID?) async throws -> APIItemInventory {
        var query = [URLQueryItem(name: "limit", value: "100")]
        if let after = after { query.append(URLQueryItem(name: "after", value: after.uuidString)) }
        return try await client.request("v1/me/items", query: query)
    }
}
