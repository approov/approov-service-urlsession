// MIT License
//
// Copyright (c) 2016-present, Critical Blue Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
// FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
// WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import Foundation
import ObjectiveC
import os.log

/// Type-erased access to a completion gate, used when Approov rejects a request
/// before URLSession can produce a response.
protocol ApproovTaskCompletionHandling: AnyObject {
    /// Completes the handler now with an error, for a task URLSession may never complete.
    func complete(with error: Error)
    /// Sets the error the handler gets when URLSession completes the task, in place of URLSession's own
    /// result, such as the cancellation that stops it. The handler then runs on the session's delegate
    /// queue, as it does for any other result.
    func fail(with error: Error)
}

/// Ensures that a URLSession completion handler is invoked at most once. A request the
/// layer rejects is failed with its error and its underlying task is cancelled; URLSession's
/// cancellation callback then delivers that error in place of the cancellation.
final class ApproovTaskCompletionGate<Value>: ApproovTaskCompletionHandling, @unchecked Sendable {
    typealias Handler = (Value?, URLResponse?, Error?) -> Void

    private let lock = NSLock()
    private var handler: Handler?
    private var failure: Error?

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func complete(value: Value?, response: URLResponse?, error: Error?) {
        lock.lock()
        let handler = self.handler
        self.handler = nil
        let failure = self.failure
        lock.unlock()
        if let failure {
            handler?(nil, nil, failure)
        } else {
            handler?(value, response, PinningURLSessionDelegate.pinningError(replacing: error))
        }
    }

    func complete(with error: Error) {
        complete(value: nil, response: nil, error: error)
    }

    func fail(with error: Error) {
        lock.lock()
        failure = error
        lock.unlock()
    }
}

// ApproovSessionTaskObserver manages the observation of tasks created that need Approov protection. New tasks are initially
// created in a suspended state. When the resume method is called to initiate the network operation this is detected by using the
// Key-Value-Observer mechanism. This provides an opportunity to immediately suspend the task again, while the request is updated with
// Approov protection in an asynchronous thread. The actual networking task can then be resumed with the Approov protection. This
// mechanism avoids any networking operations being executed in the context of the original calling thread, since this might
// legitimately be from the main UI thread.
public class ApproovSessionTaskObserver: NSObject {
    /// Everything needed to process one task. Held by the task itself as an associated
    /// object, so its lifetime is exactly the task's: it cannot outlive the task, and a
    /// later task allocated at the same address cannot inherit it.
    private final class TaskRegistration {
        let sessionConfig: URLSessionConfiguration
        let completionHandler: ApproovTaskCompletionHandling?
        /// When true the task is watched only to reject a delegate that would decide server trust.
        /// No Approov token is fetched and the request is not mutated. Used for task types the
        /// request pipeline cannot process, currently WebSockets, whose wss:// URL is rejected by
        /// the token fetch as a bad url.
        let guardOnly: Bool
        /// Owning the observation token means observation stops when this registration is
        /// released, with no manual addObserver/removeObserver pairing to get wrong.
        var observation: NSKeyValueObservation?
        /// Set, under registrationsLock, when the layer starts on the task's request and when it has
        /// finished with it. A resume between the two is held until the request is ready.
        var processing = false
        var done = false
        /// Set, under registrationsLock, before the layer cancels the task for a failure, so that a resume
        /// held meanwhile never starts it.
        var failed = false

        init(sessionConfig: URLSessionConfiguration,
             completionHandler: ApproovTaskCompletionHandling?,
             guardOnly: Bool = false) {
            self.sessionConfig = sessionConfig
            self.completionHandler = completionHandler
            self.guardOnly = guardOnly
        }
    }

    /// Key for the associated object holding the registration on a task.
    private static var registrationKey: UInt8 = 0

    /// Key for the associated object holding the error a task was failed with by the layer.
    private static var failureKey: UInt8 = 0

    /// Key for the associated object holding a task's completion gate, for a task created with a completion
    /// handler or by an async method.
    private static var completionKey: UInt8 = 0

