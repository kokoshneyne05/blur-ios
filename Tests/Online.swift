import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Intercepts every request made by the tested session; never contacts a real server.
private final class FakeLogin: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        precondition(request.url == RaceOnline.loginURL && request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Origin") == "http://127.0.0.1:49153")
        precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        precondition(request.httpShouldHandleCookies == false || request.value(forHTTPHeaderField: "Cookie") == nil)
        let expiry = Int64(Date().timeIntervalSince1970 * 1000) + 3600000
        let ticket = OnlineTests.fixture(expires: expiry)
        let data = try! JSONSerialization.data(withJSONObject: ["ticket":ticket, "expiresAt":expiry])
        let http = HTTPURLResponse(url: RaceOnline.loginURL, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type":"application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

enum OnlineTests {
    static func fixture(expires: Int64) -> String {
        "v1_" + String(expires, radix: 36) + "_" + String(repeating: "a", count: 24) + "_" + String(repeating: "b", count: 64)
    }
    static func run() async throws {
        let origin = "http://127.0.0.1:49153"
        let password = "test-fixture-only"
        let req = try RaceOnline.loginRequest(password: password, port: 49153)
        precondition(req.url?.absoluteString == "https://blur.abdm.dpdns.org/web/auth")
        precondition(req.value(forHTTPHeaderField: "Origin") == origin && req.httpMethod == "POST")
        let fields = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String:String]
        precondition(fields == ["password":password])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeLogin.self]
        let accepted = try await RaceOnline.login(password: password, port: 49153, configuration: config)
        precondition(accepted.usable() && !accepted.script(port: 49153).isEmpty)
        let now = Date(), ms = Int64(now.timeIntervalSince1970 * 1000)
        let expires = ms + 100000
        let token = fixture(expires: expires)
        func parse(_ status: Int, _ url: URL = RaceOnline.loginURL, ticket: String? = nil, exp: Int64? = nil) throws -> RaceOnline.Ticket {
            let data = try JSONSerialization.data(withJSONObject: ["ticket":ticket ?? token, "expiresAt":exp ?? expires])
            return try RaceOnline.parse(data, HTTPURLResponse(url: url, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: [:])!, now: now)
        }
        let good = try parse(200); precondition(good.usable(at: now))
        do { _ = try parse(401); fatalError() } catch RaceOnline.Failure.wrongPassword {}
        do { _ = try parse(429); fatalError() } catch RaceOnline.Failure.limited {}
        do { _ = try parse(302); fatalError() } catch RaceOnline.Failure.unavailable {}
        do { _ = try parse(200, URL(string:"https://other.invalid/web/auth")!); fatalError() } catch RaceOnline.Failure.unavailable {}
        do { _ = try parse(200, exp: expires + 1); fatalError() } catch RaceOnline.Failure.invalidSession {}
        do { _ = try parse(200, ticket:fixture(expires: ms - 1), exp:ms - 1); fatalError() } catch RaceOnline.Failure.invalidSession {}
        do { _ = try parse(200, ticket:token + "/extra"); fatalError() } catch RaceOnline.Failure.invalidSession {}
        print("Elena mobile auth: request, mock native login, origin, password and expiry errors passed")
    }
}
