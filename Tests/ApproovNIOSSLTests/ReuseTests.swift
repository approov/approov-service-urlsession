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
import NIOCore
import NIOHTTP2
import NIOTransportServices
import Network
import XCTest
@testable import ApproovURLSessionNIOSSL
@testable import ApproovURLSessionPackage

/// When a session uses a connection again. Most cases run with HTTP/1.1 and HTTP/2.
final class ReuseTests: NIOSSLTestCase, @unchecked Sendable {
    private struct Outcome: Equatable {
        var status: Int?
        var body: String?
        var code: URLError.Code?
        static func ok(_ body: String = "ok") -> Outcome { return Outcome(status: 200, body: body) }
        static func failed(_ code: URLError.Code) -> Outcome { return Outcome(code: code) }
    }

    // the answer with the path and body of its request
    private let echo: Respond = { Answer(parts: ["\($0.head.uri) \($0.body)"]) }

    private func request(_ server: Loopback, _ path: String = "/", post: String? = nil, timeout: TimeInterval = 20,
                         host: String = "localhost") -> URLRequest {
        var request = server.request(host: host, path: path)
        request.setValue(nil, forHTTPHeaderField: "Approov-Token")
        request.timeoutInterval = timeout
        if let post {
            request.httpMethod = "POST"
            request.httpBody = Data(post.utf8)
        }
        return request
    }

    private func send(_ session: URLSession, _ request: URLRequest) async -> Outcome {
        do {
            let (data, response) = try await session.data(for: request)
            return Outcome(status: (response as? HTTPURLResponse)?.statusCode, body: String(decoding: data, as: UTF8.self))
        } catch { return .failed((error as? URLError)?.code ?? .unknown) }
    }

    // sends the requests at the same time, and gives the outcomes in the order of the requests
    private func send(_ session: URLSession, _ requests: [URLRequest]) async -> [Outcome] {
        return await withTaskGroup(of: (Int, Outcome).self) { group in
            for (index, request) in requests.enumerated() { group.addTask { (index, await self.send(session, request)) } }
            return await group.reduce(into: Array(repeating: Outcome(), count: requests.count)) { $0[$1.0] = $1.1 }
        }
    }

    // starts a request that the server does not answer completely, and waits until the server has it
    private func open(_ session: URLSession, _ server: Loopback, _ request: URLRequest) async -> Task<Outcome, Never> {
        let count = server.capture.requests.count
        let task = Task { await self.send(session, request) }
        await wait("the server has the request") { server.capture.requests.count > count }
        return task
    }

