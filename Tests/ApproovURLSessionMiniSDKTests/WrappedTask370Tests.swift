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
import Foundation
@testable import ApproovURLSessionPackage

/// An instance that wraps a URLSessionTask through a proxy does not report the task's state
/// changes; they are reported only on the wrapped task. The package must observe the wrapped task,
/// and must never send a task it cannot observe.
final class WrappedTask370Tests: XCTestCase {
    private let url = URL(string: "https://example.invalid/")!

    /// A genuine task is observed directly.
    func testObservableTaskOfAGenuineTaskIsTheTaskItself() {
        let task = URLSession(configuration: .ephemeral).dataTask(with: url)
        XCTAssertTrue(ApproovSessionTaskObserver.observableTask(for: task) === task)
        task.cancel()
    }

    /// A wrapper that exposes the task it wraps is observed through that task.
    func testObservableTaskUnwrapsAWrapperThatExposesItsTask() {
        let inner = URLSession(configuration: .ephemeral).dataTask(with: url)
        let wrapped = unsafeBitCast(ExposingTaskWrapper(inner), to: URLSessionTask.self)
        XCTAssertTrue(ApproovSessionTaskObserver.observableTask(for: wrapped) === inner)
        XCTAssertEqual(ApproovURLSession.taskID(for: wrapped), ApproovURLSession.taskID(for: inner))
        inner.cancel()
    }

    /// A wrapper that does not expose its task cannot be observed.
    func testObservableTaskIsNilForAWrapperThatHidesItsTask() {
        let wrapped = unsafeBitCast(HidingTaskWrapper(), to: URLSessionTask.self)
        XCTAssertNil(ApproovSessionTaskObserver.observableTask(for: wrapped))
    }

    /// A task that cannot be observed is cancelled after its error is given, so it is never sent without
    /// Approov.
    func testUnobservableTaskIsCancelledAndFailsWithAnError() {
        let hiding = HidingTaskWrapper()
        let wrapped = unsafeBitCast(hiding, to: URLSessionTask.self)
        var received: Error?
        ApproovSessionTaskObserver().observe(task: wrapped, sessionConfig: .ephemeral) {
            XCTAssertFalse(hiding.cancelled)
            received = $0
        }
        XCTAssertTrue(hiding.cancelled, "an unobservable task must be cancelled")
        guard case .permanentError(let message)? = received as? ApproovError else {
            return XCTFail("expected ApproovError.permanentError, got \(String(describing: received))")
        }
        XCTAssertTrue(message.contains("HidingTaskWrapper"))
    }

    /// The app gets the error once, on the delegate queue: in the completion handler, or else in the delegate.
    func testTheAppGetsTheErrorOfAnUnobservableTaskOnceOnTheDelegateQueue() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let recorder = CompletionRecorder(queue: queue)
        let session = ApproovURLSession(configuration: .ephemeral, delegate: recorder, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let underlying = session.pinnedURLSession
        for hasHandler in [false, true] {
            recorder.results = []
            let gate = ApproovTaskCompletionGate<Data> { _, _, error in recorder.add(error, nil) }
            let inner = hasHandler
                ? underlying.dataTask(with: url) { gate.complete(value: $0, response: $1, error: $2) }
                : underlying.dataTask(with: url)
            let wrapper = ForwardingTaskWrapper(inner)
            let wrapped = unsafeBitCast(wrapper, to: URLSessionTask.self)
            // nothing arrives before the queue runs, so nothing arrives on the thread of the caller
            queue.isSuspended = true
            session.observe(wrapped, in: underlying, completionHandler: hasHandler ? gate : nil)
            XCTAssertEqual(recorder.results.count, 0)
            queue.isSuspended = false
            // time for a second result, which must not come
            usleep(300_000)
            queue.waitUntilAllOperationsAreFinished()
            XCTAssertEqual(recorder.results.count, 1, "handler: \(hasHandler)")
            guard let result = recorder.results.first, case .permanentError? = result.error as? ApproovError else {
                XCTFail("handler: \(hasHandler), \(recorder.results)")
                continue
            }
            XCTAssertTrue(result.onQueue)
            XCTAssertTrue(hasHandler || result.task === wrapped)
            XCTAssertEqual(inner.state, .completed)
        }
    }
}

private final class CompletionRecorder: NSObject, URLSessionTaskDelegate {
    let queue: OperationQueue
    var results: [(error: Error?, task: URLSessionTask?, onQueue: Bool)] = []
    init(queue: OperationQueue) { self.queue = queue }
    func add(_ error: Error?, _ task: URLSessionTask?) { results.append((error, task, OperationQueue.current === queue)) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { add(error, task) }
}

/// Stands in for a proxy that hides the task it wraps, and passes each call on to it.
private final class ForwardingTaskWrapper: NSObject {
    private let inner: URLSessionTask
    init(_ inner: URLSessionTask) { self.inner = inner }
    override func forwardingTarget(for aSelector: Selector!) -> Any? { return inner }
}

/// Stands in for a proxy that exposes the task it wraps.
private final class ExposingTaskWrapper: NSObject {
    private let inner: URLSessionTask
    init(_ inner: URLSessionTask) { self.inner = inner }
    @objc func wrappedTask() -> URLSessionTask { inner }
}

/// Stands in for a proxy that hides the task it wraps.
private final class HidingTaskWrapper: NSObject {
    private(set) var cancelled = false
    @objc func cancel() { cancelled = true }
}
