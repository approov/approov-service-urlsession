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
@testable import ApproovURLSessionPackage
import ApproovURLSessionNIOSSL

private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    typealias Decide = (URLRequest, @escaping (URLRequest?) -> Void) -> Void
    private let decide: Decide
    private let lock = NSLock()
    private var all: [URLRequest] = []
    var seen: [URLRequest] { lock.withLock { all } }

    init(_ decide: @escaping Decide) { self.decide = decide }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.withLock { all.append(request) }
        decide(request, completionHandler)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

// keeps the answer of a redirect for later
private final class Kept: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: ((URLRequest?) -> Void)?
    func keep(_ answer: @escaping (URLRequest?) -> Void) { lock.withLock { self.answer = answer } }
    func give(_ request: URLRequest?) { lock.withLock { answer }?(request) }
}

// redirects each request to the same URL, and takes some time for it
private final class SlowRedirects: IndependentTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [TimeInterval] = []
    var limits: [TimeInterval] { lock.withLock { all } }

    func send(_ request: URLRequest, limit: TimeInterval, client: IndependentClient, process: @escaping IndependentProcessing) async throws {
        lock.withLock { all.append(limit) }
        try await Task.sleep(nanoseconds: 400_000_000)
        client.response(HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": "/next"])!)
    }
    func end() {}
}

// gives a redirect with a body in three parts: the second one comes while the flow continues the transfer
private final class PartDuringDecision: IndependentTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Bool] = []
    private var isSecondGiven = false
    var states: [Bool] { lock.withLock { all } }

    func send(_ request: URLRequest, limit: TimeInterval, client: IndependentClient, process: @escaping IndependentProcessing) async throws {
        client.flow.start { isSuspended in
            let isFirstContinue = self.lock.withLock {
                let isFirst = !isSuspended && !self.all.contains(false)
                self.all.append(isSuspended)
                return isFirst
            }
            guard isFirstContinue else { return }
            Thread.detachNewThread {
                client.data(Data("second,".utf8))
                self.lock.withLock { self.isSecondGiven = true }
            }
            // holds this call of the flow, so that the second part comes before the client gets the response
            Thread.sleep(forTimeInterval: 0.2)
        }
        defer { client.flow.end() }
        client.response(HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": "/next"])!)
        client.data(Data("first,".utf8))
        // the wait has a limit, so that a failure does not stop the test
        for _ in 0..<1000 where !lock.withLock({ isSecondGiven }) { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000)
        client.data(Data("third".utf8))
    }
    func end() {}
}

// what the client of a route gets
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int?
    private var all = Data()
    private var isEarly = false
    var status: Int? { lock.withLock { code } }
    var body: String { lock.withLock { String(decoding: all, as: UTF8.self) } }
    var hasDataBeforeResponse: Bool { lock.withLock { isEarly } }

    func response(_ response: HTTPURLResponse) { lock.withLock { code = response.statusCode } }
    func data(_ part: Data) {
        lock.withLock {
            if code == nil { isEarly = true }
            all.append(part)
        }
    }
}

/// The redirects of a session from makeNIOSSLSession. Most cases run also on a session from makeSession, and the results
/// must be the same.
final class RedirectTests: NIOSSLTestCase, @unchecked Sendable {
    private struct Outcome: Equatable {
        var status: Int?
        var body: String?
        var url: String?
        var code: URLError.Code?
    }

    // a request that one of the servers got
    private struct Received: Equatable {
        let server: Int
        let method: String
        let uri: String
        let body: String
        let headers: [String: [String]]
    }

    // the path tells the server what to answer: /r/STATUS?LOCATION is a redirect, and /n/COUNT is a number of redirects
    private let respond: Respond = { request in
        let parts = request.head.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if parts[0].hasPrefix("/r/"), let status = Int(parts[0].dropFirst(3)) {
            return Answer(status: status, headers: parts.count < 2 ? [] : [("Location", parts[1].removingPercentEncoding ?? "")], parts: ["moved"])
        }
        if parts[0].hasPrefix("/n/"), let count = Int(parts[0].dropFirst(3)), count > 0 {
            return Answer(status: 302, headers: [("Location", "/n/\(count - 1)")])
        }
        return Answer()
    }