    private func wait(_ name: String, _ seconds: TimeInterval = 5, line: UInt = #line, until isTrue: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !isTrue() {
            guard Date() < end else { return XCTFail("time passed: \(name)", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // runs a case with each HTTP version, and checks that HTTP/1.1 requests are not pipelined
    private func both(_ respond: @escaping Respond = { _ in Answer() }, _ body: (Loopback, URLSession, Bool) async throws -> Void) async throws {
        for http2 in [false, true] {
            let server = try await Loopback.start(respond: respond, http2: http2)
            let session = self.session(server)
            try await body(server, session, http2)
            XCTAssertFalse(server.capture.isPipelined)
            session.invalidateAndCancel()
            try await server.server.close().get()
        }
    }

    // MARK: the check

    func testNewPinsNeedANewConnection() async throws {
        try initialize()
        try await both { server, session, http2 in
            self.changePins([Fixture.pin])
            var outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok())
            self.changePins([wrongPin, Fixture.rootPin])
            outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1], "\(http2)")
            await wait("the old connection closes") { server.capture.closedConnections == [0] }
            // only the request fetches the token, so the package reads these pins while it processes it
            self.pins([wrongPin])
            let count = server.capture.received.count
            outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .failed(.serverCertificateUntrusted))
            XCTAssertEqual(server.capture.connections, 3)
            await wait("the refused connection closes") { server.capture.closedConnections == [0, 1, 2] }
            // an HTTP/2 client can send frames of its own on the first connections, but no request
            if !http2 { XCTAssertEqual(server.capture.received.count, count) }
            XCTAssertEqual(server.capture.requests.count, 2)
        }
    }

    func testPinsThatChangeDuringTheCheck() async throws {
        try initialize()
        for mode in [HTTPMode.http1, .negotiate] {
            changePins([Fixture.pin])
            let server = try await Loopback.start(http2: mode == .negotiate)
            let once = Once()
            let transport = try server.transport(mode: mode, beforeCheck: {
                // the connection is checked against these pins, but it counts as one from before the change, so it gets no request
                once.run { self.changePins([Fixture.pin, Fixture.rootPin]) }
            })
            for _ in 0..<3 { _ = try await transport.send(server.request()) }
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [1, 1, 1])
            transport.end()
            try await server.server.close().get()
        }
    }

    func testNoRequestUsesAConnectionWithOldPins() async throws {
        try initialize()
        let server = try await Loopback.start(respond: echo, http2: true)
        let once = Once()
        let transport = try server.transport(mode: .negotiate, beforeCheck: {
            once.run {
                Thread.sleep(forTimeInterval: 0.3)
                self.changePins([Fixture.pin, Fixture.rootPin])
            }
        })
        let first = Task { try await transport.send(server.request(path: "/first")) }
        await fulfillment(of: [server.capture.accepted], timeout: 5)
        let second = Task { try await transport.send(server.request(path: "/second")) }
        _ = try await (first.value, second.value)
        XCTAssertEqual(server.capture.requests.first { $0.head.uri == "/first" }?.connection, 1)
        XCTAssertEqual(server.capture.requests.first { $0.head.uri == "/second" }?.connection, 1)
        transport.end()
        try await server.server.close().get()
    }

    func testPinsThatChangeDuringARequest() async throws {
        try initialize()
        try await both({ $0.connection == 0 ? Answer(parts: ["a", "b"], pause: 0.3) : Answer() }) { server, session, _ in
            self.changePins([Fixture.pin])
            let first = await open(session, server, request(server))
            self.changePins([Fixture.rootPin])
            let second = await send(session, request(server))
            XCTAssertEqual(second, .ok())
            let outcome = await first.value
            XCTAssertEqual(outcome, .ok("ab"))
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1])
            await wait("the old connection closes") { server.capture.closedConnections == [0] }
        }
    }

    func testChangesOfTheProtectionNeedANewConnection() async throws {
        try await both { server, session, _ in
            ApproovService.resetForTesting()
            self.trust(Fixture.root)
            _ = await send(session, request(server))
            try self.initialize()
            _ = await send(session, request(server))
            ApproovService.addExclusionURLRegex(urlRegex: "^https://localhost")
            _ = await send(session, request(server))
            ApproovService.removeExclusionURLRegex(urlRegex: "^https://localhost")
            let outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1, 1, 2])
        }
    }

    func testEachWaitingRequestFailsWhenTheConnectionIsRefused() async throws {
        try initialize([wrongPin])
        try await both { server, session, http2 in
            let outcomes = await send(session, (0..<8).map { request(server, "/\($0)", post: "body") })
            XCTAssertEqual(outcomes, Array(repeating: .failed(.serverCertificateUntrusted), count: 8), "\(http2)")
            XCTAssertEqual(server.capture.received.count, 0)
            XCTAssertLessThanOrEqual(server.capture.connections, 2, "the requests did not wait")
        }
    }

    func testTwoSessionsDoNotShareAConnection() async throws {
        try initialize()
        try await both { server, session, _ in
            let other = self.session(server)
            for session in [session, other, session, other] { _ = await send(session, request(server)) }
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1, 0, 1])
            other.invalidateAndCancel()
            await wait("its connection closes") { server.capture.closedConnections == [1] }
        }
    }

    // MARK: more than one server

    func testEachServerGetsItsOwnRequests() async throws {
        try initialize()
        for http2 in [false, true] {
            var servers: [Loopback] = []
            for _ in 0..<4 { servers.append(try await Loopback.start(respond: echo, http2: http2)) }
            let session = self.session(servers[0])
            // the path has the number of the server and the number of the request
            let outcomes = await send(session, (0..<80).map { request(servers[$0 % 4], "/\($0 % 4)/\($0)") })
            XCTAssertEqual(outcomes, (0..<80).map { .ok("/\($0 % 4)/\($0) ") }, "\(http2)")
            for (index, server) in servers.enumerated() {
                XCTAssertEqual(Set(server.capture.heads.map { $0.uri }), Set((0..<80).filter { $0 % 4 == index }.map { "/\(index)/\($0)" }))
                XCTAssertEqual(server.capture.requests.count, 20)
                for head in server.capture.heads { XCTAssertEqual(head.headers["host"], ["localhost:\(server.port)"]) }
                XCTAssertLessThanOrEqual(server.capture.connections, http2 ? 1 : 6)
                XCTAssertFalse(server.capture.isPipelined)
            }
            session.finishTasksAndInvalidate()
            await wait("each connection closes") { servers.allSatisfy { $0.capture.closedConnections.count == $0.capture.connections } }
            for server in servers { try await server.server.close().get() }
        }
    }

    func testEachHostHasItsOwnPins() async throws {
        trust(Fixture.root, Fixture.addressRoot)
        pins([Fixture.rootPin], address: [Fixture.addressRootPin])
        try ApproovService.initialize(config: testConfig, comment: nil)
        for http2 in [false, true] {
            let name = try await Loopback.start(http2: http2), address = try await Loopback.start(chain: [Fixture.address], http2: http2)
            let session = self.session(name)
            for (server, host, isAccepted) in [(name, "localhost", true), (address, "127.0.0.1", true),
                                               (name, "127.0.0.1", false), (address, "localhost", false)] {
                let count = server.capture.requests.count
                let outcome = await send(session, request(server, host: host))
                XCTAssertEqual(outcome, isAccepted ? .ok() : .failed(.serverCertificateUntrusted), "\(host) \(isAccepted) \(http2)")
                XCTAssertEqual(server.capture.requests.count, isAccepted ? count + 1 : count)
            }
            // the certificate is valid for the address, but its pin is the one of the other host
            self.pins([Fixture.rootPin], address: [Fixture.rootPin])
            _ = try? ApproovService.fetchToken(url: "https://localhost/")
            let outcome = await send(session, request(address, host: "127.0.0.1"))
            XCTAssertEqual(outcome, .failed(.serverCertificateUntrusted), "\(http2)")
            self.pins([Fixture.rootPin], address: [Fixture.addressRootPin])
            _ = try? ApproovService.fetchToken(url: "https://localhost/")
            session.invalidateAndCancel()
            for server in [name, address] { try await server.server.close().get() }
        }
    }

    func testAnAddressAndADotAtTheEnd() async throws {
        trust(Fixture.root, Fixture.addressRoot)
        try initialize()
        for http2 in [false, true] {
            for (host, address, chain) in [("127.0.0.1", "127.0.0.1", [Fixture.address]), ("[::1]", "::1", [Fixture.address]),
                                           ("localhost.", "127.0.0.1", [Fixture.good, Fixture.intermediate])] {
                let server = try await Loopback.start(chain: chain, http2: http2, address: address)
                let session = self.session(server)
                let outcome = await send(session, request(server, host: host))
                XCTAssertEqual(outcome, .ok(), "\(host) \(http2)")
                XCTAssertEqual(server.capture.heads.first?.headers["host"], ["\(host):\(server.port)"], "\(http2)")
                session.invalidateAndCancel()
                try await server.server.close().get()
            }
        }
    }

    func testARequestWhoseServerChanges() async throws {
        try initialize()
        let server = try await Loopback.start(), other = try await Loopback.start()
        let transport = try server.transport()
        do {
            _ = try await transport.send(server.request()) { request in
                var request = request
                request.url = other.request().url
                return request
            }
            XCTFail("the request was sent")
        } catch { XCTAssertEqual(error as? TransportError, .unsupportedRequest) }
        XCTAssertTrue(server.capture.requests.isEmpty)
        XCTAssertEqual(other.capture.connections, 0)
        transport.end()
        do {
            _ = try await transport.send(other.request())
            XCTFail("the transport has ended")
        } catch { XCTAssertTrue(error is CancellationError) }
        let count = try await transport.loop.submit { transport.pools.count }.get()
        XCTAssertEqual(count, 1, "only the pool of the first request")
        for server in [server, other] { try await server.server.close().get() }
    }

    // MARK: reuse

    func testRequestsInSequenceUseOneConnection() async throws {
        try initialize()
        try await both(echo) { server, session, _ in
            for index in 0..<10 {
                let outcome = await send(session, request(server, "/\(index)"))
                XCTAssertEqual(outcome, .ok("/\(index) "))
            }
            XCTAssertEqual(server.capture.requests.map { $0.connection }, Array(repeating: 0, count: 10))
            XCTAssertEqual(server.capture.connections, 1)
            XCTAssertFalse(server.capture.heads.contains { $0.headers["connection"].contains("close") })
        }
    }

    func testRequestsAtTheSameTime() async throws {
        try initialize()
        try await both({ Answer(parts: ["\($0.head.uri) \($0.body)"], pause: 0.02) }) { server, session, http2 in
            let outcomes = await send(session, (0..<20).map { request(server, "/\($0)", post: $0 % 2 == 0 ? "body\($0)" : nil) })
            XCTAssertEqual(outcomes, (0..<20).map { .ok("/\($0) " + ($0 % 2 == 0 ? "body\($0)" : "")) })
            XCTAssertEqual(server.capture.requests.count, 20)
            if http2 {
                XCTAssertEqual(server.capture.connections, 1)
            } else {
                XCTAssertLessThanOrEqual(server.capture.connections, 6)
                XCTAssertGreaterThan(server.capture.connections, 1)
            }
        }
    }

    func testEachRequestHasItsOwnHeadersAndBody() async throws {
        try initialize()
        try await both(echo) { server, session, _ in
            for (path, body) in [("/1", nil), ("/2", "second"), ("/3", nil)] as [(String, String?)] {
                var request = self.request(server, path, post: body)
                request.setValue(path, forHTTPHeaderField: "X-Own\(path.dropFirst())")
                let outcome = await send(session, request)
                XCTAssertEqual(outcome, .ok("\(path) \(body ?? "")"))
            }
            let requests = server.capture.requests
            XCTAssertEqual(requests.map { $0.connection }, [0, 0, 0])
            XCTAssertEqual(requests.map { $0.head.method.rawValue }, ["GET", "POST", "GET"])
            XCTAssertEqual(requests.map { $0.head.headers["content-length"] }, [[], ["6"], []])
            for (index, request) in requests.enumerated() {
                XCTAssertEqual(request.head.headers.filter { $0.name.lowercased().hasPrefix("x-own") }.map { $0.value }, ["/\(index + 1)"])
            }
            XCTAssertEqual(Set(requests.map { $0.head.headers["approov-token"] }).count, 3)
        }
    }

    func testLargeBodies() async throws {
        try initialize()
        // the content does not repeat with the size of a write, so that parts in a wrong order are found
        let block = (0..<1_000_003).map { UInt8(97 + $0 % 23) }
        let large = Data((0..<30).flatMap { _ in block })
        let text = String(decoding: large, as: UTF8.self)
        try await both({ $0.head.method == .GET ? Answer(bytes: Array(large)) : Answer() }) { server, session, http2 in
            let (body, _) = try await session.data(for: request(server, timeout: 60))
            // not XCTAssertEqual, which writes both values
            XCTAssertTrue(body == large, "\(http2) \(body.count)")
            // the test server is too slow for a large body with HTTP/1.1
            guard http2 else { return }
            var put = request(server, timeout: 60)
            put.httpMethod = "PUT"
            put.httpBody = large
            let outcome = await send(session, put)
            XCTAssertEqual(outcome, .ok())
            let sent = try XCTUnwrap(server.capture.requests.last)
            XCTAssertEqual(sent.head.headers["content-length"], [String(large.count)])
            XCTAssertTrue(sent.body == text, "\(sent.body.utf8.count)")
        }
    }

    func testARequestThatEndsEarlyDoesNotStopTheOthers() async throws {
        try initialize()
        for end in ["cancel", "timeout"] {
            try await both({ request in
                switch request.head.uri {
                case "/early": return Answer(parts: ["a"], isComplete: false)
                case "/slow": return Answer(parts: ["a", "b", "c", "d"], pause: 0.3)
                default: return Answer()
                }
            }) { server, session, http2 in
                let slow = await open(session, server, request(server, "/slow"))
                let first = end == "timeout" ? request(server, "/early", timeout: 0.5) : request(server, "/early")
                let early = await open(session, server, first)
                if end == "cancel" { early.cancel() }
                var outcome = await early.value
                XCTAssertEqual(outcome, .failed(end == "cancel" ? .cancelled : .timedOut), end)
                outcome = await slow.value
                XCTAssertEqual(outcome, .ok("abcd"), "\(end) \(http2)")
                outcome = await send(session, request(server, "/next"))
                XCTAssertEqual(outcome, .ok())
                let connection = { (path: String) in server.capture.requests.first { $0.head.uri == path }?.connection }
                XCTAssertEqual(connection("/next"), connection("/slow"), "\(end) \(http2)")
                if http2 {
                    XCTAssertEqual(server.capture.connections, 1, end)
                } else {
                    XCTAssertEqual(server.capture.connections, 2, end)
                    await wait("its connection closes") { server.capture.closedConnections == [connection("/early") ?? -1] }
                }
            }
        }
    }

    func testResponsesThatKeepTheConnection() async throws {
        try initialize()
        let answers = [("103", Answer(isEarly: true)), ("204", Answer(status: 204)), ("304", Answer(status: 304)),
                       ("empty", Answer(parts: [])), ("chunks", Answer(parts: ["a", "b"], isChunked: true)), ("other", Answer())]
        try await both({ answers[$0.number].1 }) { server, session, http2 in
            for (name, answer) in answers {
                let outcome = await send(session, request(server))
                XCTAssertEqual(outcome, Outcome(status: answer.status, body: answer.hasBody ? answer.parts.joined() : ""), "\(name) \(http2)")
            }
            XCTAssertEqual(server.capture.connections, 1, "\(http2)")
        }
    }

    func testResponsesThatDoNotKeepTheConnection() async throws {
        try initialize()
        let answers = [("close", Answer(headers: [("Connection", "close")])), ("HTTP/1.0", Answer(version: "1.0")),
                       ("a part of a response", Answer(extra: "HT")), ("a second response", Answer(extra: "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nwrong")),
                       ("an empty line", Answer(parts: ["a", "b"], isChunked: true, extra: "\r\n")), ("idle 0", Answer(headers: [("Keep-Alive", "timeout=0")]))]
        for (name, answer) in answers {
            let server = try await Loopback.start(respond: { $0.connection == 0 ? answer : Answer() })
            let session = self.session(server)
            var outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok(answer.parts.joined()), name)
            outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok(), name)
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1], name)
            session.invalidateAndCancel()
            try await server.server.close().get()
        }
    }

    // MARK: waiting requests

    func testAWaitingRequestCanBeCancelled() async throws {
        try initialize()
        let server = try await Loopback.start(respond: echo, http2: true)
        let transport = try server.transport(mode: .negotiate, beforeCheck: { Thread.sleep(forTimeInterval: 1) })
        // the second case cancels the request that opened the connection
        for cancelled in [1, 0] {
            let opened = server.capture.connections
            var tasks: [Task<TransportResponse, Error>] = []
            for index in 0..<3 {
                tasks.append(Task { try await transport.send(server.request(path: "/\(cancelled)/\(index)")) })
                await wait("the connection opens") { server.capture.connections > opened }
            }
            var waiting = 0
            for _ in 0..<100 where waiting < 3 {
                waiting = try await transport.loop.submit { transport.pools.first?.waiting.count ?? 0 }.get()
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(waiting, 3)
            let start = Date()
            tasks[cancelled].cancel()
            for (index, task) in tasks.enumerated() {
                do {
                    let response = try await task.value
                    XCTAssertNotEqual(index, cancelled)
                    XCTAssertEqual(String(decoding: response.body, as: UTF8.self), "/\(cancelled)/\(index) ")
                } catch {
                    XCTAssertEqual(index, cancelled)
                    XCTAssertTrue(error is CancellationError)
                }
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), 10)
            XCTAssertEqual(server.capture.connections, opened + 1)
            XCTAssertFalse(server.capture.heads.contains { $0.uri == "/\(cancelled)/\(cancelled)" })
            // the next case needs a new connection
            changePins([Fixture.pin, cancelled == 1 ? Fixture.rootPin : wrongPin])
        }
        transport.end()
        try await server.server.close().get()
    }

    func testTheLimitOfStreamsOfTheServer() async throws {
        try initialize()
        let server = try await Loopback.start(answer: Answer(pause: 0.05), http2: true, streamLimit: 2)
        let session = self.session(server)
        let outcomes = await send(session, (0..<8).map { request(server, "/\($0)", post: "body") })
        XCTAssertEqual(outcomes, Array(repeating: .ok(), count: 8))
        XCTAssertEqual(server.capture.connections, 1)
        session.invalidateAndCancel()
        try await server.server.close().get()
    }

    // MARK: lost connections

    func testTheServerClosesAnIdleConnection() async throws {
        try initialize()
        try await both { server, session, _ in
            var outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok())
            try? await server.capture.channel(0).close().get()
            outcome = await send(session, request(server, post: "body"))
            XCTAssertEqual(outcome, .ok())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1])
        }
    }

    func testTheServerClosesAUsedConnectionWithoutAnAnswer() async throws {
        try initialize()
        for post in [nil, "body"] {
            try await both({ $0.connection == 0 && $0.number == 1 ? Answer(isMissing: true) : Answer() }) { server, session, http2 in
                _ = await send(session, request(server, "/first"))
                let outcome = await send(session, request(server, "/second", post: post))
                let sent = server.capture.requests.filter { $0.head.uri == "/second" }
                if post == nil {
                    XCTAssertEqual(outcome, .ok(), "\(http2)")
                    XCTAssertEqual(sent.map { $0.connection }, [0, 1])
                    // each attempt has its own token and signatures
                    XCTAssertEqual(Set(sent.map { $0.head.headers["approov-token"] }).count, 2)
                    XCTAssertEqual(Set(sent.map { $0.head.headers["signature"] }).count, 2)
                } else {
                    XCTAssertEqual(outcome, .failed(.networkConnectionLost), "\(http2)")
                    XCTAssertEqual(sent.map { $0.connection }, [0])
                }
            }
        }
    }

    func testTheMethodsThatAreSentAgain() async throws {
        try initialize()
        for (method, isSentAgain) in [("HEAD", true), ("PUT", false), ("PATCH", false), ("DELETE", false), ("OPTIONS", false)] {
            try await both({ $0.connection == 0 && $0.number == 1 ? Answer(isMissing: true) : Answer() }) { server, session, http2 in
                let name = "\(method) \(http2)"
                var outcome = await send(session, request(server))
                XCTAssertEqual(outcome, .ok(), name)
                var second = request(server, "/second")
                second.httpMethod = method
                outcome = await send(session, second)
                XCTAssertEqual(outcome, isSentAgain ? .ok("") : .failed(.networkConnectionLost), name)
                let requests = server.capture.requests.filter { $0.head.uri == "/second" }
                XCTAssertEqual(requests.map { $0.connection }, isSentAgain ? [0, 1] : [0], name)
                XCTAssertEqual(requests.map { $0.head.method.rawValue }, Array(repeating: method, count: requests.count), name)
                for request in requests { try assertSigned(request.head, name) }
                // each time has new signatures
                XCTAssertEqual(Set(requests.map { $0.head.headers["signature"] }).count, requests.count, name)
            }
        }
    }

    func testTheResponseToHEAD() async throws {
        try initialize()
        for hasLength in [true, false] {
            try await both({ _ in Answer(hasLength: hasLength) }) { server, session, http2 in
                var head = request(server)
                head.httpMethod = "HEAD"
                for _ in 0..<2 {
                    let outcome = await send(session, head)
                    XCTAssertEqual(outcome, .ok(""), "\(hasLength) \(http2)")
                }
                XCTAssertEqual(server.capture.requests.count, 2, "\(hasLength) \(http2)")
                // without a length, HTTP/1.1 can use another connection
                if hasLength || http2 { XCTAssertEqual(server.capture.connections, 1, "\(hasLength) \(http2)") }
            }
        }
    }

    func testARequestIsSentAgainOnlyOnce() async throws {
        try initialize()
        try await both({ $0.head.uri == "/first" ? Answer() : Answer(isMissing: true) }) { server, session, _ in
            _ = await send(session, request(server, "/first"))
            var outcome = await send(session, request(server, "/second"))
            XCTAssertEqual(outcome, .failed(.networkConnectionLost))
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0, 1])
            // not after a failure on a new connection
            outcome = await send(session, request(server, "/third"))
            XCTAssertEqual(outcome, .failed(.networkConnectionLost))
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0, 1, 2])
        }
    }

    func testARequestWithAPartOfAResponseIsNotSentAgain() async throws {
        try initialize()
        try await both({ $0.number == 1 ? Answer(parts: ["a"], isComplete: false, closes: true) : Answer() }) { server, session, _ in
            _ = await send(session, request(server))
            let outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .failed(.networkConnectionLost))
            XCTAssertEqual(server.capture.requests.count, 2)
        }
        // also if it is less than the header of the response
        let server = try await Loopback.start(respond: { $0.number == 1 ? Answer(raw: "HTT") : Answer() })
        let session = self.session(server)
        _ = await send(session, request(server))
        let outcome = await send(session, request(server))
        XCTAssertEqual(outcome.status, nil)
        XCTAssertEqual(server.capture.requests.count, 2)
        session.invalidateAndCancel()
        try await server.server.close().get()
    }

    func testGoAway() async throws {
        try initialize()
        let server = try await Loopback.start(respond: { request in
            switch request.head.uri {
            case "/open": return Answer(parts: ["a", "b"], pause: 0.3)
            // the streams are 1, 3, 5 and 7, and the server accepts 1 to 3
            case "/last" where request.connection == 0: return Answer(isSilent: true, goAway: 3)
            case "/refused" where request.connection == 0: return Answer(isSilent: true)
            default: return Answer()
            }
        }, http2: true)
        let session = self.session(server)
        _ = await send(session, request(server))
        let accepted = await open(session, server, request(server, "/open", post: "1"))
        let refused = await open(session, server, request(server, "/refused", post: "2"))
        let last = await open(session, server, request(server, "/last", post: "3"))
        var outcome = await refused.value
        XCTAssertEqual(outcome, .ok())
        outcome = await last.value
        XCTAssertEqual(outcome, .ok())
        outcome = await accepted.value
        XCTAssertEqual(outcome, .ok("ab"))
        _ = await send(session, request(server))
        func connections(_ path: String) -> [Int] { return server.capture.requests.filter { $0.head.uri == path }.map { $0.connection } }
        XCTAssertEqual(connections("/open"), [0])
        XCTAssertEqual(connections("/refused"), [0, 1])
        XCTAssertEqual(connections("/last"), [0, 1])
        XCTAssertEqual(connections("/"), [0, 1])
        await wait("the old connection closes") { server.capture.closedConnections == [0] }
        XCTAssertEqual(server.capture.connections, 2)
        session.invalidateAndCancel()
        try await server.server.close().get()
    }

    func testARefusedStream() async throws {
        try initialize()
        for (reset, expected) in [(HTTP2ErrorCode.refusedStream, Outcome.ok()), (.internalError, .failed(.networkConnectionLost))] {
            let server = try await Loopback.start(respond: { $0.connection == 0 && $0.number == 1 ? Answer(reset: reset) : Answer() }, http2: true)
            let session = self.session(server)
            _ = await send(session, request(server))
            let outcome = await send(session, request(server, post: "body"))
            XCTAssertEqual(outcome, expected, "\(reset)")
            XCTAssertEqual(server.capture.requests.map { $0.connection }, expected.code == nil ? [0, 0, 1] : [0, 0])
            session.invalidateAndCancel()
            try await server.server.close().get()
        }
    }

    // MARK: idle connections

    func testAnIdleConnectionCloses() async throws {
        try initialize()
        for mode in [HTTPMode.http1, .http2] {
            let server = try await Loopback.start(http2: mode == .http2)
            let transport = try server.transport(mode: mode, idleTimeout: 4)
            // the two waits together are longer than the idle time, to show that the second request starts it again
            for _ in 0..<2 {
                _ = try await transport.send(server.request())
                try await Task.sleep(nanoseconds: 2_200_000_000)
            }
            XCTAssertEqual(server.capture.closedConnections, [])
            await wait("the idle connection closes", 10) { server.capture.closedConnections == [0] }
            _ = try await transport.send(server.request())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0, 1])
            transport.end()
            try await server.server.close().get()
        }
    }

    func testTheKeepAliveHeaderMakesTheIdleTimeShorter() async throws {
        try initialize()
        let server = try await Loopback.start(answer: Answer(headers: [("Keep-Alive", "max=5, timeout=4")]))
        let session = self.session(server)
        _ = await send(session, request(server))
        _ = await send(session, request(server))
        XCTAssertEqual(server.capture.connections, 1)
        await wait("the idle connection closes", 10) { server.capture.closedConnections == [0] }
        session.invalidateAndCancel()
        try await server.server.close().get()
    }

    // a timer does not run while the device sleeps, but the clock does
    func testAnIdleConnectionAfterSleep() async throws {
        try initialize()
        for mode in [HTTPMode.http1, .http2] {
            let server = try await Loopback.start(http2: mode == .http2)
            let clock = Clock()
            let transport = try server.transport(mode: mode, clock: { clock.now })
            _ = try await transport.send(server.request())
            // the idle time starts a moment after the response
            try await Task.sleep(nanoseconds: 100_000_000)
            clock.now += 29_000_000_000
            _ = try await transport.send(server.request())
            try await Task.sleep(nanoseconds: 100_000_000)
            clock.now += 30_000_000_000
            _ = try await transport.send(server.request())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0, 1])
            transport.end()
            try await server.server.close().get()
        }
    }

    func testAConnectionWhosePathChanged() async throws {
        try initialize()
        try await both({ _ in Answer(parts: ["a", "b"], pause: 0.2) }) { server, session, http2 in
            let open = await open(session, server, request(server))
            try await fire(NIOTSNetworkEvents.BetterPathAvailable(), on: transport(session))
            var outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok("ab"))
            outcome = await open.value
            XCTAssertEqual(outcome, .ok("ab"))
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1], "\(http2)")
            await wait("the old connection closes") { server.capture.closedConnections == [0] }
        }
    }

    // MARK: a lost network

    private let notViable = NIOTSNetworkEvents.ViabilityUpdate(isViable: false)

    // MARK: the processing

    // calls an action for each processing of a request, with the number of the processing
    private func onProcessing(_ action: @escaping @Sendable (Int) -> ApproovDecision) -> Counter {
        let counter = Counter()
        ApproovService.setRequestDecider { _ in action(counter.add()) }
        return counter
    }

    func testTheSignaturesAreNewWhenARequestIsSent() async throws {
        try initialize()
        let wait: TimeInterval = 18
        // the time of the TLS handshake, the requests that are open before, the limit of streams, and if the connection is lost
        let cases: [(name: String, handshake: TimeInterval, open: Int, streams: Int, isLost: Bool, http2: [Bool], posts: [String?])] = [
            ("opens", wait, 0, 100, false, [false, true], [nil, "body"]),
            ("six connections", 0, 6, 100, false, [false], [nil, "body"]),
            ("one stream", 0, 1, 1, false, [true], [nil, "body"]),
            ("lost", 0, 0, 100, true, [false, true], [nil])]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for item in cases {
                for http2 in item.http2 {
                    for post in item.posts {
                        group.addTask {
                            let name = "\(item.name) \(http2) \(post ?? "GET")"
                            let server = try await Loopback.start(respond: { request in
                                switch request.head.uri {
                                case "/open": return Answer(pause: wait)
                                case "/last" where item.isLost && request.connection == 0: return Answer(pause: wait, isMissing: true)
                                default: return Answer()
                                }
                            }, http2: http2, streamLimit: item.streams, handshakeDelay: item.handshake)
                            let session = self.session(server)
                            if item.isLost { _ = await self.send(session, self.request(server)) }
                            var tasks: [Task<Outcome, Never>] = []
                            for _ in 0..<item.open { tasks.append(await self.open(session, server, self.request(server, "/open", timeout: 60))) }
                            let outcome = await self.send(session, self.request(server, "/last", post: post, timeout: 60))
                            XCTAssertEqual(outcome, .ok(), name)
                            for task in tasks {
                                let outcome = await task.value
                                XCTAssertEqual(outcome, .ok(), name)
                            }
                            XCTAssertEqual(server.capture.requests.filter { $0.head.uri == "/last" }.count, item.isLost ? 2 : 1, name)
                            for request in server.capture.requests {
                                XCTAssertGreaterThanOrEqual(try self.timeLeft(request), 10, name)
                                try self.assertSigned(request.head, name)
                            }
                            session.invalidateAndCancel()
                            try await server.server.close().get()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func testAProcessingThatTakesLongerThanTheTimeout() async throws {
        try initialize()
        let counter = onProcessing { _ in Thread.sleep(forTimeInterval: 3.5); return .proceed }
        try await both { server, session, http2 in
            let before = counter.count
            // on a new connection, and then on one that is used
            for _ in 0..<2 {
                let outcome = await send(session, request(server, timeout: 3))
                XCTAssertEqual(outcome, .ok(), "\(http2)")
            }
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0])
            XCTAssertEqual(counter.count - before, 2)
        }
    }

    func testAProcessingThatFails() async throws {
        try initialize()
        for isUsed in [false, true] {
            try await both { server, session, http2 in
                if isUsed { _ = await send(session, request(server)) }
                let counter = self.onProcessing { _ in .fail }
                let outcome = await send(session, request(server, "/failed", post: "body"))
                XCTAssertEqual(outcome, .failed(.unknown), "\(http2)")
                XCTAssertEqual(counter.count, 1)
                ApproovService.setRequestDecider(nil)
                _ = await send(session, request(server, "/next"))
                XCTAssertFalse(server.capture.heads.contains { $0.uri == "/failed" })
                XCTAssertEqual(server.capture.connections, 1, "the connection stays available \(http2)")
            }
        }
    }

    func testACancelDuringTheProcessing() async throws {
        try initialize()
        for isUsed in [false, true] {
            try await both { server, session, http2 in
                if isUsed { _ = await send(session, request(server)) }
                let isProcessing = XCTestExpectation(description: "the processing runs")
                let counter = self.onProcessing { number in
                    if number == 1 {
                        isProcessing.fulfill()
                        Thread.sleep(forTimeInterval: 1)
                    }
                    return .proceed
                }
                let task = Task { await self.send(session, self.request(server, "/cancelled")) }
                await self.fulfillment(of: [isProcessing], timeout: 5)
                task.cancel()
                var outcome = await task.value
                XCTAssertEqual(outcome, .failed(.cancelled))
                outcome = await send(session, request(server, "/next"))
                XCTAssertEqual(outcome, .ok())
                try await Task.sleep(nanoseconds: 1_100_000_000)
                XCTAssertEqual(counter.count, 2)
                XCTAssertFalse(server.capture.heads.contains { $0.uri == "/cancelled" })
                XCTAssertEqual(server.capture.connections, 1, "\(http2)")
                ApproovService.setRequestDecider(nil)
            }
        }
    }

    func testARequestKeepsItsPlaceDuringTheProcessing() async throws {
        try initialize()
        for http2 in [false, true] {
            let server = try await Loopback.start(http2: http2, streamLimit: 1)
            let session = self.session(server)
            _ = await send(session, request(server))
            let isProcessing = XCTestExpectation(description: "the processing runs")
            let counter = onProcessing { number in
                if number == 1 {
                    isProcessing.fulfill()
                    Thread.sleep(forTimeInterval: 1)
                }
                return .proceed
            }
            let first = Task { await self.send(session, self.request(server, "/first")) }
            await fulfillment(of: [isProcessing], timeout: 5)
            let second = await send(session, request(server, "/second"))
            let outcome = await first.value
            XCTAssertEqual([outcome, second], [.ok(), .ok()])
            // the second request waits for the stream, or has a connection of its own
            XCTAssertEqual(server.capture.requests.map { $0.head.uri }, http2 ? ["/", "/first", "/second"] : ["/", "/second", "/first"])
            XCTAssertEqual(server.capture.requests.map { $0.connection }, http2 ? [0, 0, 0] : [0, 1, 0])
            XCTAssertEqual(counter.count, 2)
            ApproovService.setRequestDecider(nil)
            session.invalidateAndCancel()
            try await server.server.close().get()
        }
    }

    func testAChangeDuringTheProcessing() async throws {
        try initialize()
        for changesPins in [true, false] {
            for isUsed in [false, true] {
                for post in [nil, "body"] {
                    try await both { server, session, http2 in
                        let name = "\(http2) pins \(changesPins) used \(isUsed) \(post ?? "GET")"
                        self.changePins([Fixture.pin])
                        if isUsed { _ = await send(session, request(server)) }
                        let counter = self.onProcessing { number in
                            guard number == 1 else { return .proceed }
                            if changesPins {
                                self.changePins([Fixture.pin, Fixture.rootPin])
                            } else {
                                server.capture.channel(0).close(promise: nil)
                                Thread.sleep(forTimeInterval: 0.3)
                            }
                            return .proceed
                        }
                        let outcome = await send(session, request(server, "/changed", post: post))
                        XCTAssertEqual(outcome, .ok(), name)
                        let sent = server.capture.requests.filter { $0.head.uri == "/changed" }
                        XCTAssertEqual(sent.map { $0.connection }, [1], name)
                        XCTAssertEqual(counter.count, 2, name)
                        for request in sent {
                            XCTAssertGreaterThanOrEqual(try timeLeft(request), 10, name)
                            try self.assertSigned(request.head, name)
                        }
                        if !http2 {
                            let text = String(decoding: server.capture.received, as: UTF8.self)
                            XCTAssertEqual(text.components(separatedBy: " HTTP/1.1\r\n").count - 1, isUsed ? 2 : 1, name)
                        }
                        ApproovService.setRequestDecider(nil)
                        await wait("the old connection closes") { server.capture.closedConnections.contains(0) }
                    }
                }
            }
        }
    }

    func testTheLimitsOfTheProcessing() async throws {
        try initialize()
        for mode in [HTTPMode.http1, .http2] {
            let server = try await Loopback.start(http2: mode == .http2)
            let transport = try server.transport(mode: mode)
            // the limit for the complete request applies to the processing too
            var start = Date()
            do {
                _ = try await transport.send(server.request(), limit: 3) { Thread.sleep(forTimeInterval: 8); return $0 }
                XCTFail("the request has no limit")
            } catch { XCTAssertEqual(error as? TransportError, .timedOut) }
            XCTAssertLessThan(Date().timeIntervalSince(start), 7)
            // a processed request that the transport cannot send leaves the connection open
            do {
                _ = try await transport.send(server.request()) { var request = $0; request.setValue("\u{e9}", forHTTPHeaderField: "X-Own"); return request }
                XCTFail("the request was sent")
            } catch { XCTAssertEqual(error as? TransportError, .unsupportedRequest) }
            XCTAssertEqual(server.capture.connections, 1)
            XCTAssertEqual(server.capture.closedConnections, [])
            // the end of the session does not wait for the processing
            start = Date()
            let isProcessing = XCTestExpectation(description: "the processing runs")
            let task = Task {
                try await transport.send(server.request()) { isProcessing.fulfill(); Thread.sleep(forTimeInterval: 8); return $0 }
            }
            await fulfillment(of: [isProcessing], timeout: 5)
            transport.end()
            do {
                _ = try await task.value
                XCTFail("the request was sent")
            } catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertLessThan(Date().timeIntervalSince(start), 7)
            await wait("the connection closes") { server.capture.closedConnections == [0] }
            XCTAssertEqual(server.capture.requests.count, 0)
            try await server.server.close().get()
        }
    }

    // a server can close each connection before it gets a request
    func testEachConnectionClosesDuringTheProcessing() async throws {
        try initialize()
        try await both { server, session, http2 in
            let counter = self.onProcessing { _ in
                server.capture.channel(server.capture.connections - 1).close(promise: nil)
                Thread.sleep(forTimeInterval: 0.2)
                return .proceed
            }
            let outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .failed(.networkConnectionLost), "\(http2)")
            XCTAssertEqual(counter.count, 3)
            XCTAssertEqual(server.capture.connections, 3)
            XCTAssertEqual(server.capture.requests.count, 0)
            ApproovService.setRequestDecider(nil)
        }
    }

    // the SDK gives new pins only with a token fetch
    func testARefusedConnectionGetsNewPins() async throws {
        try initialize()
        try await both { server, session, http2 in
            self.changePins([wrongPin])
            self.pins([Fixture.pin])
            let outcomes = await send(session, (0..<3).map { request(server, "/\($0)", post: "body") })
            XCTAssertEqual(outcomes, Array(repeating: .ok(), count: 3), "\(http2)")
            XCTAssertFalse(server.capture.requests.contains { $0.connection == 0 })
        }
        // the new pins can be wrong too
        changePins([wrongPin])
        try await both { server, session, http2 in
            let counter = self.onProcessing { _ in .proceed }
            let outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .failed(.serverCertificateUntrusted), "\(http2)")
            XCTAssertEqual(counter.count, 1)
            XCTAssertEqual(server.capture.requests.count, 0)
            XCTAssertEqual(server.capture.connections, 1)
            ApproovService.setRequestDecider(nil)
        }
    }

    func testTheRequestDeciderStopsARequestAfterARefusedConnection() async throws {
        try initialize([wrongPin])
        try await both { server, session, http2 in
            let counter = self.onProcessing { _ in .fail }
            let outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .failed(.unknown), "\(http2)")
            XCTAssertEqual(counter.count, 1, "\(http2)")
            XCTAssertEqual(server.capture.requests.count, 0, "\(http2)")
            ApproovService.setRequestDecider(nil)
        }
    }

    func testTheRequestDeciderDoesNotRunWithoutAConnection() async throws {
        try initialize()
        let counter = onProcessing { _ in .fail }
        for mode in [HTTPMode.http1, .http2] {
            let server = try await Loopback.start(http2: mode == .http2)
            let session = self.session(server, mode: mode)
            // the address of the server is not available after it closes
            let request = request(server)
            try await server.server.close().get()
            let outcome = await send(session, request)
            XCTAssertEqual(outcome, .failed(.cannotConnectToHost), "\(mode)")
            XCTAssertEqual(counter.count, 0, "\(mode)")
            session.invalidateAndCancel()
        }
    }

    // MARK: the networks that a request permits

    func testTheNetworksThatARequestPermits() async throws {
        guard #available(iOS 17.0, *) else { throw XCTSkip("The parameters of a connection are available from iOS 17") }
        try initialize()
        try await both { server, session, http2 in
            // the first request has no limits, and no later one can use its connection
            _ = await send(session, request(server))
            for index in 0..<7 {
                let cellular = index & 4 != 0, expensive = index & 2 != 0, constrained = index & 1 != 0
                var request = self.request(server)
                request.allowsCellularAccess = cellular
                request.allowsExpensiveNetworkAccess = expensive
                request.allowsConstrainedNetworkAccess = constrained
                for _ in 0..<2 {
                    let outcome = await send(session, request)
                    XCTAssertEqual(outcome, .ok())
                }
                let name = "\(http2) \(cellular) \(expensive) \(constrained)"
                XCTAssertEqual(server.capture.requests.suffix(2).map { $0.connection }, [index + 1, index + 1], name)
                let local = try XCTUnwrap(server.capture.channel(index + 1).remoteAddress?.port)
                let channels = try await transport(session).channelsForTesting()
                let channel = try XCTUnwrap(channels.first { $0.localAddress?.port == local }, name)
                let connection = try await channel.getOption(NIOTSChannelOptions.connection).get()
                let parameters = try XCTUnwrap(connection?.parameters)
                XCTAssertEqual(parameters.prohibitedInterfaceTypes ?? [], cellular ? [] : [.cellular], name)
                XCTAssertEqual(parameters.prohibitExpensivePaths, !expensive, name)
                XCTAssertEqual(parameters.prohibitConstrainedPaths, !constrained, name)
            }
            _ = await send(session, request(server))
            XCTAssertEqual(server.capture.requests.last?.connection, 0)
            XCTAssertEqual(server.capture.connections, 8)
            // the rules for the pins apply to each connection
            self.changePins([Fixture.pin, http2 ? Fixture.rootPin : wrongPin])
            var limited = request(server)
            limited.allowsCellularAccess = false
            for request in [request(server), limited, limited] { _ = await send(session, request) }
            XCTAssertEqual(server.capture.requests.suffix(3).map { $0.connection }, [8, 9, 9], "\(http2)")
            session.invalidateAndCancel()
            await wait("each connection closes") { server.capture.closedConnections.count == 10 }
        }
    }

    private func transport(_ session: URLSession) throws -> Transport {
        let context = (session.delegate as? ApproovProtectedSessionDelegate)?.context
        return try XCTUnwrap((context?.independent?.transport as? SessionTransport)?.transport.get())
    }

    // sends an event of the network to each connection whose TCP connection is open
    private func fire(_ event: any Sendable, on transport: Transport) async throws {
        let channels = try await transport.channelsForTesting().filter { $0.isActive }
        XCTAssertFalse(channels.isEmpty)
        for channel in channels {
            try await channel.eventLoop.submit { channel.pipeline.fireUserInboundEventTriggered(event) }.get()
        }
    }

    func testARequestWhoseNetworkIsLost() async throws {
        try initialize()
        let silent = Answer(isSilent: true), part = Answer(parts: ["a"], isComplete: false)
        // the last value is how many times the server gets the request
        let cases: [(name: String, post: String?, isUsed: Bool, answer: Answer, outcome: Outcome, count: Int)] = [
            ("POST", "body", true, silent, .failed(.networkConnectionLost), 1),
            ("GET", nil, true, silent, .ok(), 2),
            ("GET with a part of a response", nil, true, part, .failed(.networkConnectionLost), 1),
            ("first GET", nil, false, silent, .failed(.networkConnectionLost), 1),
            ("first POST", "body", false, silent, .failed(.networkConnectionLost), 1)]
        for item in cases {
            try await both({ $0.head.uri == "/open" && $0.connection == 0 ? item.answer : Answer() }) { server, session, http2 in
                let name = "\(item.name) \(http2)"
                if item.isUsed {
                    let outcome = await send(session, request(server))
                    XCTAssertEqual(outcome, .ok(), name)
                }
                let open = await open(session, server, request(server, "/open", post: item.post))
                // the part of the response arrives
                if !item.answer.isSilent { try await Task.sleep(nanoseconds: 200_000_000) }
                let start = Date()
                try await fire(notViable, on: transport(session))
                var outcome = await open.value
                XCTAssertEqual(outcome, item.outcome, name)
                XCTAssertLessThan(Date().timeIntervalSince(start), 2, name)
                await wait("the connection closes") { server.capture.closedConnections == [0] }
                outcome = await send(session, request(server, "/next"))
                XCTAssertEqual(outcome, .ok(), name)
                XCTAssertEqual(server.capture.requests.filter { $0.head.uri == "/open" }.map { $0.connection }, Array(0..<item.count), name)
                XCTAssertEqual(server.capture.requests.last?.connection, 1, name)
                XCTAssertEqual(server.capture.connections, 2, name)
            }
        }
    }

    func testEachStreamWhoseNetworkIsLost() async throws {
        try initialize()
        let server = try await Loopback.start(respond: { request in
            guard request.connection == 0, request.number > 0 else { return Answer() }
            return request.head.uri == "/part" ? Answer(parts: ["a"], isComplete: false) : Answer(isSilent: true)
        }, http2: true)
        let session = self.session(server)
        let first = await send(session, request(server))
        XCTAssertEqual(first, .ok())
        let cases: [(path: String, post: String?, outcome: Outcome, connections: [Int])] = [
            ("/get1", nil, .ok(), [0, 1]), ("/post1", "1", .failed(.networkConnectionLost), [0]),
            ("/part", nil, .failed(.networkConnectionLost), [0]),
            ("/get2", nil, .ok(), [0, 1]), ("/post2", "2", .failed(.networkConnectionLost), [0])]
        var tasks: [Task<Outcome, Never>] = []
        for item in cases { tasks.append(await open(session, server, request(server, item.path, post: item.post))) }
        // the part of the response arrives
        try await Task.sleep(nanoseconds: 200_000_000)
        let start = Date()
        try await fire(notViable, on: transport(session))
        for (item, task) in zip(cases, tasks) {
            let outcome = await task.value
            XCTAssertEqual(outcome, item.outcome, item.path)
            XCTAssertEqual(server.capture.requests.filter { $0.head.uri == item.path }.map { $0.connection }, item.connections, item.path)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(server.capture.connections, 2)
        session.invalidateAndCancel()
        try await server.server.close().get()
    }

    func testAnIdleConnectionWhoseNetworkIsLost() async throws {
        try initialize()
        try await both { server, session, http2 in
            var outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok())
            try await fire(notViable, on: transport(session))
            await wait("the connection closes") { server.capture.closedConnections == [0] }
            outcome = await send(session, request(server, post: "body"))
            XCTAssertEqual(outcome, .ok())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1], "\(http2)")
        }
    }

    func testTheNetworkIsLostWhileAConnectionOpens() async throws {
        try initialize()
        // first the server does not answer the handshake, then the connection check takes long
        for (stall, http2) in [(true, false), (false, false), (false, true)] {
            let server = try await Loopback.start(stall: stall, http2: http2)
            let checks = Once(), isChecking = XCTestExpectation(description: "the check runs")
            let transport = try server.transport(mode: .negotiate, beforeCheck: {
                checks.run { isChecking.fulfill() }
                Thread.sleep(forTimeInterval: 1)
            })
            let sender = SessionTransport(transport: .success(transport))
            let client = IndependentClient(response: { _ in XCTFail("a response") }, data: { _ in },
                                           needsBody: { _ in }, sent: { _, _, _ in }, flow: IndependentFlow())
            let tasks = [nil, "body", nil].map { post in
                let request = self.request(server, post: post)
                return Task { try await sender.send(request, limit: 60, client: client, process: { $0 }) }
            }
            if stall {
                await wait("the server has the first bytes of TLS") { !server.capture.received.isEmpty }
            } else {
                await fulfillment(of: [isChecking], timeout: 5)
            }
            var waiting = 0
            for _ in 0..<100 where waiting < 3 {
                waiting = try await transport.loop.submit { transport.pools.first?.waiting.count ?? 0 }.get()
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertEqual(waiting, 3)
            let start = Date()
            try await fire(notViable, on: transport)
            for task in tasks {
                do {
                    try await task.value
                    XCTFail("a response")
                } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost, "\(stall) \(http2)") }
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
            // the check ends after the connection closed
            if !stall { try await Task.sleep(nanoseconds: 1_200_000_000) }
            XCTAssertTrue(server.capture.requests.isEmpty)
            // without TLS the server gets the handshake itself
            if !stall { XCTAssertTrue(server.capture.received.isEmpty) }
            XCTAssertEqual(server.capture.connections, 1)
            transport.end()
            try await server.server.close().get()
        }
    }

    func testAnEventBeforeTheConnectionOpens() async throws {
        try initialize()
        for http2 in [false, true] {
            let server = try await Loopback.start(http2: http2)
            let transport = try server.transport(mode: .negotiate)
            let fired = transport.loop.makePromise(of: Bool.self)
            let event = notViable
            // looks in each turn of the event loop, so it finds the channel before TCP connects
            @Sendable func look() {
                guard let channel = transport.pools.first?.connections.first?.channel else { return transport.loop.execute(look) }
                let isActive = channel.isActive
                channel.pipeline.fireUserInboundEventTriggered(event)
                fired.succeed(isActive)
            }
            transport.loop.execute(look)
            let first = try await transport.send(server.request()), second = try await transport.send(server.request())
            XCTAssertEqual([first.status, second.status], [200, 200])
            let wasActive = try await fired.futureResult.get()
            XCTAssertFalse(wasActive)
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0], "\(http2)")
            transport.end()
            try await server.server.close().get()
        }
    }

    func testAConnectionThatIsViable() async throws {
        try initialize()
        try await both({ _ in Answer(parts: ["a", "b"], pause: 0.2) }) { server, session, http2 in
            let open = await open(session, server, request(server))
            try await fire(NIOTSNetworkEvents.ViabilityUpdate(isViable: true), on: transport(session))
            var outcome = await open.value
            XCTAssertEqual(outcome, .ok("ab"))
            outcome = await send(session, request(server))
            XCTAssertEqual(outcome, .ok("ab"))
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0], "\(http2)")
        }
    }

    // MARK: the end of a session

    func testAnInvalidSessionClosesItsConnections() async throws {
        try initialize()
        for cancels in [true, false] {
            weak var old: URLSession?
            weak var context: ApproovSessionContext?
            weak var pool: ConnectionPool?
            weak var channel: AnyObject?
            try await both({ _ in Answer(parts: ["a", "b"], pause: 0.2) }) { server, _, http2 in
                var session: URLSession? = self.session(server)
                old = session
                context = (session?.delegate as? ApproovProtectedSessionDelegate)?.context
                _ = await send(session!, request(server))
                let transport = try XCTUnwrap((context?.independent?.transport as? SessionTransport)?.transport.get())
                pool = try await transport.loop.submit { transport.pools[0] }.get()
                channel = try await transport.channelsForTesting().first
                XCTAssertNotNil(channel)
                let open = await self.open(session!, server, request(server))
                if cancels { session?.invalidateAndCancel() } else { session?.finishTasksAndInvalidate() }
                session = nil
                let outcome = await open.value
                XCTAssertEqual(outcome, cancels ? .failed(.cancelled) : .ok("ab"), "\(http2)")
                await wait("each connection closes") { server.capture.closedConnections.count == server.capture.connections }
                XCTAssertEqual(server.capture.connections, 1)
            }
            await wait("the objects are released") { old == nil && context == nil && pool == nil && channel == nil }
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isDone = false
    func run(_ action: () -> Void) {
        let isFirst = lock.withLock { () -> Bool in defer { isDone = true }; return !isDone }
        if isFirst { action() }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    var count: Int { lock.withLock { number } }
    func add() -> Int { return lock.withLock { number += 1; return number } }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1_000_000_000
    var now: UInt64 {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
}
#endif
