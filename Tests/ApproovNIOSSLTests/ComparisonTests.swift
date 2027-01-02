// MIT License
//
// Copyright (c) 2026-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
import MockSDKTestSupport
import NIOCore
import NIOHTTP1
import NIOPosix
@testable import ApproovURLSessionPackage
import ApproovURLSessionNIOSSL

// in bypass mode, the delegate of the app decides about server trust
private final class TrustingDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.useCredential, challenge.protectionSpace.serverTrust.map { URLCredential(trust: $0) })
    }
}

// answers the first bytes with text, or only closes the connection
private final class PlainAnswer: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    let text: String?
    init(_ text: String?) { self.text = text }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if let text { context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil) }
        context.close(promise: nil)
    }
}

/// Each case runs on a session from makeSession and on one from makeNIOSSLSession, and the results must be the same.
final class ComparisonTests: NIOSSLTestCase, @unchecked Sendable {
    private struct Result {
        var status: Int?
        var body: String?
        var code: URLError.Code?
        var message: String?
        var userInfoStatus: String?
        // the names and values of the headers that the server got, with lower-case names
        var headers: [String: String] = [:]
        var byteCount = 0
        // the first request that the server got
        var request: ServerRequest?
    }

    // the result of one request on each kind of session
    private func results(chain: [String] = [Fixture.good, Fixture.intermediate], answer: Answer = Answer(), http2: Bool = false,
                         delegate: URLSessionDelegate? = nil, prepare: () -> Void = {},
                         change: (inout URLRequest) -> Void = { _ in }) async throws -> [(name: String, result: Result)] {
        var all: [(String, Result)] = []
        for isNIO in [false, true] {
            let server = try await Loopback.start(chain: chain, answer: answer, http2: http2)
            let session = isNIO ? self.session(server) : ApproovService.makeSession(configuration: .ephemeral, delegate: delegate)
            prepare()
            var request = server.request(post: true)
            request.setValue(nil, forHTTPHeaderField: "Approov-Token")
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            change(&request)
            var result = Result()
            do {
                let (data, response) = try await session.data(for: request)
                result.status = (response as? HTTPURLResponse)?.statusCode
                result.body = String(decoding: data, as: UTF8.self)
            } catch {
                result.code = (error as? URLError)?.code
                result.message = error.localizedDescription
                result.userInfoStatus = (error as? URLError)?.userInfo["status"] as? String
                // time for bytes that must not come
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            session.invalidateAndCancel()
            try? await server.server.close().get()
            if http2 {
                for (name, value) in server.capture.heads.first?.headers ?? [:] { result.headers[name.lowercased()] = value }
            } else {
                for line in String(decoding: server.capture.received, as: UTF8.self).components(separatedBy: "\r\n").dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { break }
                    result.headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            result.byteCount = server.capture.received.count
            result.request = server.capture.requests.first
            all.append((isNIO ? "makeNIOSSLSession" : "makeSession", result))
        }
        return all
    }

    private func assertAccepted(_ name: String, hasToken: Bool = true, delegate: URLSessionDelegate? = nil, prepare: () -> Void = {},
                                status: String? = nil, line: UInt = #line) async throws {
        for (session, result) in try await results(delegate: delegate, prepare: prepare) {
            XCTAssertEqual(result.status, 200, "\(name) \(session) \(String(describing: result.code))", line: line)
            XCTAssertEqual(result.headers["approov-token"] != nil, hasToken, "\(name) \(session)", line: line)
            if let status { XCTAssertEqual(result.headers["approov-status"], status, "\(name) \(session)", line: line) }
        }
    }

    private func assertRefused(_ name: String, chain: [String] = [Fixture.good, Fixture.intermediate], prepare: () -> Void = {},
                               line: UInt = #line) async throws {
        for http2 in [false, true] {
            let both = try await results(chain: chain, http2: http2, prepare: prepare)
            for (session, result) in both {
                XCTAssertEqual(result.code, .serverCertificateUntrusted, "\(name) \(session)", line: line)
                XCTAssertEqual(result.byteCount, 0, "\(name) \(session)", line: line)
            }
            XCTAssertEqual(both[0].result.message, both[1].result.message, name, line: line)
        }
    }

    private func nextToken(_ status: String) {
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"\(status)\"}}")
    }

    // MARK: the connection check

    func testAPinOfEachCertificate() async throws {
        try initialize()
        for pin in [Fixture.pin, Fixture.intermediatePin, Fixture.rootPin] {
            changePins([pin])
            try await assertAccepted(pin)
        }
        changePins([wrongPin])
        try await assertRefused("wrong pin")
    }

    func testTheManagedTrustRoots() async throws {
        try initialize([], roots: [Fixture.rootPin])
        try await assertAccepted("matching root")
        changePins([], roots: [wrongPin])
        try await assertRefused("root that does not match")
        changePins([wrongPin], roots: [Fixture.rootPin])
        try await assertRefused("wrong pin with a matching root")
    }

    func testAConnectionThatIsNotTrusted() async throws {
        try initialize()
        try await assertRefused("another host", chain: [Fixture.wrong, Fixture.intermediate])
        try await assertRefused("no intermediate", chain: [Fixture.good])
        trust(Fixture.other)
        try await assertRefused("another root")
        // a request without a token gets the check too
        changePins(nil)
        try await assertRefused("not an API domain")
        changePins([wrongPin])
        trust(Fixture.root)
        try await assertRefused("no token", prepare: { self.nextToken("NO_NETWORK") })
    }

    // MARK: requests without a token

    func testAHostThatIsNotAnAPIDomain() async throws {
        try initialize(nil, roots: [wrongPin])
        try await assertAccepted("not listed", hasToken: false)
    }

    func testAnExcludedURL() async throws {
        try initialize([wrongPin])
        ApproovService.addExclusionURLRegex(urlRegex: "^https://localhost")
        try await assertAccepted("excluded", hasToken: false)
        // an exclusion for some paths does not remove the check
        ApproovService.removeExclusionURLRegex(urlRegex: "^https://localhost")
        ApproovService.addExclusionURLRegex(urlRegex: "/v1/")
        try await assertRefused("excluded path")
        changePins([Fixture.pin])
        try await assertAccepted("excluded path", hasToken: false)
    }

    func testBypassMode() async throws {
        pins([wrongPin])
        try ApproovService.initialize(config: "", comment: nil)
        try await assertAccepted("bypass mode", hasToken: false, delegate: TrustingDelegate())
        // a token header of the app goes out as the app wrote it
        for (session, result) in try await results(delegate: TrustingDelegate(), change: { $0.setValue("own", forHTTPHeaderField: "Approov-Token") }) {
            XCTAssertEqual(result.headers["approov-token"], "own", session)
        }
        trust(Fixture.other)
        let refused = try await results()[1].result
        XCTAssertEqual(refused.code, .serverCertificateUntrusted)
        XCTAssertEqual(refused.byteCount, 0)
    }

    func testBeforeInitialize() async throws {
        try await assertAccepted("before initialize", hasToken: false, delegate: TrustingDelegate())
    }

    func testAFailedTokenFetch() async throws {
        try initialize()
        try await assertAccepted("no network", hasToken: false, prepare: { self.nextToken("NO_NETWORK") }, status: "NO_NETWORK")
    }

    // MARK: errors

    func testTheErrorOfTheRequestDecider() async throws {
        try initialize()
        ApproovService.setRequestDecider { _ in .fail }
        for status in ["SUCCESS", "NO_NETWORK"] {
            let both = try await results(prepare: { self.nextToken(status) }).map { $0.result }
            for result in both {
                XCTAssertEqual(result.code, status == "SUCCESS" ? .unknown : .networkConnectionLost)
                XCTAssertEqual(result.userInfoStatus, status)
                XCTAssertEqual(result.byteCount, 0)
            }
            XCTAssertEqual(both[0].message, both[1].message)
        }
    }

    func testAConnectionThatEndsEarly() async throws {
        try initialize()
        for http2 in [false, true] {
            for (name, answer) in [("no response", Answer(isMissing: true)), ("part of a body", Answer(isComplete: false, closes: true))] {
                let both = try await results(answer: answer, http2: http2).map { $0.result }
                XCTAssertNotNil(both[0].code, "\(name) \(http2)")
                XCTAssertEqual(both[1].code, both[0].code, "\(name) \(http2)")
            }
        }
    }

    // URLSession takes some of these as a body without a status
    func testAResponseThatIsNotHTTP() async throws {
        try initialize()
        for raw in ["HTTP/1.1 2x0 OK\r\n\r\n", "not a response\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: x\r\n\r\nok"] {
            let result = try await results(answer: Answer(raw: raw))[1].result
            XCTAssertEqual(result.code, .cannotParseResponse, raw)
        }
    }

    func testAServerWithoutTLS() async throws {
        try initialize()
        for text in ["HTTP/1.1 400 Bad Request\r\n\r\n", nil] {
            let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(PlainAnswer(text)) }
            }.bind(host: "127.0.0.1", port: 0).get()
            let port = try XCTUnwrap(server.localAddress?.port)
            let request = URLRequest(url: try XCTUnwrap(URL(string: "https://localhost:\(port)/")))
            var codes: [URLError.Code?] = []
            for session in [ApproovService.makeSession(configuration: .ephemeral), ApproovService.makeNIOSSLSession()] {
                do {
                    _ = try await session.data(for: request)
                    XCTFail("the server has no TLS")
                } catch { codes.append((error as? URLError)?.code) }
                session.invalidateAndCancel()
            }
            XCTAssertEqual(codes, [.secureConnectionFailed, .secureConnectionFailed], text ?? "closed")
            try await server.close().get()
        }
    }

    func testAURLWithoutAServer() async throws {
        try initialize()
        for (text, code) in [("https:///path", .cannotConnectToHost), ("https://localhost:0/", .cannotConnectToHost),
                             ("https://localhost:65536/", .cannotConnectToHost), ("https://localhost:99999999999999999999/", .cannotConnectToHost),
                             ("https://a%20b/", .cannotFindHost), ("https://unknown.invalid/", .cannotFindHost)] as [(String, URLError.Code)] {
            let url = try XCTUnwrap(URL(string: text), text)
            var sessions = [ApproovService.makeNIOSSLSession()]
            // URLSession gives an error for this URL that is not a URLError
            if text != "https://a%20b/" { sessions.append(ApproovService.makeSession(configuration: .ephemeral)) }
            for session in sessions {
                do {
                    _ = try await session.data(from: url)
                    XCTFail("there is no server")
                } catch { XCTAssertEqual((error as? URLError)?.code, code, text) }
                session.invalidateAndCancel()
            }
        }
    }

    func testAPortWithoutAServer() async throws {
        try initialize()
        let server = try await Loopback.start()
        let request = server.request()
        let sessions = [ApproovService.makeSession(configuration: .ephemeral), self.session(server)]
        try await server.server.close().get()
        for session in sessions {
            do {
                _ = try await session.data(for: request)
                XCTFail("there is no server")
            } catch { XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost) }
            session.invalidateAndCancel()
        }
    }

    // MARK: HTTP

    func testEachMethod() async throws {
        try initialize()
        for http2 in [false, true] {
            for method in ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "patch"] {
                for body in [nil, "", "sample-body"] as [String?] {
                    // GET and HEAD with a body have a test of their own
                    if ["GET", "HEAD"].contains(method), body == "sample-body" { continue }
                    let name = "\(method) \(body ?? "no body") \(http2)"
                    let both = try await results(http2: http2, change: {
                        $0.httpMethod = method
                        $0.httpBody = body.map { Data($0.utf8) }
                    })
                    // URLRequest can change the case of a method
                    var written = URLRequest(url: try XCTUnwrap(URL(string: "https://localhost/")))
                    written.httpMethod = method
                    var lengths: [[String]] = []
                    for (session, result) in both {
                        XCTAssertEqual(result.status, 200, "\(name) \(session) \(String(describing: result.code))")
                        XCTAssertEqual(result.body, method == "HEAD" ? "" : "ok", "\(name) \(session)")
                        let request = try XCTUnwrap(result.request, "\(name) \(session)")
                        XCTAssertEqual(request.head.method.rawValue, written.httpMethod, "\(name) \(session)")
                        XCTAssertEqual(request.body, body ?? "", "\(name) \(session)")
                        try assertSigned(request.head, "\(name) \(session)")
                        lengths.append(request.head.headers["content-length"])
                    }
                    XCTAssertEqual(lengths[1], lengths[0], name)
                    XCTAssertEqual(lengths[1], ["GET", "HEAD"].contains(method) ? [] : [String(body?.utf8.count ?? 0)], name)
                }
            }
        }
    }

    func testALengthOfZeroForGETAndHEAD() async throws {
        try initialize()
        for http2 in [false, true] {
            for method in ["GET", "HEAD"] {
                let both = try await results(http2: http2, change: {
                    $0.httpMethod = method
                    $0.httpBody = nil
                    $0.setValue("0", forHTTPHeaderField: "Content-Length")
                })
                for (session, result) in both {
                    let name = "\(method) \(session) \(http2)"
                    XCTAssertEqual(result.status, 200, "\(name) \(String(describing: result.code))")
                    let head = try XCTUnwrap(result.request, name).head
                    XCTAssertEqual(head.headers["content-length"], ["0"], name)
                    for signer in ["install", "account"] {
                        let input = head.headers.first(name: "signature-input")?.components(separatedBy: ", ").first { $0.hasPrefix(signer) }
                        XCTAssertTrue(input?.contains("\"content-length\"") ?? false, "\(name) \(signer)")
                    }
                    try assertSigned(head, name)
                }
            }
        }
    }

    func testTheHeadersOfTheConnection() async throws {
        try initialize()
        for http2 in [false, true] {
            for (name, value) in [("Connection", "keep-alive"), ("Keep-Alive", "timeout=5"), ("Proxy-Connection", "keep-alive"), ("Host", nil),
                                  ("TE", "trailers"), ("Trailer", "X-Sum"), ("X-Own", "a\tb")] as [(String, String?)] {
                let both = try await results(http2: http2, change: { request in
                    // the value that the session sends
                    let host = "localhost:\(request.url?.port ?? 0)"
                    request.setValue(value ?? host, forHTTPHeaderField: name)
                })
                for (session, result) in both {
                    XCTAssertEqual(result.status, 200, "\(name) \(session) \(http2) \(String(describing: result.code))")
                    let head = try XCTUnwrap(result.request, name).head
                    XCTAssertEqual(head.headers["host"].count, 1, "\(name) \(session) \(http2)")
                    try assertSigned(head, "\(name) \(session) \(http2)")
                }
                let key = name.lowercased()
                if ["te", "trailer", "x-own"].contains(key) {
                    XCTAssertEqual(both[1].result.headers[key], value, "\(name) \(http2)")
                    XCTAssertEqual(both[1].result.headers[key], both[0].result.headers[key], "\(name) \(http2)")
                } else if key != "host" {
                    // the session does not send the header of the app
                    XCTAssertNil(both[1].result.headers[key], "\(name) \(http2)")
                }
            }
            // URLSession sends these, but the signatures would not be valid or the session does not support them
            for (name, value) in [("Host", "other.test"), ("TE", "gzip"), ("Expect", "100-continue"), ("Upgrade", "h2c"),
                                  ("Proxy-Authorization", "own"), ("X-Own", "\u{E9}")] {
                let result = try await results(http2: http2, change: { $0.setValue(value, forHTTPHeaderField: name) })[1].result
                XCTAssertEqual(result.code, .unsupportedURL, "\(name) \(http2)")
                XCTAssertEqual(result.byteCount, 0, "\(name) \(http2)")
            }
        }
    }

    func testAnInformationalResponse() async throws {
        try initialize()
        for http2 in [false, true] {
            for (session, result) in try await results(answer: Answer(isEarly: true), http2: http2) {
                XCTAssertEqual(result.status, 200, "\(session) \(http2) \(String(describing: result.code))")
                XCTAssertEqual(result.body, "ok", "\(session) \(http2)")
            }
        }
    }

    func testTheTimeoutIsTheTimeWithoutProgress() async throws {
        try initialize()
        // the five pauses together are longer than the timeout
        let steady = Answer(parts: ["a", "b", "c", "d", "e"], pause: 1.2)
        let stopped = Answer(parts: ["a"], isComplete: false)
        for http2 in [false, true] {
            for (session, result) in try await results(answer: steady, http2: http2, change: { $0.timeoutInterval = 4.5 }) {
                XCTAssertEqual(result.body, "abcde", "\(session) \(http2) \(String(describing: result.code))")
            }
            for (session, result) in try await results(answer: stopped, http2: http2, change: { $0.timeoutInterval = 4.5 }) {
                XCTAssertEqual(result.code, .timedOut, "\(session) \(http2)")
            }
        }
    }

    func testTheTimeoutOfARequestThatWaitsForAConnection() async throws {
        try initialize()
        // The time of the TLS handshake, the time before the body, the timeout, and the number of requests. The computer
        // can be busy, so a request that must complete has at least 4 seconds more than it needs. A request that must
        // time out does so at least 2 seconds before it can complete.
        let cases: [(String, TimeInterval, TimeInterval, TimeInterval, Int)] = [
            ("each connection is in use", 0, 6, 10, 12), ("each connection is in use, with time", 0, 1, 10, 12),
            ("the connection opens", 6, 6, 10, 4), ("the connection opens too slowly", 3, 0, 1, 4),
        ]
        for (http2, post) in [(false, false), (false, true), (true, false), (true, true)] {
            // the four cases run at the same time, and not more, because the computer can be slow
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (name, handshake, pause, timeout, count) in cases {
                    group.addTask {
                        var all: [[String]] = []
                        for isNIO in [false, true] {
                            let server = try await Loopback.start(answer: Answer(pause: pause), http2: http2, handshakeDelay: handshake)
                            let session = isNIO ? self.session(server) : ApproovService.makeSession(configuration: .ephemeral)
                            var request = server.request(post: post)
                            request.timeoutInterval = timeout
                            all.append(await self.codes(session, request, count))
                            session.invalidateAndCancel()
                            try await server.server.close().get()
                        }
                        XCTAssertEqual(all[1], all[0], "\(name), http2 \(http2), post \(post)")
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    // sends a request many times at the same time
    private func codes(_ session: URLSession, _ request: URLRequest, _ count: Int) async -> [String] {
        return await withTaskGroup(of: String.self) { group in
            for _ in 0..<count {
                group.addTask {
                    do {
                        _ = try await session.data(for: request)
                        return "complete"
                    } catch { return "\((error as? URLError)?.code.rawValue ?? 0)" }
                }
            }
            return await group.reduce(into: [String]()) { $0.append($1) }.sorted()
        }
    }

    func testTheDefaultHeaders() async throws {
        try initialize()
        for http2 in [false, true] {
            let both = try await results(http2: http2).map { $0.result.headers }
            for name in ["user-agent", "accept", "accept-language"] {
                XCTAssertNotNil(both[0][name], name)
                XCTAssertEqual(both[1][name], both[0][name], "\(name) \(http2)")
                XCTAssertFalse(both[1]["signature-input"]?.contains(name) ?? true, name)
            }
            XCTAssertEqual(both[1]["accept-encoding"], "identity")
            // each other header is the same, but not its value, because each token and signature is new
            let ignored: Set = ["connection", "priority"]
            XCTAssertEqual(Set(both[1].keys).subtracting(ignored), Set(both[0].keys).subtracting(ignored), "\(http2)")
            let own = try await results(http2: http2, change: {
                for name in ["User-Agent", "Accept", "Accept-Language"] { $0.setValue("own", forHTTPHeaderField: name) }
            })
            for (session, result) in own {
                for name in ["user-agent", "accept", "accept-language"] { XCTAssertEqual(result.headers[name], "own", "\(session) \(name)") }
            }
        }
    }
}
#endif
