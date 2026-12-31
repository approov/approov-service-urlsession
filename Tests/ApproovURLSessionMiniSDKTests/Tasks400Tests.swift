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

import XCTest
import Combine
import Foundation
import ObjectiveC
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

// records what the app gets for each task, and tells when a task completes
private final class TaskDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    let queue: OperationQueue
    var completions: [(error: Error?, onQueue: Bool)] = []
    var onComplete: (() -> Void)?

    init(queue: OperationQueue) { self.queue = queue }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completions.append((error, OperationQueue.current === queue))
        onComplete?()
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

// a subscriber that asks for data only when the test tells it to
private final class PausedSubscriber: Subscriber {
    typealias Input = URLSession.DataTaskPublisher.Output
    typealias Failure = Error
    var subscription: Subscription?
    var values = 0
    var completions = 0
    func receive(subscription: Subscription) { self.subscription = subscription }
    func receive(_ input: Input) -> Subscribers.Demand { values += 1; return .none }
    func receive(completion: Subscribers.Completion<Error>) { completions += 1 }
}

/// Each way to send a request through ApproovURLSession, the check that the task has the protected request,
/// and the Combine publisher.
final class Tasks400Tests: XCTestCase {
    private var errors: [String] = []
    private let lock = NSLock()
    private let queue = OperationQueue()
    private let body = Data("{\"amount\":42}".utf8)
    private var file: URL!
    private var delegate: TaskDelegate!
    private var session: ApproovURLSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        RedirectServer.locations = []
        RedirectServer.received = []
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        MockSDKAttesterProxyController.loadScenarioJSON(
            "{\"activeCase\": \"t\", \"cases\": {\"t\": {\"protectedDomains\": [\"api.redirect.test\"]}}}")
        ApproovService.logSink = { [weak self] level, line in
            guard let self, level == .error else { return }
            self.lock.lock(); self.errors.append(line); self.lock.unlock()
        }
        try ApproovService.initialize(config: testAccountID, comment: nil)
        MockSDKAttesterProxyController.clearCallLog()
        file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try body.write(to: file)
        queue.maxConcurrentOperationCount = 1
        delegate = TaskDelegate(queue: queue)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectServer.self] + (configuration.protocolClasses ?? [])
        session = ApproovURLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: file)
        ApproovService.logSink = nil
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: helpers

    private func request(_ url: String = RedirectServer.api + "/a", method: String = "GET") throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
        request.httpMethod = method
        request.setValue("1", forHTTPHeaderField: "X-App")
        return request
    }

    private var fetches: Int {
        return MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchApproovTokenAndWait:") }.count
    }

    private typealias Result = (error: Error?, onQueue: Bool)
    private typealias Way = (name: String, send: (ApproovURLSession) async throws -> [Result])

    // each way returns every result that the app got for the request
    private func ways() throws -> [Way] {
        let get = try request(), post = try request(method: "POST")
        let body = self.body, file = self.file!, delegate = self.delegate!, queue = self.queue
        func withDelegate(_ make: @escaping (ApproovURLSession) -> URLSessionTask) -> (ApproovURLSession) async throws -> [Result] {
            return { session in
                delegate.completions = []
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    delegate.onComplete = { delegate.onComplete = nil; done.resume() }
                    make(session).resume()
                }
                // time for a second result, which must not come
                try await Task.sleep(nanoseconds: 50_000_000)
                return delegate.completions
            }
        }
        func withHandler(_ make: @escaping (ApproovURLSession, @escaping (Error?) -> Void) -> URLSessionTask) -> (ApproovURLSession) async throws -> [Result] {
            return { session in
                var results: [Result] = []
                let first = DispatchSemaphore(value: 0)
                make(session) { results.append(($0, OperationQueue.current === queue)); first.signal() }.resume()
                await withCheckedContinuation { done in
                    DispatchQueue.global().async { XCTAssertEqual(first.wait(timeout: .now() + 10), .success); done.resume() }
                }
                try await Task.sleep(nanoseconds: 50_000_000)
                return results
            }
        }
        func withAsync(_ send: @escaping (ApproovURLSession) async throws -> Void) -> (ApproovURLSession) async throws -> [Result] {
            return { session in
                do { try await send(session); return [(nil, true)] } catch { return [(error, true)] }
            }
        }
        return [
            ("data, delegate", withDelegate { $0.dataTask(with: get) }),
            ("upload data, delegate", withDelegate { $0.uploadTask(with: post, from: body) }),
            ("upload file, delegate", withDelegate { $0.uploadTask(with: post, fromFile: file) }),
            ("download, delegate", withDelegate { $0.downloadTask(with: get) }),
            ("data, handler", withHandler { session, done in session.dataTask(with: get) { _, _, error in done(error) } }),
            ("upload data, handler", withHandler { session, done in session.uploadTask(with: post, from: body) { _, _, error in done(error) } }),
            ("upload file, handler", withHandler { session, done in session.uploadTask(with: post, fromFile: file) { _, _, error in done(error) } }),
            ("download, handler", withHandler { session, done in session.downloadTask(with: get) { _, _, error in done(error) } }),
            ("data, async", withAsync { _ = try await $0.dataWithApproov(for: get) }),
            ("upload data, async", withAsync { _ = try await $0.uploadWithApproov(for: post, from: body) }),
            ("upload file, async", withAsync { _ = try await $0.uploadWithApproov(for: post, fromFile: file) }),
            ("download, async", withAsync {
                let (location, _) = try await $0.downloadWithApproov(for: get)
                try FileManager.default.removeItem(at: location)
            }),
            ("publisher", { session in
                var results: [Result] = []
                var subscription: AnyCancellable?
                let first = DispatchSemaphore(value: 0)
                subscription = session.dataTaskPublisherWithApproov(for: get).sink(receiveCompletion: {
                    if case let .failure(error) = $0 { results.append((error, OperationQueue.current === queue)) }
                    first.signal()
                }, receiveValue: { _ in results.append((nil, OperationQueue.current === queue)) })
                await withCheckedContinuation { done in
                    DispatchQueue.global().async { XCTAssertEqual(first.wait(timeout: .now() + 10), .success); done.resume() }
                }
                try await Task.sleep(nanoseconds: 50_000_000)
                subscription?.cancel()
                return results
            }),
        ]
    }

    // MARK: each way to send

    func testEachWaySendsTheTokenAndValidSignatures() async throws {
        for way in try ways() {
            RedirectServer.received = []
            let results = try await way.send(session)
            XCTAssertEqual(results.count, 1, way.name)
            XCTAssertNil(results.first?.error, way.name)
            XCTAssertTrue(results.first?.onQueue ?? false, way.name)
            XCTAssertEqual(RedirectServer.received.count, 1, way.name)
            let received = try XCTUnwrap(RedirectServer.received.first, way.name)
            XCTAssertEqual(received.body, way.name.hasPrefix("upload") ? body : Data(), way.name)
            XCTAssertTrue(try verifiedComponents(received.request).contains("approov-token"), way.name)
        }
        XCTAssertEqual(errors, [])
    }

    func testEachWayGivesTheErrorOnceAndSendsNothing() async throws {
        ApproovService.setRequestDecider { _ in .fail }
        for way in try ways() {
            let results = try await way.send(session)
            XCTAssertEqual(results.count, 1, "\(way.name): \(results)")
            guard case .fetchStatusError(_, .success)? = results.first?.error as? ApproovError else {
                XCTFail("\(way.name): \(results)")
                continue
            }
            XCTAssertTrue(results[0].onQueue, way.name)
        }
        XCTAssertEqual(RedirectServer.received.count, 0)
    }

    func testSignRequestThrowsTheErrorThatTheTaskFailsWith() async throws {
        let cases: [(String, () -> Void)] = [
            ("decision", { ApproovService.setRequestDecider { _ in .fail } }),
            ("token", {
                ApproovService.setRequestDecider(nil)
                MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
                    "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"SUCCESS\", \"token\": \"a\\nb\"}}")
            }),
        ]
        for (name, prepare) in cases {
            var signed: Error?, sent: Error?
            prepare()
            do { _ = try ApproovService.signRequest(request()) } catch { signed = error }
            prepare()
            do { _ = try await session.dataWithApproov(for: request()) } catch { sent = error }
            XCTAssertNotNil(signed, name)
            XCTAssertEqual(signed.map { "\($0)" }, sent.map { "\($0)" }, name)
        }
    }

    // MARK: cancellation of the Swift task

    private typealias AsyncMethod = (name: String, send: @Sendable (ApproovURLSession) async throws -> Void)

    private func asyncMethods() throws -> [AsyncMethod] {
        let get = try request(), post = try request(method: "POST"), body = self.body, file = self.file!
        let url = try XCTUnwrap(get.url)
        return [
            ("data for", { _ = try await $0.dataWithApproov(for: get) }),
            ("data from", { _ = try await $0.dataWithApproov(from: url) }),
            ("upload file", { _ = try await $0.uploadWithApproov(for: post, fromFile: file) }),
            ("upload data", { _ = try await $0.uploadWithApproov(for: post, from: body) }),
            ("download for", { _ = try await $0.downloadWithApproov(for: get) }),
            ("download from", { _ = try await $0.downloadWithApproov(from: url) }),
        ]
    }

    private func checkCancelled(_ result: Swift.Result<Void, Error>, _ name: String) {
        guard case let .failure(error) = result else { return XCTFail("\(name): not cancelled") }
        XCTAssertEqual((error as? URLError)?.code, .cancelled, "\(name): \(error)")
        XCTAssertEqual(RedirectServer.received.count, 0, name)
    }

    func testCancellingTheSwiftTaskCancelsTheRequest() async throws {
        let session = self.session!
        for method in try asyncMethods() {
            RedirectServer.received = []
            let entered = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
            ApproovService.setRequestDecider { _ in entered.signal(); released.wait(); return .proceed }
            let task = Task { try await method.send(session) }
            await withCheckedContinuation { done in
                DispatchQueue.global().async { XCTAssertEqual(entered.wait(timeout: .now() + 10), .success); done.resume() }
            }
            task.cancel()
            released.signal()
            checkCancelled(await task.result, method.name)
        }
    }

    func testASwiftTaskThatIsAlreadyCancelledSendsAndFetchesNothing() async throws {
        let session = self.session!
        for method in try asyncMethods() {
            RedirectServer.received = []
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await method.send(session)
            }
            checkCancelled(await task.result, method.name)
        }
        XCTAssertEqual(fetches, 0)
    }

    // MARK: the configuration of the session

    func testALaterChangeOfTheConfigurationHasNoEffectOnTheSession() async throws {
        ApproovService.setBindingHeader(header: "X-Bind")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectServer.self] + (configuration.protocolClasses ?? [])
        configuration.httpAdditionalHeaders = ["X-First": "1"]
        let session = ApproovURLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        configuration.httpAdditionalHeaders = ["X-First": "1", "X-Bind": "late"]
        _ = try await session.dataWithApproov(for: request())
        XCTAssertFalse(MockSDKAttesterProxyController.callLog().contains("setDataHashInToken:late"))
        XCTAssertNil(RedirectServer.received.first?.request.value(forHTTPHeaderField: "X-Bind"))
    }

    // MARK: the request of the task

    private typealias Update = @convention(c) (AnyObject, Selector, AnyObject) -> Void

    // replaces a method of the class of a data task while the body runs, with a block made from the original
    private func replacing(_ selector: Selector, with block: (IMP) -> Any, _ body: () async throws -> Void) async throws {
        let probe = session.pinnedURLSession.dataTask(with: try request())
        defer { probe.cancel() }
        let method = try XCTUnwrap(class_getInstanceMethod(object_getClass(probe), selector))
        let original = method_getImplementation(method)
        method_setImplementation(method, imp_implementationWithBlock(block(original)))
        defer { method_setImplementation(method, original) }
        try await body()
    }

    // sends two requests, which must arrive as the app wrote them, and each log one error
    private func checkSentAsWritten(_ name: String) async throws {
        errors = []
        RedirectServer.received = []
        for _ in 0..<2 { _ = try await session.dataWithApproov(for: request()) }
        XCTAssertEqual(RedirectServer.received.count, 2, name)
        for received in RedirectServer.received {
            XCTAssertEqual(received.request.value(forHTTPHeaderField: "X-App"), "1", name)
            for header in ["Approov-Token", "Approov-Status", "Approov-TraceID", "Signature", "Signature-Input"] {
                XCTAssertNil(received.request.value(forHTTPHeaderField: header), "\(name): \(header)")
            }
        }
        XCTAssertEqual(errors.count, 2, "\(name): \(errors)")
        XCTAssertTrue(errors.allSatisfy { $0.contains("api.redirect.test") && !$0.contains("/a") }, "\(name): \(errors)")
    }

    func testARequestThatCannotBeUpdatedGoesOutAsTheAppWroteIt() async throws {
        let update = NSSelectorFromString("updateCurrentRequest:")
        // URLSession calls the method too, so only a call with a protected request does nothing
        let ignore = { (original: IMP) -> Any in
            let block: @convention(block) (AnyObject, AnyObject) -> Void = { task, request in
                if (request as? URLRequest)?.value(forHTTPHeaderField: "Approov-Token") == nil {
                    unsafeBitCast(original, to: Update.self)(task, update, request)
                }
            }
            return block
        }
        try await replacing(update, with: ignore) { try await self.checkSentAsWritten("no effect") }

        let missing: @convention(block) (AnyObject, Selector) -> Bool = { object, selector in
            return selector != update && class_respondsToSelector(object_getClass(object), selector)
        }
        try await replacing(#selector(NSObject.responds(to:)), with: { _ in missing }) { try await self.checkSentAsWritten("missing") }

        errors = []
        _ = try await session.dataWithApproov(for: request())
        XCTAssertEqual(errors, [])
        XCTAssertNotNil(RedirectServer.received.last?.request.value(forHTTPHeaderField: "Approov-Token"))
    }

    func testARequestWithNothingToChangeIsNotUpdated() async throws {
        let update = NSSelectorFromString("updateCurrentRequest:")
        let countLock = NSLock()
        var calls = 0
        let count = { (original: IMP) -> Any in
            let block: @convention(block) (AnyObject, AnyObject) -> Void = { task, request in
                // URLSession calls the method too, so this counts the calls from the function "update" of the package
                if Thread.callStackSymbols.contains(where: { $0.contains("$s24ApproovURLSessionPackage") && $0.contains("6update") }) {
                    countLock.lock(); calls += 1; countLock.unlock()
                }
                unsafeBitCast(original, to: Update.self)(task, update, request)
            }
            return block
        }
        try await replacing(update, with: count) {
            _ = try await self.session.dataWithApproov(for: self.request(RedirectServer.other + "/a"))
            XCTAssertEqual(calls, 0)
            XCTAssertEqual(RedirectServer.received.count, 1)
            // the count works
            _ = try await self.session.dataWithApproov(for: self.request())
            XCTAssertEqual(calls, 1)
        }
        XCTAssertEqual(fetches, 2)
        XCTAssertEqual(errors, [])
    }

    // MARK: the publisher

    func testThePublisherProcessesTheRequestOnlyWhenDataIsAskedFor() throws {
        let subscriber = PausedSubscriber()
        session.dataTaskPublisherWithApproov(for: try request()).subscribe(subscriber)
        usleep(100_000)
        XCTAssertNotNil(subscriber.subscription)
        XCTAssertEqual(fetches, 0)
        subscriber.subscription?.request(.max(1))
        let limit = Date() + 10
        while subscriber.completions == 0 && Date() < limit { usleep(5000) }
        // more demand does not send the request again
        subscriber.subscription?.request(.unlimited)
        usleep(100_000)
        XCTAssertEqual([fetches, RedirectServer.received.count, subscriber.values, subscriber.completions], [1, 1, 1, 1])
    }

    func testThePublisherDoesNotProcessOnTheThreadOfTheCaller() throws {
        let entered = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
        ApproovService.setRequestDecider { _ in entered.signal(); released.wait(); return .proceed }
        let done = expectation(description: "publisher")
        // returns although the processing waits
        let subscription = session.dataTaskPublisherWithApproov(for: try request())
            .sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in })
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        released.signal()
        wait(for: [done], timeout: 10)
        subscription.cancel()
    }

    func testACancelledSubscriptionSendsNothing() throws {
        let early = PausedSubscriber()
        session.dataTaskPublisherWithApproov(for: try request()).subscribe(early)
        early.subscription?.cancel()
        early.subscription?.request(.unlimited)
        usleep(100_000)
        XCTAssertEqual(fetches, 0)

        let entered = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
        ApproovService.setRequestDecider { _ in entered.signal(); released.wait(); return .proceed }
        let late = PausedSubscriber()
        session.dataTaskPublisherWithApproov(for: try request()).subscribe(late)
        late.subscription?.request(.unlimited)
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        late.subscription?.cancel()
        released.signal()
        usleep(200_000)
        XCTAssertEqual(RedirectServer.received.count, 0)
        XCTAssertEqual([early.values, early.completions, late.values, late.completions], [0, 0, 0, 0])
    }

    func testEachSubscriptionIsANewRequest() throws {
        let publisher = session.dataTaskPublisherWithApproov(for: try request())
        for _ in 0..<2 {
            let done = expectation(description: "publisher")
            let subscription = publisher.sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in })
            wait(for: [done], timeout: 10)
            subscription.cancel()
        }
        let tokens = RedirectServer.received.map { $0.request.value(forHTTPHeaderField: "Approov-Token") }
        XCTAssertEqual(tokens.count, 2)
        XCTAssertNotEqual(tokens.first, tokens.last)
    }
}
