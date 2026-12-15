#if DEBUG && targetEnvironment(simulator) && !PAYBACK_CI_NO_CONVEX
import ConvexMobile
import Foundation

/// Only the dedicated Simulator bundle gets a short-lived loopback session.
/// The real purchase and expense adapters still own their argument and response types.
struct PurchaseSandboxTransport: ConvexServiceTransport {
    private struct Session: Decodable {
        let port: UInt16
        let id: UUID
    }

    private struct Call: Encodable {
        let name: String
        let arguments: [String: String]
    }

    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()

    private func call<Response: Decodable & Sendable>(_ name: String, _ arguments: [String: String]) async throws -> Response {
        guard Bundle.main.bundleIdentifier == "com.angansamadder.PayBack.plaid-sandbox",
              let file = Bundle.main.url(forResource: "PayBackSandbox", withExtension: "json"),
              let session = try? JSONDecoder().decode(Session.self, from: Data(contentsOf: file)),
              session.port >= 1024,
              let url = URL(string: "http://127.0.0.1:\(session.port)/call") else {
            throw PurchaseFlowError.actionable("Start the local Plaid Sandbox test and install its simulator build.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(session.id.uuidString.lowercased(), forHTTPHeaderField: "X-PayBack-Test")
        request.httpBody = try JSONEncoder().encode(Call(name: name, arguments: arguments))
        let (data, response) = try await Self.client.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ClientError.ConvexError(data: String(decoding: data, as: UTF8.self))
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    func query<Response: Decodable & Sendable>(_ name: String, arguments: [String: String],
                                               yielding: Response.Type) async throws -> Response {
        try await call(name, arguments)
    }
    func action<Response: Decodable & Sendable>(_ name: String, arguments: [String: String],
                                                yielding: Response.Type) async throws -> Response {
        try await call(name, arguments)
    }
    func mutation<Response: Decodable & Sendable>(_ name: String, arguments: [String: String],
                                                  yielding: Response.Type) async throws -> Response {
        try await call(name, arguments)
    }
}
#endif
