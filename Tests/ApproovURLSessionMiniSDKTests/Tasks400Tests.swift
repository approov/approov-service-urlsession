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
    typealias Failure = URLError
    var subscription: Subscription?
    var values = 0
    var completions = 0
    func receive(subscription: Subscription) { self.subscription = subscription }
    func receive(_ input: Input) -> Subscribers.Demand { values += 1; return .none }
    func receive(completion: Subscribers.Completion<URLError>) { completions += 1 }
}

/// Each way to send a request through a session from makeSession, and the Combine publisher.
final class Tasks400Tests: XCTestCase {
    private var errors: [String] = []
    private let lock = NSLock()
    private let queue = OperationQueue()
    private let body = Data("{\"amount\":42}".utf8)
    private var file: URL!
    private var delegate: TaskDelegate!
    private var session: URLSession!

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
        session = ApproovService.makeSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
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
    private typealias Way = (name: String, send: (URLSession) async throws -> [Result])

    // each way returns every result that the app got for the request
    private func ways() throws -> [Way] {
        let get = try request(), post = try request(method: "POST")
        let body = self.body, file = self.file!, delegate = self.delegate!, queue = self.queue
        func withDelegate(_ make: @escaping (URLSession) -> URLSessionTask) -> (URLSession) async throws -> [Result] {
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
        func withHandler(_ make: @escaping (URLSession, @escaping (Error?) -> Void) -> URLSessionTask) -> (URLSession) async throws -> [Result] {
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
        func withAsync(_ send: @escaping (URLSession) async throws -> Void) -> (URLSession) async throws -> [Result] {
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
            ("data, async", withAsync { _ = try await $0.data(for: get) }),
            ("upload data, async", withAsync { _ = try await $0.upload(for: post, from: body) }),
            ("upload file, async", withAsync { _ = try await $0.upload(for: post, fromFile: file) }),
            ("download, async", withAsync {
                let (location, _) = try await $0.download(for: get)
                try FileManager.default.removeItem(at: location)
            }),
            ("publisher", { session in
                var results: [Result] = []
                var subscription: AnyCancellable?
                let first = DispatchSemaphore(value: 0)
                subscription = session.dataTaskPublisher(for: get).sink(receiveCompletion: {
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
            guard let error = results.first?.error as? URLError, error.code == .unknown,
                  error.userInfo["status"] as? String == "SUCCESS" else {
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
            do { _ = try await session.data(for: request()) } catch { sent = error }
            XCTAssertNotNil(signed, name)
            // URLSession adds the URL and the task to the error of a task
            let errors = [signed as? URLError, sent as? URLError]
            XCTAssertEqual(errors.map { $0?.code }, [.unknown, .unknown], name)
            XCTAssertEqual(errors.map { $0?.userInfo["status"] as? String }, ["SUCCESS", "SUCCESS"], name)
            XCTAssertEqual(signed?.localizedDescription, sent?.localizedDescription, name)
        }
    }

    // MARK: cancellation of the Swift task

    private typealias AsyncMethod = (name: String, send: @Sendable (URLSession) async throws -> Void)

    private func asyncMethods() throws -> [AsyncMethod] {
        let get = try request(), post = try request(method: "POST"), body = self.body, file = self.file!
        let url = try XCTUnwrap(get.url)
        return [
            ("data for", { _ = try await $0.data(for: get) }),
            ("data from", { _ = try await $0.data(from: url) }),
            ("upload file", { _ = try await $0.upload(for: post, fromFile: file) }),
            ("upload data", { _ = try await $0.upload(for: post, from: body) }),
            ("download for", { _ = try await $0.download(for: get) }),
            ("download from", { _ = try await $0.download(from: url) }),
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
        let session = ApproovService.makeSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        configuration.httpAdditionalHeaders = ["X-First": "1", "X-Bind": "late"]
        _ = try await session.data(for: request())
        XCTAssertFalse(MockSDKAttesterProxyController.callLog().contains("setDataHashInToken:late"))
        XCTAssertNil(RedirectServer.received.first?.request.value(forHTTPHeaderField: "X-Bind"))
    }

    // MARK: the publisher

    func testThePublisherProcessesTheRequestOnlyWhenDataIsAskedFor() throws {
        let subscriber = PausedSubscriber()
        session.dataTaskPublisher(for: try request()).subscribe(subscriber)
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
        let subscription = session.dataTaskPublisher(for: try request())
            .sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in })
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        released.signal()
        wait(for: [done], timeout: 10)
        subscription.cancel()
    }

    func testACancelledSubscriptionSendsNothing() throws {
        let early = PausedSubscriber()
        session.dataTaskPublisher(for: try request()).subscribe(early)
        early.subscription?.cancel()
        early.subscription?.request(.unlimited)
        usleep(100_000)
        XCTAssertEqual(fetches, 0)

        let entered = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
        ApproovService.setRequestDecider { _ in entered.signal(); released.wait(); return .proceed }
        let late = PausedSubscriber()
        session.dataTaskPublisher(for: try request()).subscribe(late)
        late.subscription?.request(.unlimited)
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        late.subscription?.cancel()
        released.signal()
        usleep(200_000)
        XCTAssertEqual(RedirectServer.received.count, 0)
        XCTAssertEqual([early.values, early.completions, late.values, late.completions], [0, 0, 0, 0])
    }

    func testEachSubscriptionIsANewRequest() throws {
        let publisher = session.dataTaskPublisher(for: try request())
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
