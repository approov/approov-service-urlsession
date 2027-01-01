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

#if !os(watchOS)
import XCTest
import Foundation
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

private let forSession = #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))
private let forTask = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))
private let both = [forSession, forTask]

private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

// has only the given methods for a challenge, and tells which one is called
private final class ChallengeDelegate: NSObject, URLSessionTaskDelegate {
    private let present: [Selector]
    private let onCall: (String) -> Void
    init(_ present: [Selector], _ onCall: @escaping (String) -> Void) { self.present = present; self.onCall = onCall }

    override func responds(to selector: Selector!) -> Bool {
        return both.contains(selector) ? present.contains(selector) : super.responds(to: selector)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        onCall("session")
        completionHandler(.performDefaultHandling, nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        onCall("task")
        completionHandler(.performDefaultHandling, nil)
    }
}

/// What a session from makeSession does that a plain session does not.
final class MadeSession400Tests: SessionTestCase {
    // MARK: the session

    func testASessionMadeBeforeInitializeProtectsLaterRequests() async throws {
        let session = ApproovService.makeSession(configuration: serverConfiguration())
        defer { session.invalidateAndCancel() }
        _ = try await session.data(for: request())
        try initialize()
        _ = try await session.data(for: request())
        XCTAssertEqual(RedirectServer.received.map { $0.request.value(forHTTPHeaderField: "Approov-Token") != nil }, [false, true])
    }

    func testAConfigurationOfAMadeSessionMakesAnotherSession() async throws {
        try initialize()
        let first = ApproovService.makeSession(configuration: serverConfiguration())
        let second = ApproovService.makeSession(configuration: first.configuration)
        defer { second.invalidateAndCancel() }
        first.invalidateAndCancel()
        _ = try await second.data(for: request())
        XCTAssertEqual(RedirectServer.received.count, 1)
        _ = try verifiedComponents(try XCTUnwrap(RedirectServer.received.first).request)
        let own = second.configuration.protocolClasses?.filter { ApproovProtocolClasses.contains($0) }
        XCTAssertEqual(own?.count, 1)
    }

    func testEachHTTPMethodGetsATokenAndValidSignatures() async throws {
        try initialize()
        let session = ApproovService.makeSession(configuration: serverConfiguration())
        defer { session.invalidateAndCancel() }
        for method in ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"] {
            RedirectServer.received = []
            var sent = try request(method: method)
            let hasBody = ["POST", "PUT", "PATCH"].contains(method)
            if hasBody { sent.httpBody = Data("{}".utf8) }
            _ = try await session.data(for: sent)
            let received = try XCTUnwrap(RedirectServer.received.first, method)
            XCTAssertEqual(received.request.httpMethod, method)
            let components = try verifiedComponents(received.request)
            XCTAssertTrue(components.contains("approov-token"), method)
            XCTAssertEqual(components.contains("content-digest"), hasBody, method)
        }
    }

    // the delegate of a task sees the target as the app would write it, and the package protects its choice
    func testATaskDelegateDecidesARedirect() throws {
        try initialize()
        for isFollowed in [true, false] {
            RedirectServer.received = []
            RedirectServer.locations = [(302, RedirectServer.api + "/b")]
            let sessionDelegate = EventDelegate(), own = EventDelegate()
            own.follows = isFollowed
            let session = ApproovService.makeSession(configuration: serverConfiguration(), delegate: sessionDelegate)
            defer { session.invalidateAndCancel() }
            let done = expectation(description: "request")
            var status = 0
            let task = session.dataTask(with: try request()) { _, response, _ in
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                done.fulfill()
            }
            task.delegate = own
            task.resume()
            wait(for: [done], timeout: 10)
            XCTAssertEqual(status, isFollowed ? 200 : 302)
            XCTAssertEqual(own.redirects.count, 1)
            XCTAssertNil(own.redirects.first?.value(forHTTPHeaderField: "Approov-Token"))
            XCTAssertEqual(sessionDelegate.redirects.count, 0)
            XCTAssertEqual(RedirectServer.received.count, isFollowed ? 2 : 1)
            for received in RedirectServer.received { _ = try verifiedComponents(received.request) }
        }
    }