    private func redirect(_ server: Loopback, _ status: Int, _ location: String, method: String = "GET", body: String? = nil) throws -> URLRequest {
        let encoded = try XCTUnwrap(location.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        var request = server.request(path: "/r/\(status)?\(encoded)")
        request.setValue(nil, forHTTPHeaderField: "Approov-Token")
        request.httpMethod = method
        request.httpBody = body.map { Data($0.utf8) }
        request.timeoutInterval = 20
        return request
    }

    // URLSession can answer a HEAD request from a redirect in its cache
    private func sessionWithoutCache() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return ApproovService.makeSession(configuration: configuration)
    }

    private func send(_ session: URLSession, _ request: URLRequest, _ delegate: URLSessionTaskDelegate? = nil) async -> Outcome {
        do {
            let (data, response) = try await session.data(for: request, delegate: delegate)
            return Outcome(status: (response as? HTTPURLResponse)?.statusCode, body: String(decoding: data, as: UTF8.self),
                           url: response.url?.absoluteString)
        } catch { return Outcome(code: (error as? URLError)?.code) }
    }

    private func wait(_ name: String, line: UInt = #line, until isTrue: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !isTrue() {
            guard Date() < end else { return XCTFail("time passed: \(name)", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // runs a case with two servers for each HTTP version, and gives a session of each kind
    private func each(_ respond: Respond? = nil, _ body: ([Loopback], [URLSession], Bool) async throws -> Void) async throws {
        for http2 in [false, true] {
            var servers: [Loopback] = []
            for _ in 0..<2 { servers.append(try await Loopback.start(respond: respond ?? self.respond, http2: http2)) }
            let sessions = [sessionWithoutCache(), self.session(servers[0])]
            try await body(servers, sessions, http2)
            sessions.forEach { $0.invalidateAndCancel() }
            for server in servers { try await server.server.close().get() }
        }
    }

    // sends a request on each session, and checks that the outcomes and the requests that the servers got are the same
    @discardableResult
    private func compare(_ servers: [Loopback], _ sessions: [URLSession], _ request: URLRequest, _ name: String,
                         delegate: () -> URLSessionTaskDelegate? = { nil }, line: UInt = #line) async throws -> (Outcome, [Received]) {
        var outcomes: [Outcome] = [], received: [[Received]] = []
        for session in sessions {
            let counts = servers.map { $0.capture.requests.count }
            outcomes.append(await send(session, request, delegate()))
            var all: [(Date, Received)] = []
            for (index, server) in servers.enumerated() {
                for got in server.capture.requests.dropFirst(counts[index]) {
                    try assertSigned(got.head, name, line: line)
                    let names = ["authorization", "origin", "content-type", "content-length", "x-own", "host"]
                    let headers = Dictionary(uniqueKeysWithValues: names.map { ($0, got.head.headers[$0]) }).filter { !$0.value.isEmpty }
                    all.append((got.time, Received(server: index, method: got.head.method.rawValue, uri: got.head.uri, body: got.body, headers: headers)))
                }
            }
            received.append(all.sorted { $0.0 < $1.0 }.map { $0.1 })
        }
        XCTAssertEqual(outcomes[1], outcomes[0], name, line: line)
        XCTAssertEqual(received[1], received[0], name, line: line)
        return (outcomes[1], received[1])
    }

    // MARK: the rules of URLSession

    func testEachStatusAndMethod() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            for status in [301, 302, 303, 307, 308] {
                for method in ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"] {
                    for (index, server) in servers.enumerated() {
                        let name = "\(status) \(method) server \(index) \(http2)"
                        let hasBody = !["GET", "HEAD"].contains(method)
                        var request = try redirect(servers[0], status, "https://localhost:\(server.port)/end", method: method, body: hasBody ? "body" : nil)
                        for header in ["Authorization", "Origin", "X-Own"] { request.setValue("own", forHTTPHeaderField: header) }
                        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
                        let (outcome, received) = try await compare(servers, sessions, request, name)
                        XCTAssertEqual(outcome.status, 200, name)
                        let last = try XCTUnwrap(received.last, name)
                        let isChanged = status == 303 || (status < 303 && method == "POST")
                        XCTAssertEqual(received.count, 2, name)
                        XCTAssertEqual(last.server, index, name)
                        XCTAssertEqual(last.method, isChanged ? "GET" : method, name)
                        XCTAssertEqual(last.body, hasBody && !isChanged ? "body" : "", name)
                        XCTAssertEqual(last.headers["content-type"], isChanged ? nil : ["text/plain"], name)
                        XCTAssertNil(last.headers["authorization"], name)
                        XCTAssertEqual(last.headers["origin"], index == 0 ? ["own"] : nil, name)
                        XCTAssertEqual(last.headers["x-own"], ["own"], name)
                    }
                }
            }
        }
    }