    /**
     * Fails a task that the layer stops after it started, such as on a redirect the app refuses. The
     * error is kept for the delegate's didCompleteWithError, and a completion handler or async caller gets
     * it in place of the cancellation or redirect response that ends the task, on the session's delegate
     * queue. The caller then ends the task.
     *
     * @param task is the task
     * @param error is the error the task fails with
     */
    static func fail(_ task: URLSessionTask, with error: Error) {
        recordFailure(error, on: task)
        let observedTask = observableTask(for: task) ?? task
        (objc_getAssociatedObject(observedTask, &completionKey) as? ApproovTaskCompletionHandling)?.fail(with: error)
    }

    static func recordFailure(_ error: Error, on task: URLSessionTask) {
        objc_setAssociatedObject(task, &failureKey, error as NSError, .OBJC_ASSOCIATION_RETAIN)
    }

    /**
     * Takes the error the layer failed a task with, so that its completion reports that error rather than
     * the cancellation that stopped the task.
     *
     * @param task is the task that completed
     * @return the error the layer failed the task with, or nil if it did not
     */
    static func takeFailure(for task: URLSessionTask) -> Error? {
        let failure = objc_getAssociatedObject(task, &failureKey) as? NSError
        if failure != nil {
            objc_setAssociatedObject(task, &failureKey, nil, .OBJC_ASSOCIATION_RETAIN)
        }
        return failure
    }

    private static let loggingQueue = DispatchQueue(label: "io.approov.ApproovService.loggingQueue", qos: .userInitiated)
    private static var _enableLogging: Bool = false

    // whether the task lines are written, as enableLogging without its deprecation
    private static var taskLinesEnabled: Bool {
        return loggingQueue.sync { _enableLogging }
    }
    @available(*, deprecated, message: "Use ApproovService.setLoggingLevel(.debug). The task lines are written at debug level, so this switch no longer raises them above the level.")
    public static var enableLogging: Bool {
        get {
            return loggingQueue.sync { _enableLogging }
        }
        set {
            loggingQueue.sync { _enableLogging = newValue }
        }
    }

    private let TAG = "ApproovSession: "

    // Registrations live on the task objects themselves (see TaskRegistration). This lock
    // guards them and their processing and done flags, so that a task is processed exactly once.
    // It is never held while a task is suspended or resumed, as those report their state change
    // to the observation, which takes the lock.
    private let registrationsLock = NSLock()

    /// Called in holdResume before the held task is suspended, so that a test can order the processing of
    /// the request against a second resume.
    static var holdResumeHookForTesting: (() -> Void)?