    func testTheTaskShowsTheRequestOfTheApp() async throws {
        try initialize()
        let session = ApproovService.makeSession(configuration: serverConfiguration())
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        let task = session.dataTask(with: try request()) { _, _, _ in done.fulfill() }
        task.resume()
        await fulfillment(of: [done], timeout: 10)
        XCTAssertNil(task.currentRequest?.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNil(task.currentRequest?.value(forHTTPHeaderField: "Signature"))
    }

    func testInvalidationReportsOnceAndTheClassesAreUsedAgain() throws {
        try initialize()
        func makeAndInvalidate(cancels: Bool) throws {
            let delegate = EventDelegate()
            let invalid = expectation(description: "invalid")
            delegate.onInvalid = { invalid.fulfill() }
            let session = ApproovService.makeSession(configuration: serverConfiguration(), delegate: delegate)
            session.dataTask(with: try request()).resume()
            cancels ? session.invalidateAndCancel() : session.finishTasksAndInvalidate()
            wait(for: [invalid], timeout: 10)
            usleep(5_000)
            XCTAssertEqual(delegate.invalidations, 1)
        }
        try makeAndInvalidate(cancels: true)
        let count = ApproovProtocolClasses.countForTesting
        for index in 0..<20 { try makeAndInvalidate(cancels: index % 2 == 0) }
        XCTAssertEqual(ApproovProtocolClasses.countForTesting, count)
    }

    func testTheDelegateOfTheAppIsReleasedAfterInvalidation() throws {
        weak var released: EventDelegate?
        weak var context: ApproovSessionContext?
        try autoreleasepool {
            let delegate = EventDelegate()
            released = delegate
            let invalid = expectation(description: "invalid")
            delegate.onInvalid = { invalid.fulfill() }
            let session = ApproovService.makeSession(configuration: serverConfiguration(), delegate: delegate)
            context = (session.delegate as? ApproovProtectedSessionDelegate)?.context
            XCTAssertNotNil(context)
            let done = expectation(description: "request")
            session.dataTask(with: try request()) { _, _, _ in done.fulfill() }.resume()
            wait(for: [done], timeout: 10)
            session.finishTasksAndInvalidate()
            wait(for: [invalid], timeout: 10)
        }
        let limit = Date() + 5
        while (released != nil || context != nil) && Date() < limit { usleep(10_000) }
        XCTAssertNil(released)
        XCTAssertNil(context)
    }

    // MARK: time and memory

    func testTheTimeOfTheTokenFetchIsNotPartOfTheTimeout() async throws {
        try initialize()
        ApproovService.setRequestDecider { _ in Thread.sleep(forTimeInterval: 2); return .proceed }
        let session = ApproovService.makeSession(configuration: serverConfiguration())
        defer { session.invalidateAndCancel() }
        var slow = try request()
        slow.timeoutInterval = 1
        let (_, response) = try await session.data(for: slow)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    // the memory of this process that counts for its limit
    private func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    // 100 MB at about 10 MB in a second: a file from a server of that speed, and a delegate that reads at that speed
    // from a server that is faster
    func testALargeDownloadUsesLittleMemory() throws {
        try downloadLargeBody(isDownload: true)
    }

    func testALargeBodyForASlowReaderUsesLittleMemory() throws {
        try downloadLargeBody(isDownload: false)
    }

    private func downloadLargeBody(isDownload: Bool) throws {
        try initialize()
        let size = 100_000_000, block = 1_000_000
        let body = Data(count: block)
        let server = try LocalServer { _ in
            LocalServer.Response(body: body, part: 100_000, pause: isDownload ? 0.01 : 0.004, repeats: size / block)
        }
        defer { server.stop() }
        let delegate = EventDelegate()
        delegate.isSlow = !isDownload
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovService.makeSession(configuration: .ephemeral, delegate: delegate, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "done")
        var failure: Error?
        let before = footprint()
        var peak = before
        let task: URLSessionTask
        if isDownload {
            task = session.downloadTask(with: try request(server.url + "/file")) { location, _, error in
                failure = error
                let attributes = location.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
                XCTAssertEqual(attributes?[.size] as? Int, size)
                done.fulfill()
            }
        } else {
            task = session.dataTask(with: try request(server.url + "/data"))
            delegate.onComplete = { failure = $1; done.fulfill() }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { peak = max(peak, self.footprint()) }
        timer.resume()
        task.resume()
        wait(for: [done], timeout: 40)
        timer.cancel()
        XCTAssertNil(failure)
        if !isDownload { XCTAssertEqual(delegate.bytes, size) }
        // a plain session uses up to 35 MB for the slow reader
        XCTAssertLessThan(peak - before, isDownload ? 20_000_000 : 120_000_000)
    }

    // MARK: refused connections

    func testEachOfTwelveTasksReportsItsRefusedConnection() async throws {
        let base = try pinnedBase()
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let errors = await withTaskGroup(of: Error?.self) { group -> [Error?] in
            for index in 0..<12 {
                group.addTask {
                    do { _ = try await session.data(from: base.appendingPathComponent("\(index)")); return nil } catch { return error }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(errors.map { ($0 as? URLError)?.code }, Array(repeating: .serverCertificateUntrusted, count: 12))
        let message = errors.first??.localizedDescription ?? ""
        XCTAssertTrue(message.contains(base.host ?? "-"), message)
        // the error has the task of the app only
        let related = (errors.first as? URLError)?.userInfo["_NSURLErrorRelatedURLSessionTaskErrorKey"] as? [URLSessionTask]
        XCTAssertLessThanOrEqual(related?.count ?? 0, 1)
    }

    func testARefusedConnectionDoesNotChangeTheErrorOfACancelledTask() async throws {
        let base = try pinnedBase()
        let server = try LocalServer { _ in LocalServer.Response(delay: 5) }
        defer { server.stop() }
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "cancelled")
        var code: URLError.Code?
        let waiting = session.dataTask(with: try request(server.url + "/slow")) { _, _, error in
            code = (error as? URLError)?.code
            done.fulfill()
        }
        waiting.resume()
        do { _ = try await session.data(from: base); XCTFail("accepted") } catch {
            XCTAssertEqual((error as? URLError)?.code, .serverCertificateUntrusted)
        }
        waiting.cancel()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(code, .cancelled)
    }

    // the delegate of a task never decides about server trust
    func testATaskDelegateIsNotAskedAboutServerTrust() async throws {
        let base = try pinnedBase()
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let own = DecidingDelegate(DecidingDelegate.trust)
        do { _ = try await session.data(from: base, delegate: own); XCTFail("accepted") } catch {
            XCTAssertEqual((error as? URLError)?.code, .serverCertificateUntrusted)
        }
        XCTAssertFalse(own.isAsked)
    }

    // MARK: who decides about a challenge

    func testTheDelegateThatGetsEachChallenge() throws {
        let trust = NSURLAuthenticationMethodServerTrust, certificate = NSURLAuthenticationMethodClientCertificate, basic = NSURLAuthenticationMethodHTTPBasic
        // the methods of the task delegate and of the session delegate, and the one that is called
        let cases: [(String, [Selector], [Selector], String?)] = [
            (trust, both, both, "session: session"), (trust, both, [forTask], "session: task"), (trust, both, [], nil),
            (certificate, both, both, "task: session"), (certificate, [forTask], both, "session: session"),
            (certificate, [forTask], [forTask], "task: task"), (certificate, [], [forTask], "session: task"),
            (basic, both, both, "task: task"), (basic, [forSession], both, "session: task"), (basic, [], [forSession], "session: session"),
        ]
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for (method, ofTask, ofSession, expected) in cases {
            var asked: [String] = []
            let task = session.dataTask(with: try request())
            let taskDelegate = ChallengeDelegate(ofTask) { asked.append("task: " + $0) }
            task.delegate = taskDelegate
            let space = URLProtectionSpace(host: "api.redirect.test", port: 443, protocol: "https", realm: nil, authenticationMethod: method)
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                       failureResponse: nil, error: nil, sender: ChallengeSender())
            var answers = 0
            ApproovChallenges.forward(challenge, of: task, in: session, to: ChallengeDelegate(ofSession) { asked.append("session: " + $0) }) { disposition, _ in
                XCTAssertEqual(disposition, .performDefaultHandling)
                answers += 1
            }
            XCTAssertEqual(asked, expected.map { [$0] } ?? [], "\(method) \(ofTask) \(ofSession)")
            XCTAssertEqual(answers, 1)
            task.cancel()
        }
    }

    // MARK: a background session

    func testABackgroundSessionGetsNoProtocolAndLogsAnError() throws {
        try initialize()
        let session = ApproovService.makeSession(configuration: .background(withIdentifier: "io.approov.test.\(UUID().uuidString)"))
        defer { session.invalidateAndCancel() }
        XCTAssertFalse(session.configuration.protocolClasses?.contains { ApproovProtocolClasses.contains($0) } ?? false)
        XCTAssertTrue(errors.contains { $0.contains("background session") }, "\(errors)")
    }
}
#endif