    func testAResponseThatIsNotARedirect() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            for status in [200, 300, 304, 305, 306, 404] {
                let (outcome, received) = try await compare(servers, sessions, try redirect(servers[0], status, "/end"), "\(status) \(http2)")
                XCTAssertEqual(outcome.status, status)
                XCTAssertEqual(received.count, 1)
            }
            let (empty, _) = try await compare(servers, sessions, try redirect(servers[0], 302, ""), "empty \(http2)")
            XCTAssertEqual(empty.status, 302)
            // spaces around a value are part of it only with HTTP/2
            let (spaces, received) = try await compare(servers, sessions, try redirect(servers[0], 302, "  "), "spaces \(http2)")
            XCTAssertEqual(spaces.status, http2 ? 200 : 302)
            XCTAssertEqual(received.dropFirst().map { $0.uri }, http2 ? ["/r/%20%20"] : [])
            let (outcome, _) = try await compare(servers, sessions, servers[0].request(path: "/r/302"), "no location \(http2)")
            XCTAssertEqual(outcome.body, "moved")
        }
    }

    func testTheFormsOfALocation() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            let other = "localhost:\(servers[1].port)"
            for (location, uri) in [("/end", "/end"), ("end", "/r/end"), ("x/../end", "/r/end"), ("./end", "/r/end"), ("/a/../b/./c", "/a/../b/./c"),
                                    // the target of this one is a redirect to k=1
                                    ("?k=1", "/r/k=1"), ("  /end  ", http2 ? "/r/%20%20/end%20%20" : "/end"), ("//\(other)/end", "/end"), ("https://\(other)", "/"),
                                    ("https://\(other)?k=1", "/?k=1"), ("HTTPS://LOCALHOST:\(servers[1].port)/A", "/A"), ("/a%2fb?c=%2F", "/a%2fb?c=%2F"),
                                    ("/a b|c^d{e}\"<>", "/a%20b%7Cc%5Ed%7Be%7D%22%3C%3E"), ("/end#part", "/end"), ("/\u{FC}", "/%C3%BC"), ("/end?", "/end?")] {
                var request = try redirect(servers[0], 302, location)
                request.url = URL(string: try XCTUnwrap(request.url?.absoluteString) + "#old")
                let (outcome, received) = try await compare(servers, sessions, request, "\(location) \(http2)")
                XCTAssertEqual(outcome.status, 200, location)
                XCTAssertEqual(received.last?.uri, uri, location)
                XCTAssertEqual(outcome.url?.hasSuffix(location.contains("#") ? "#part" : "#old"), true, location)
            }
        }
    }

    // iOS 15 and 16 do not encode these characters themselves
    func testTheTargetOfALocation() throws {
        let url = try XCTUnwrap(URL(string: "https://a.test:8443/b/c?d=1#old"))
        for (location, target) in [("e f", "https://a.test:8443/b/e%20f#old"), ("/g|h#new", "https://a.test:8443/g%7Ch#new"),
                                   ("//b.test", "https://b.test/#old"), ("?x", "https://a.test:8443/b/c?x#old")] {
            XCTAssertEqual(IndependentRoute.target(of: location, from: url)?.absoluteString, target)
        }
    }

    func testALocationThatIsNotAURL() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            let (outcome, received) = try await compare(servers, sessions, try redirect(servers[0], 302, "http://["), "\(http2)")
            XCTAssertEqual(outcome.code, .cannotFindHost)
            XCTAssertEqual(received.count, 1)
        }
    }

    // URLSession sends the old value to another server, so this case has no comparison
    func testTheHostHeaderOfTheApp() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            let host = "localhost:\(servers[0].port)"
            for server in servers {
                var request = try redirect(servers[0], 302, "https://localhost:\(server.port)/end")
                request.setValue(host, forHTTPHeaderField: "Host")
                let outcome = await send(sessions[1], request)
                XCTAssertEqual(outcome.status, 200, "\(http2)")
                let head = try XCTUnwrap(server.capture.heads.last)
                XCTAssertEqual(head.uri, "/end")
                XCTAssertEqual(head.headers["host"], ["localhost:\(server.port)"], "\(http2)")
                try assertSigned(head, "\(http2)")
            }
        }
    }

    func testTheNumberOfRedirects() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            for count in [20, 21] {
                var request = servers[0].request(path: "/n/\(count)")
                request.setValue(nil, forHTTPHeaderField: "Approov-Token")
                let (outcome, received) = try await compare(servers, sessions, request, "\(count) \(http2)")
                XCTAssertEqual(outcome.code, count == 20 ? nil : .httpTooManyRedirects)
                XCTAssertEqual(received.count, 21)
            }
        }
    }

    func testARedirectToAnotherScheme() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            for location in ["other://localhost/a", "mailto:a@b.test"] {
                let (outcome, received) = try await compare(servers, sessions, try redirect(servers[0], 302, location), "\(location) \(http2)")
                XCTAssertEqual(outcome.code, .unsupportedURL, location)
                XCTAssertEqual(received.count, 1)
            }
            // URLSession loads a data: URL, and a test can have a permission for http
            for (location, code) in [("http://localhost:\(servers[1].port)/", .appTransportSecurityRequiresSecureConnection), ("data:,a", .unsupportedURL)]
                as [(String, URLError.Code)] {
                let outcome = await send(sessions[1], try redirect(servers[0], 302, location))
                XCTAssertEqual(outcome.code, code, location)
            }
            XCTAssertEqual(servers[1].capture.connections, 0)
        }
    }

    // MARK: the protection

    func testEachTargetHasItsOwnPins() async throws {
        trust(Fixture.root, Fixture.addressRoot)
        pins([Fixture.rootPin], address: [Fixture.addressRootPin])
        try ApproovService.initialize(config: testConfig, comment: nil)
        for http2 in [false, true] {
            let first = try await Loopback.start(respond: respond, http2: http2)
            let good = try await Loopback.start(chain: [Fixture.address], http2: http2), wrong = try await Loopback.start(http2: http2)
            let sessions = [sessionWithoutCache(), self.session(first)]
            for session in sessions {
                var outcome = await send(session, try redirect(first, 302, "https://127.0.0.1:\(good.port)/"))
                XCTAssertEqual(outcome.status, 200, "\(http2)")
                outcome = await send(session, try redirect(first, 302, "https://127.0.0.1:\(wrong.port)/"))
                XCTAssertEqual(outcome.code, .serverCertificateUntrusted, "\(http2)")
                session.invalidateAndCancel()
            }
            XCTAssertEqual(good.capture.requests.count, 2)
            XCTAssertTrue(wrong.capture.requests.isEmpty)
            for server in [first, good, wrong] { try await server.server.close().get() }
        }
    }

    func testOnlyTheURLOfTheAppGetsQueryValues() async throws {
        try initialize()
        ApproovService.addSubstitutionQueryParam(key: "k")
        for http2 in [false, true] {
            for isNIO in [false, true] {
                let redirected = Flag()
                // the server redirects to another path, and then to the URL of the app
                let server = try await Loopback.start(respond: { request in
                    let host = request.head.headers.first(name: "host") ?? ""
                    if request.head.uri.hasPrefix("/other") {
                        redirected.isSet = true
                        return Answer(status: 302, headers: [("Location", "https://\(host)/own?k=placeholder")])
                    }
                    return redirected.isSet ? Answer() : Answer(status: 302, headers: [("Location", "/other?k=placeholder")])
                }, http2: http2)
                let session = isNIO ? self.session(server) : sessionWithoutCache()
                let outcome = await send(session, server.request(path: "/own?k=placeholder"))
                XCTAssertEqual(outcome.status, 200, "\(isNIO) \(http2)")
                XCTAssertEqual(server.capture.heads.map { $0.uri }, ["/own?k=demo-value", "/other?k=placeholder", "/own?k=demo-value"], "\(isNIO) \(http2)")
                session.invalidateAndCancel()
                try await server.server.close().get()
            }
        }
    }

    // MARK: the delegate of the task

    func testADelegateThatFollowsChangesOrStops() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            let decisions: [(String, (URLRequest) -> URLRequest?)] = [
                ("follow", { $0 }), ("stop", { _ in nil }),
                ("change", { request in
                    var request = request
                    request.url = URL(string: "https://localhost:\(servers[1].port)/changed")
                    request.httpMethod = "PUT"
                    // the same length as the old body
                    request.httpBody = Data("text".utf8)
                    request.setValue("new", forHTTPHeaderField: "X-Own")
                    return request
                })]
            for (name, decide) in decisions {
                var delegates: [RedirectDelegate] = []
                var request = try redirect(servers[0], 307, "/end", method: "POST", body: "body")
                request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
                let (outcome, received) = try await compare(servers, sessions, request, "\(name) \(http2)", delegate: {
                    delegates.append(RedirectDelegate { $1(decide($0)) })
                    return delegates.last
                })
                XCTAssertEqual(outcome.status, name == "stop" ? 307 : 200, name)
                XCTAssertEqual(outcome.body, name == "stop" ? "moved" : "ok", name)
                XCTAssertEqual(received.count, name == "stop" ? 1 : 2, name)
                if name == "change" { XCTAssertEqual(received.last?.body, "text") }
                XCTAssertEqual(delegates.count, 2)
                for delegate in delegates {
                    XCTAssertEqual(delegate.seen.map { $0.url?.path }, ["/end"], name)
                    // the delegate gets the request as the app wrote it
                    for header in ["Approov-Token", "Signature", "Signature-Input", "Content-Digest"] {
                        XCTAssertNil(delegate.seen.first?.value(forHTTPHeaderField: header), "\(name) \(header)")
                    }
                }
            }
        }
    }

    func testADelegateThatAnswersLateOrTwice() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            let late = RedirectDelegate { request, answer in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    answer(request)
                    answer(nil)
                }
            }
            let outcome = await send(sessions[1], try redirect(servers[0], 302, "/end"), late)
            XCTAssertEqual(outcome.status, 200, "\(http2)")
            XCTAssertEqual(servers[0].capture.heads.count, 2)
            // the delegate gives two streams, for a data task and for an upload of data
            for isUpload in [false, true] {
                let twice = RedirectDelegate { request, answer in
                    for body in ["first", "second"] {
                        var request = request
                        request.httpMethod = "PUT"
                        request.httpBodyStream = InputStream(data: Data(body.utf8))
                        request.setValue(String(body.utf8.count), forHTTPHeaderField: "Content-Length")
                        answer(request)
                    }
                }
                let name = "upload \(isUpload) \(http2)", count = servers[0].capture.heads.count
                if isUpload {
                    let request = try redirect(servers[0], 307, "/end", method: "POST")
                    let (_, response) = try await sessions[1].upload(for: request, from: Data("body".utf8), delegate: twice)
                    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, name)
                } else {
                    let outcome = await send(sessions[1], try redirect(servers[0], 302, "/end"), twice)
                    XCTAssertEqual(outcome.status, 200, name)
                }
                XCTAssertEqual(servers[0].capture.requests.dropFirst(count).map { $0.body }, [isUpload ? "body" : "", "first"], name)
            }
        }
    }

    func testACancelWhileTheDelegateDoesNotAnswer() async throws {
        try initialize()
        try await each { servers, sessions, http2 in
            for session in sessions {
                let count = servers[0].capture.requests.count
                let kept = Kept()
                let silent = RedirectDelegate { _, answer in kept.keep(answer) }
                let request = try redirect(servers[0], 302, "/end")
                let task = Task { await self.send(session, request, silent) }
                await wait("the delegate has the redirect") { !silent.seen.isEmpty }
                task.cancel()
                let outcome = await task.value
                XCTAssertEqual(outcome.code, .cancelled, "\(http2)")
                // an answer after the end has no effect
                kept.give(silent.seen.first)
                try await Task.sleep(nanoseconds: 200_000_000)
                XCTAssertEqual(servers[0].capture.requests.count, count + 1, "\(http2)")
            }
        }
    }

    // MARK: the body of a redirect

    func testABodyOfARedirectThatStops() async throws {
        try initialize()
        try await each({ request in
            guard request.head.uri == "/stops" else { return Answer() }
            return Answer(status: 302, headers: [("Location", "/end"), ("Content-Type", "application/octet-stream")], parts: ["part"], isComplete: false)
        }) { servers, sessions, http2 in
            var request = servers[0].request(path: "/stops")
            request.setValue(nil, forHTTPHeaderField: "Approov-Token")
            request.timeoutInterval = 10
            let (outcome, received) = try await compare(servers, sessions, request, "\(http2)")
            XCTAssertEqual(outcome.status, 200, "\(http2)")
            XCTAssertEqual(outcome.body, "ok", "\(http2)")
            XCTAssertEqual(received.map { $0.uri }, ["/stops", "/end"], "\(http2)")
            for session in sessions {
                let next = await send(session, servers[0].request(path: "/next"))
                XCTAssertEqual(next.body, "ok", "\(http2)")
            }
        }
    }

    func testALargeBodyOfARedirect() async throws {
        try initialize()
        let size = 60_000_000
        try await each({ request in
            guard request.head.uri == "/large" else { return Answer() }
            return Answer(status: 302, headers: [("Location", "/end"), ("Content-Type", "application/octet-stream")], size: size)
        }) { servers, sessions, http2 in
            for (index, session) in sessions.enumerated() {
                // URLSession does not complete a large body of a redirect that the delegate stops, so the first session only follows
                for isFollowed in index == 0 ? [true] : [true, false] {
                    let name = "session \(index) followed \(isFollowed) \(http2)"
                    let capture = servers[0].capture, before = capture.sentCount, isStopped = Flag()
                    let slow = RedirectDelegate { request, answer in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) {
                            isStopped.isSet = capture.sentCount - before < size / 2
                            answer(isFollowed ? request : nil)
                        }
                    }
                    var request = servers[0].request(path: "/large")
                    request.setValue(nil, forHTTPHeaderField: "Approov-Token")
                    let outcome = await send(session, request, slow)
                    XCTAssertEqual(slow.seen.count, 1, name)
                    XCTAssertTrue(isStopped.isSet, name)
                    XCTAssertEqual(outcome.status, isFollowed ? 200 : 302, name)
                    XCTAssertEqual(outcome.body?.utf8.count, isFollowed ? 2 : size, name)
                }
            }
        }
    }

    func testAPartThatComesDuringTheDecision() async throws {
        let transport = PartDuringDecision(), collected = Collected()
        let route = IndependentRoute(resourceTimeout: 10, transport: transport)
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://a.test/")))
        let client = IndependentClient(response: { collected.response($0) }, data: { collected.data($0) },
                                       needsBody: { _ in }, sent: { _, _, _ in }, flow: IndependentFlow())
        try await route.execute(request, appURL: request.url, client: client, process: { request, _ in request }, redirect: { _, _, _ in nil })
        XCTAssertEqual(collected.status, 302)
        XCTAssertFalse(collected.hasDataBeforeResponse, "the data came before the response")
        XCTAssertEqual(collected.body, "first,second,third")
        XCTAssertEqual(transport.states.first, true, "the transfer did not stop")
        XCTAssertEqual(transport.states.last, false, "the transfer did not continue")
    }

    // MARK: the time

    func testTheLimitOfAllRedirectsTogether() async throws {
        let transport = SlowRedirects()
        let route = IndependentRoute(resourceTimeout: 1, transport: transport)
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://a.test/")))
        do {
            let client = IndependentClient(response: { _ in XCTFail("the client got a redirect") }, data: { _ in },
                                           needsBody: { _ in }, sent: { _, _, _ in }, flow: IndependentFlow())
            try await route.execute(request, appURL: request.url, client: client, process: { request, _ in request }, redirect: { _, next, _ in next })
            XCTFail("the redirects have no limit")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        let limits = transport.limits
        XCTAssertGreaterThan(limits.count, 1)
        XCTAssertEqual(limits, limits.sorted(by: >))
    }
}
#endif