    /// Atomically registers everything needed to process a task before observing
    /// its initial transition from suspended to running.
    func observe(
        task: URLSessionTask,
        sessionConfig: URLSessionConfiguration,
        completionHandler: ApproovTaskCompletionHandling? = nil,
        guardOnly: Bool = false
    ) {
        // An instance that wraps a URLSessionTask through a proxy does not report the task's state
        // changes; they are reported only on the wrapped task. An observation registered through
        // the proxy would never fire and the request would be sent without an Approov token.
        // Observe the wrapped task, and cancel with an error any wrapped task that cannot be
        // unwrapped.
        guard let observedTask = ApproovSessionTaskObserver.observableTask(for: task) else {
            let message = "ApproovService: cannot protect a request through \(NSStringFromClass(object_getClass(task)!)): "
                + "it does not expose the URLSessionTask it wraps, so the task is cancelled"
            ApproovService.log(.error, message)
            completionHandler?.complete(with: ApproovError.permanentError(message: message))
            task.cancel()
            return
        }
        if observedTask !== task {
            ApproovService.log(.info, "ApproovService: observing \(NSStringFromClass(object_getClass(task)!)) through the task it wraps, \(NSStringFromClass(object_getClass(observedTask)!))")
        }
        let registration = TaskRegistration(
            sessionConfig: sessionConfig,
            completionHandler: completionHandler,
            guardOnly: guardOnly
        )
        // Observe with the block-based API: the token is owned by the registration, and the
        // typed change value removes the need to map a raw state number.
        // Read the state from the task rather than from the change: URLSessionTask.state is an
        // NS_ENUM that does not bridge into NSKeyValueObservedChange, so change.newValue is
        // always nil here (verified on this toolchain).
        registration.observation = observedTask.observe(\.state, options: [.new]) { [weak self] changedTask, _ in
            self?.handleStateChange(of: changedTask, newState: changedTask.state)
        }
        registrationsLock.lock()
        objc_setAssociatedObject(
            observedTask,
            &ApproovSessionTaskObserver.registrationKey,
            registration,
            .OBJC_ASSOCIATION_RETAIN
        )
        registrationsLock.unlock()
        if let completionHandler {
            // kept for the task's lifetime, as the registration is taken off at the first resume
            objc_setAssociatedObject(observedTask, &ApproovSessionTaskObserver.completionKey, completionHandler,
                                     .OBJC_ASSOCIATION_RETAIN)
        }
        if ApproovSessionTaskObserver.taskLinesEnabled {
            logMessage(
                line: String(#line),
                taskId: observedTask.taskIdentifier,
                property: "registration",
                value: String(describing: ObjectIdentifier(observedTask))
            )
        }
    }

    /// Testing hook: reports whether a task still carries a registration, and which session
    /// configuration it carries. Used to assert that registrations live and die with their task.
    func registeredSessionConfig(for task: URLSessionTask) -> URLSessionConfiguration? {
        let observedTask = ApproovSessionTaskObserver.observableTask(for: task) ?? task
        registrationsLock.lock()
        defer { registrationsLock.unlock() }
        return (objc_getAssociatedObject(
            observedTask, &ApproovSessionTaskObserver.registrationKey) as? TaskRegistration)?.sessionConfig
    }

    /// The object whose state changes are reported for this task: the task itself when it is a
    /// genuine NSURLSessionTask, the task it wraps when it is a forwarding wrapper that exposes
    /// it, or nil when it is neither. The class is read with the runtime, not with isKind(of:),
    /// because a proxy forwards isKind(of:) and claims to be a URLSessionTask.
    static func observableTask(for task: URLSessionTask) -> URLSessionTask? {
        if isGenuineTask(task) {
            return task
        }
        guard let wrapperClass = object_getClass(task) else {
            return nil
        }
        for accessor in ["wrappedTask", "wrappedObject"] {
            let selector = NSSelectorFromString(accessor)
            guard class_respondsToSelector(wrapperClass, selector),
                  let wrapped = task.perform(selector)?.takeUnretainedValue() as AnyObject?,
                  isGenuineTask(wrapped) else {
                continue
            }
            return (wrapped as! URLSessionTask)
        }
        return nil
    }

    private static let sessionTaskClass: AnyClass? = NSClassFromString("NSURLSessionTask")

    /// True when the object's runtime class descends from NSURLSessionTask.
    private static func isGenuineTask(_ object: AnyObject) -> Bool {
        guard let taskClass = sessionTaskClass else {
            return false
        }
        var current: AnyClass? = object_getClass(object)
        while let cls = current {
            if cls == taskClass {
                return true
            }
            current = class_getSuperclass(cls)
        }
        return false
    }

    /// Takes the registration off the task and stops observing it, once the layer has finished with the
    /// task or the task was cancelled before its first resume. A state change the task makes after this is
    /// not the layer's to handle.
    private func finish(_ task: URLSessionTask, _ registration: TaskRegistration) {
        registrationsLock.lock()
        registration.done = true
        objc_setAssociatedObject(task, &ApproovSessionTaskObserver.registrationKey, nil, .OBJC_ASSOCIATION_RETAIN)
        registrationsLock.unlock()
        // outside the lock, as the observation may be reporting a change on another thread
        registration.observation?.invalidate()
    }

    /// Holds a task that was resumed again while the layer processes its request, such as by a second
    /// call to resume(): the task is suspended, and the layer resumes it once the request is protected.
    /// If the layer finished in the meantime, its resume may have come before this suspend, so the task is
    /// resumed here.
    private func holdResume(of task: URLSessionTask, _ registration: TaskRegistration) {
        ApproovSessionTaskObserver.holdResumeHookForTesting?()
        task.suspend()
        registrationsLock.lock()
        let failed = registration.failed
        let resume = registration.done && !failed
        registrationsLock.unlock()
        if resume {
            task.resume()
        } else if failed {
            ApproovService.log(.debug, "ApproovService: URLSession task \(task.taskIdentifier) resumed while it is failed, not started")
        } else {
            ApproovService.log(.debug, "ApproovService: URLSession task \(task.taskIdentifier) resumed while its request is protected, held until it is ready")
        }
    }

    /// True when the task carries a delegate, other than our own wrapper, that would be offered the
    /// server-trust challenge or a redirect ahead of the session delegate. Only the session-level selector is
    /// checked: URLSession delivers connection-level challenges, server trust among them, to that
    /// selector and never to the task-level one, so a delegate implementing only the task-level
    /// callback cannot override pinning and must keep working for its own challenges.
    private static func taskDelegateCouldOverridePinning(_ task: URLSessionTask) -> Bool {
        // Only meaningful while Approov is enforcing pinning. In empty-config bypass mode there is no
        // pin check to displace, so the caller's delegate is not overriding anything and rejecting the
        // task would break an application that simply handles its own authentication.
        guard ApproovService.isApproovEnabled() else { return false }
        guard let delegate = task.delegate else { return false }
        if delegate is PinningTaskDelegate { return false }
        // a delegate that decides redirects would see, and could send on, what the layer added to the request
        return delegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:)))
            || delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:)))
    }

    /// Handles a state change reported by the per-task observation installed in observe(task:).
    /// The first resume starts the processing of the request, which runs at most once per task. A
    /// resume while the request is processed is held, and the registration is kept on the task until
    /// the layer has finished with it.
    private func handleStateChange(of task: URLSessionTask, newState: URLSessionTask.State) {
        if ApproovSessionTaskObserver.taskLinesEnabled {
            logMessage(
                line: String(#line),
                taskId: task.taskIdentifier,
                property: "task.state",
                value: String(describing: task.state)
            )
        }

        registrationsLock.lock()
        guard let registration = objc_getAssociatedObject(
            task, &ApproovSessionTaskObserver.registrationKey) as? TaskRegistration else {
            // the layer has finished with the task, and this is a change it made after that
            registrationsLock.unlock()
            return
        }
        if registration.processing {
            registrationsLock.unlock()
            if newState == .running {
                holdResume(of: task, registration)
            }
            return
        }
        guard newState == .running else {
            // Cancellation before the first resume needs no Approov processing;
            // URLSession delivers its normal cancellation callback.
            registrationsLock.unlock()
            finish(task, registration)
            return
        }
        registration.processing = true
        registrationsLock.unlock()

        task.suspend()

        // A task delegate that implements the session-level challenge callback is offered the
        // server-trust challenge ahead of the session delegate, so it decides pinning for this
        // task and PinningURLSessionDelegate never runs. ApproovURLSession owns that decision for
        // a protected host, so such a task cannot be allowed to proceed. The delegate is settable
        // only until the task is resumed, and it cannot be replaced now, so the task is rejected
        // rather than re-wrapped. Reached before the TLS handshake because the task is suspended
        // above. The async convenience methods are unaffected: they attach a PinningTaskDelegate,
        // which routes both challenge callbacks through pinning. A delegate implementing only the
        // task-level callback is left alone, since connection-level challenges are never offered
        // to it.
        if ApproovSessionTaskObserver.taskDelegateCouldOverridePinning(task) {
            ApproovService.log(.error, "ApproovService: Rejecting URLSession task \(task.taskIdentifier): its task delegate implements urlSession(_:didReceive:completionHandler:) or the redirect callback, and would decide server trust or redirects instead of Approov. Pass the delegate to one of the WithApproov methods, or to ApproovURLSession's initializer, so Approov protection is applied.")
            // cancelled before the layer finishes, so that a resume held meanwhile cannot start it
            task.cancel()
            finish(task, registration)
            return
        }

        // A guard-only task is watched for the delegate check above and nothing else. The request
        // pipeline cannot process it: fetching a token for a wss:// URL fails with "bad url", and
        // running it here would cancel every WebSocket. Resume and leave it alone.
        if registration.guardOnly {
            finish(task, registration)
            task.resume()
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            guard let currentRequest = task.currentRequest else {
                task.cancel()
                self.finish(task, registration)
                return
            }

            let updateResponse = ApproovService.updateRequestWithApproov(
                request: currentRequest,
                sessionConfig: registration.sessionConfig,
                digestsBody: !(task is URLSessionUploadTask),
                isCancelled: { ApproovSessionTaskObserver.isCancelled(task) }
            )

            switch updateResponse.decision {
            case .ShouldProceed:
                ApproovSessionTaskObserver.update(task, from: currentRequest, to: updateResponse.request)
                // finished once the request is updated, so a resume held meanwhile sends the protected request
                self.finish(task, registration)
                self.resumeIfSuspended(task)

            case .ShouldIgnore:
                self.finish(task, registration)
                self.resumeIfSuspended(task)

            default:
                // finished after the task is cancelled, so that a resume held meanwhile cannot start it
                defer { self.finish(task, registration) }
                // marked failed first, so that a resume held from now on leaves the task suspended
                self.registrationsLock.lock()
                registration.failed = true
                self.registrationsLock.unlock()
                // a task resumed again by the app may be running until the held resume suspends it, so it
                // is cancelled then too
                guard (task.state == .suspended) || (task.state == .running) else {
                    return
                }
                // the request fails alone: the session stays valid, and the task's completion reports the
                // error rather than the cancellation that stops it
                let error = updateResponse.error ?? URLError(.unknown)
                ApproovSessionTaskObserver.recordFailure(error, on: task)
                // the completion handler gets the error when URLSession completes the cancelled task, on
                // the session's delegate queue, in place of the cancellation
                registration.completionHandler?.fail(with: error)
                task.cancel()
            }
        }
    }

    /**
     * Gives a task its protected request, and checks that the task has it. URLSession has no public method for
     * this, so the method can be missing or do nothing in a later OS version. The request then goes out as the
     * app wrote it, and an error is logged for it. Nothing is done if the package changed nothing.
     *
     * @param task is the suspended task
     * @param current is the request that the task has
     * @param protected is the request that the task must send
     */
    private static func update(_ task: URLSessionTask, from current: URLRequest, to protected: URLRequest) {
        if protected.url == current.url && protected.allHTTPHeaderFields == current.allHTTPHeaderFields {
            return
        }
        let selector = NSSelectorFromString("updateCurrentRequest:")
        let responds = task.responds(to: selector)
        if responds {
            task.perform(selector, with: protected)
        }
        if !responds || !has(task.currentRequest, contentOf: protected) {
            ApproovService.log(.error, "ApproovService: request to \(protected.url?.host ?? "") is sent without Approov protection: "
                + "\(type(of: task)) \(responds ? "did not accept" : "has no method to accept") the protected request")
        }
    }

    // tells if a request has the URL and each header of another one, as URLSession can add headers of its own
    private static func has(_ request: URLRequest?, contentOf protected: URLRequest) -> Bool {
        guard let request, request.url == protected.url else {
            return false
        }
        return (protected.allHTTPHeaderFields ?? [:]).allSatisfy { request.value(forHTTPHeaderField: $0.key) == $0.value }
    }

    /// Tells if the app cancelled a task, or if the task ended, so that its request is not to be sent.
    static func isCancelled(_ task: URLSessionTask) -> Bool {
        return task.state == .canceling || task.state == .completed
    }

    // a task the app resumed again once its request was ready may already be running
    private func resumeIfSuspended(_ task: URLSessionTask) {
        if task.state == .suspended {
            task.resume()
        }
    }

    private func logMessage(line: String, taskId: Int, property: String, value: String) {
        ApproovService.log(.debug, "\(TAG) - Line: \(line), TaskID: \(taskId), Property: \(property), Value: \(value)")
    }

}
