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

    private func request(_ server: Loopback, _ path: String = "/", post: String? = nil, timeout: TimeInterval = 20) -> URLRequest {
        var request = server.request(path: path)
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
                // the connection is checked against these pins, but it counts as one from before the change
                once.run { self.changePins([Fixture.pin, Fixture.rootPin]) }
            })
            for _ in 0..<3 { _ = try await transport.send(server.request()) }
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1, 1])
            transport.end()
            try await server.server.close().get()
        }
    }

    func testAWaitingRequestDoesNotUseAConnectionWithOldPins() async throws {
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
        XCTAssertEqual(server.capture.requests.first { $0.head.uri == "/first" }?.connection, 0)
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

    func testARequestThatEndsEarlyDoesNotStopTheOthers() async throws {
        try initialize()
        let large = String(repeating: "a", count: 1_048_577)
        for end in ["cancel", "timeout", "size"] {
            try await both({ request in
                switch request.head.uri {
                case "/early": return end == "size" ? Answer(parts: [large]) : Answer(parts: ["a"], isComplete: false)
                case "/slow": return Answer(parts: ["a", "b", "c", "d"], pause: 0.3)
                default: return Answer()
                }
            }) { server, session, http2 in
                let slow = await open(session, server, request(server, "/slow"))
                let early = await open(session, server, request(server, "/early", timeout: 0.5))
                if end == "cancel" { early.cancel() }
                var outcome = await early.value
                XCTAssertEqual(outcome, .failed(end == "cancel" ? .cancelled : end == "timeout" ? .timedOut : .dataLengthExceedsMaximum), end)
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
                waiting = try await transport.pool.loop.submit { transport.pool.waiting.count }.get()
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
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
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
                    // it is the same request, which was not processed again
                    XCTAssertEqual(Set(sent.map { $0.head.headers["approov-token"] }).count, 1)
                    XCTAssertEqual(Set(sent.map { $0.head.headers["signature"] }).count, 1)
                } else {
                    XCTAssertEqual(outcome, .failed(.networkConnectionLost), "\(http2)")
                    XCTAssertEqual(sent.map { $0.connection }, [0])
                }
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
            let transport = try server.transport(mode: mode, idleTimeout: 0.3)
            for _ in 0..<2 {
                _ = try await transport.send(server.request())
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            XCTAssertEqual(server.capture.closedConnections, [])
            await wait("the idle connection closes", 2) { server.capture.closedConnections == [0] }
            _ = try await transport.send(server.request())
            XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 0, 1])
            transport.end()
            try await server.server.close().get()
        }
    }

    func testTheKeepAliveHeaderMakesTheIdleTimeShorter() async throws {
        try initialize()
        let server = try await Loopback.start(answer: Answer(headers: [("Keep-Alive", "max=5, timeout=1")]))
        let session = self.session(server)
        _ = await send(session, request(server))
        _ = await send(session, request(server))
        XCTAssertEqual(server.capture.connections, 1)
        await wait("the idle connection closes", 3) { server.capture.closedConnections == [0] }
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
        let events: [Any] = [NIOTSNetworkEvents.BetterPathAvailable(), NIOTSNetworkEvents.ViabilityUpdate(isViable: false)]
        for (index, event) in events.enumerated() {
            for http2 in [false, true] {
                let server = try await Loopback.start(answer: Answer(parts: ["a", "b"], pause: 0.2), http2: http2)
                let transport = try server.transport(mode: .negotiate)
                let open = Task { try await transport.send(server.request()) }
                await wait("the server has the request") { server.capture.requests.count == 1 }
                for channel in try await transport.channelsForTesting() {
                    try await channel.eventLoop.submit { channel.pipeline.fireUserInboundEventTriggered(event) }.get()
                }
                _ = try await transport.send(server.request())
                let response = try await open.value
                XCTAssertEqual(String(decoding: response.body, as: UTF8.self), "ab")
                XCTAssertEqual(server.capture.requests.map { $0.connection }, [0, 1], "\(index) \(http2)")
                await wait("the old connection closes") { server.capture.closedConnections == [0] }
                transport.end()
                try await server.server.close().get()
            }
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
                pool = transport.pool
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

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1_000_000_000
    var now: UInt64 {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
}
#endif
