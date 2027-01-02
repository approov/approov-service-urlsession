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
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

#if !os(watchOS)
import Foundation
import ObjectiveC

/// Protects each http and https request of a session from ApproovService.makeSession. The session of the app, the
/// outer one, gives the request to this protocol. The protocol processes it with ApproovService, sends the result
/// with the transport of the session, and gives the answer to the outer session.
///
/// The class is Sendable without a check by the compiler, because the fields that startLoading sets do not change after
/// that, and the lock guards the other state.
class ApproovURLProtocol: URLProtocol, @unchecked Sendable {
    // the outer request must not time out by itself, because the outer session sees no upload progress and no
    // token fetch
    private static let outerTimeout: TimeInterval = 315_360_000

    // the request properties that keep the timeout and the cache policy of the app
    private static let timeoutKey = "io.approov.service.urlsession.timeout"
    private static let cachePolicyKey = "io.approov.service.urlsession.cachePolicy"

    // the transfer stops while the app is more than this number of bytes behind
    private static let maximumBacklog: Int64 = 1 << 20

    // these are set in startLoading and do not change
    private var context: ApproovSessionContext?
    private var appTask: URLSessionTask?
    private var clientRunLoop: CFRunLoop?
    private var clientModes: [String] = []
    // the URL that the app wrote
    private var appURL: URL?
    // the header names that the package set on the request of a download from resume data, or nil for any other task
    private var resumedHeaderNames: [String]?

    // guards the state below
    private let lock = NSLock()
    // For an upload of data or a file, a request that is never sent. Its body stream is the source of a new one when
    // URLSession must send the body again.
    private var bodySource: NSURLRequest?
    // the Content-Length of the body from that source
    private var bodyLength: String?
    // a stream that the app already gave: to the outer session for an upload of a stream, or for the target of a redirect
    private var firstStream: InputStream?
    private var isStopped = false
    private var exchange: ApproovExchange?
    // the last request that the package gave to the transport
    private var sentRequest: URLRequest?
    // the bytes that the client got, and the count of the outer task before the first of them
    private var deliveredByteCount: Int64 = 0
    private var firstByteCount: Int64?
    private var isSuspended = false
    // the bytes that the app has read, and if an operation that updates this waits on the delegate queue
    private var readByteCount: Int64 = 0
    private var isReadPending = false

    // MARK: URLProtocol

    override class func canInit(with task: URLSessionTask) -> Bool {
        guard ApproovProtocolClasses.context(of: self) != nil else {
            return false
        }
        // a WebSocket task fails if a protocol takes it; its URL can also start with "https"
        if task is URLSessionWebSocketTask {
            #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
            if ApproovProtocolClasses.context(of: self)?.independent != nil {
                task.cancel()
                return false
            }
            #endif
            // this call comes before the task opens a connection
            ApproovSessionDelegate.cancelIfDelegateDecides(task)
            return false
        }
        return isHTTP(task.currentRequest ?? task.originalRequest)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return ApproovProtocolClasses.context(of: self) != nil && isHTTP(request)
    }

    private class func isHTTP(_ request: URLRequest?) -> Bool {
        let scheme = request?.url?.scheme?.lowercased()
        return scheme == "https" || scheme == "http"
    }

    // the outer request waits as long as it takes, and always starts the protocol; the cache is in the transport
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        guard let outer = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            return request
        }
        // a request that was here before, such as one from resume data, already has the values of the app
        if request.timeoutInterval != outerTimeout || property(forKey: timeoutKey, in: request) == nil {
            setProperty(request.timeoutInterval, forKey: timeoutKey, in: outer)
            setProperty(request.cachePolicy.rawValue, forKey: cachePolicyKey, in: outer)
        }
        outer.timeoutInterval = outerTimeout
        outer.cachePolicy = .reloadIgnoringLocalCacheData
        return outer as URLRequest
    }

    override func startLoading() {
        clientRunLoop = CFRunLoopGetCurrent()
        clientModes = [RunLoop.current.currentMode?.rawValue, RunLoop.Mode.default.rawValue].compactMap { $0 }
        // the class is made at run time, so the compiler does not know it and type(of:) can give this one
        context = object_getClass(self).flatMap { ApproovProtocolClasses.context(of: $0) }
        appTask = task
        guard let context, let appTask else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        let request = requestOfApp(for: appTask, configuration: context.configuration)
        // the token fetch can take a while, so it is not made on the thread of URLSession
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
                if let route = context.independent {
                    guard appTask is URLSessionDataTask || appTask is URLSessionDownloadTask else {
                        throw URLError(.unsupportedURL)
                    }
                    self.send(request, on: route)
                    return
                }
                #endif
                // without a length, URLSession sends the body of the stream in chunks
                let finished = self.addingBodyLength(to: try self.process(request, substitutesQuery: true))
                self.send(finished, priority: appTask.priority)
            } catch {
                self.fail(with: error)
            }
        }
    }

    // called on the client thread, when the outer task ends for any reason
    override func stopLoading() {
        lock.lock()
        isStopped = true
        let last = exchange
        exchange = nil
        lock.unlock()
        last?.cancel()
    }

    // MARK: the request

    // builds the request that the app wrote from the one that the outer session gives
    private func requestOfApp(for task: URLSessionTask, configuration: URLSessionConfiguration) -> URLRequest {
        var request = self.request
        if let timeout = URLProtocol.property(forKey: ApproovURLProtocol.timeoutKey, in: request) as? TimeInterval {
            // 60 is the default value, and then the timeout of the configuration applies
            request.timeoutInterval = timeout == 60 ? configuration.timeoutIntervalForRequest : timeout
        }
        if let policy = (URLProtocol.property(forKey: ApproovURLProtocol.cachePolicyKey, in: request) as? UInt)
            .flatMap({ URLRequest.CachePolicy(rawValue: $0) }) {
            request.cachePolicy = policy == .useProtocolCachePolicy ? configuration.requestCachePolicy : policy
        }
        // the transport adds the headers of the configuration and the length of the body itself
        let hasLength = request.value(forHTTPHeaderField: "Content-Length") != nil
        let isLengthOfApp = task.originalRequest?.value(forHTTPHeaderField: "Content-Length") != nil
        let added = (configuration.httpAdditionalHeaders ?? [:]).keys.compactMap { $0 as? String } + ["Content-Length"]
        for name in added where task.originalRequest?.value(forHTTPHeaderField: name) == nil {
            request.setValue(nil, forHTTPHeaderField: name)
        }
        if !(task is URLSessionUploadTask), let body = task.currentRequest?.httpBody ?? task.originalRequest?.httpBody {
            // the outer session gives the body as a stream, which can be read only once and gets no digest
            request.httpBody = body
        } else {
            // only a body from data or a file has a length that URLSession adds
            if request.httpBodyStream != nil, task is URLSessionUploadTask {
                lock.lock()
                if hasLength && !isLengthOfApp {
                    bodySource = (self.request as NSURLRequest).copy() as? NSURLRequest
                    bodyLength = self.request.value(forHTTPHeaderField: "Content-Length")
                } else {
                    firstStream = request.httpBodyStream
                }
                lock.unlock()
            }
        }
        if task is URLSessionDownloadTask, request.value(forHTTPHeaderField: "Range") != nil,
           task.originalRequest?.value(forHTTPHeaderField: "Range") == nil {
            // URLSession added the range to continue a download from resume data
            resumedHeaderNames = [task.originalRequest, request].flatMap { ApproovService.protectedHeaderNames(of: $0) }
            // a request that was in this protocol has nothing of the package, because the outer session never gets it
            let isSavedByThisVersion = task.currentRequest.flatMap { URLProtocol.property(forKey: ApproovURLProtocol.timeoutKey, in: $0) } != nil
            request = isSavedByThisVersion ? request : ApproovService.strippingResumedRequest(request)
        }
        appURL = ApproovService.stripProtection(request).url
        return request
    }

    // adds the length of a body from data or a file, which the signatures do not cover
    private func addingBodyLength(to request: URLRequest) -> URLRequest {
        lock.lock()
        let length = bodyLength
        lock.unlock()
        guard let length, request.httpBodyStream != nil else {
            return request
        }
        var request = request
        request.setValue(length, forHTTPHeaderField: "Content-Length")
        return request
    }

    private func process(_ request: URLRequest, substitutesQuery: Bool) throws -> URLRequest {
        return try ApproovService.process(request, sessionConfig: context?.configuration, substitutesQuery: substitutesQuery,
                                          digestsBody: !(appTask is URLSessionUploadTask), isCancelled: { self.isCancelled })
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped || appTask?.state == .canceling || appTask?.state == .completed
    }

    var hasFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        // a data task that became a download is completed without an error, and its request continues
        return isStopped || appTask?.state == .canceling || (appTask?.state == .completed && appTask?.error != nil)
    }

    private func send(_ request: URLRequest, priority: Float) {
        lock.lock()
        defer { lock.unlock() }
        // an upload task without a body would wait for a stream
        let isUpload = bodySource != nil || firstStream != nil
        var request = request
        if isUpload {
            request.httpBodyStream = nil
        }
        guard !isStopped else {
            return
        }
        sentRequest = request
        exchange = context?.transport.send(request, isUpload: isUpload, priority: priority, handler: self)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
    // sends the request of the app on a route, which processes it when it has a connection
    private func send(_ request: URLRequest, on route: IndependentRoute) {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped else {
            return
        }
        if bodySource == nil {
            // the stream of a data task, and the one of an upload task that is already here
            firstStream = request.httpBodyStream
        }
        // the target of a resumed download gets no protection
        exchange = IndependentExchange(route: route, request: request, appURL: appURL, processesTargets: resumedHeaderNames == nil,
                                       process: { [weak self] request, isAppURL in
            guard let self else { throw URLError(.cancelled) }
            return self.addingBodyLength(to: try self.process(request, substitutesQuery: isAppURL))
        }, handler: self)
    }

    // Keeps the body of the request for the target of a redirect, which the delegate can change. Gets the request to send.
    private func keepBody(of request: URLRequest) -> URLRequest {
        lock.lock()
        defer { lock.unlock() }
        guard bodySource != nil else {
            // a stream that is open, or was, cannot be sent again
            if let stream = request.httpBodyStream, stream.streamStatus == .notOpen {
                firstStream = stream
            }
            return request
        }
        var request = request
        bodyLength = request.value(forHTTPHeaderField: "Content-Length")
        request.setValue(nil, forHTTPHeaderField: "Content-Length")
        bodySource = (request as NSURLRequest).copy() as? NSURLRequest
        return request
    }
    #endif

    // MARK: the client

    // the client must be called on the thread that called startLoading
    private func withClient(_ call: @escaping (URLProtocolClient) -> Void) {
        guard let clientRunLoop else {
            return
        }
        CFRunLoopPerformBlock(clientRunLoop, clientModes as CFArray) {
            self.lock.lock()
            let isStopped = self.isStopped
            self.lock.unlock()
            if !isStopped, let client = self.client {
                // the run loop of URLSession does not release the data between the calls
                autoreleasepool { call(client) }
            }
        }
        CFRunLoopWakeUp(clientRunLoop)
    }

    private func fail(with error: Error) {
        lock.lock()
        let last = exchange
        exchange = nil
        lock.unlock()
        last?.cancel()
        withClient { $0.urlProtocol(self, didFailWithError: error) }
    }

    // MARK: the delegates of the app

    // calls a method of the delegate of the task, else of the delegate of the session, on the delegate queue
    private func withDelegate(for selector: Selector, _ call: @escaping (URLSession, URLSessionTask, URLSessionTaskDelegate) -> Void,
                              otherwise: @escaping () -> Void = {}) {
        guard let context, let appTask, let session = context.session else {
            otherwise()
            return
        }
        session.delegateQueue.addOperation {
            let candidates = [appTask.delegate, context.delegate as? URLSessionTaskDelegate]
            if let delegate = candidates.compactMap({ $0 }).first(where: { $0.responds(to: selector) }) {
                call(session, appTask, delegate)
            } else {
                otherwise()
            }
        }
    }

    // MARK: flow control

    // The number of bytes that the app has not read yet, or nil if the outer task receives no more. The outer task
    // counts bytes before its delegate gets them, so an operation behind them on the delegate queue tells when the
    // delegate is done.
    private var backlog: Int64? {
        lock.lock()
        defer { lock.unlock() }
        // a data task that became a download is completed, and counts no more bytes
        guard let appTask, let firstByteCount, let queue = context?.session?.delegateQueue,
              appTask.state != .completed, appTask.state != .canceling else {
            return nil
        }
        let received = appTask.countOfBytesReceived - firstByteCount
        if received > readByteCount && !isReadPending {
            isReadPending = true
            queue.addOperation {
                self.lock.lock()
                self.readByteCount = received
                self.isReadPending = false
                self.lock.unlock()
            }
        }
        return deliveredByteCount - readByteCount
    }

    // calls back when the app is not more than a number of bytes behind; no public event tells this, so it
    // looks again after a time that grows to a quarter of a second
    private func whenBacklog(isAtMost limit: Int64, wait: TimeInterval = 0.002, _ action: @escaping () -> Void) {
        guard let backlog, backlog > limit, !isCancelled else {
            action()
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait) {
            self.whenBacklog(isAtMost: limit, wait: min(wait * 2, 0.25), action)
        }
    }
}

extension ApproovURLProtocol: ApproovExchangeHandler {
    func exchangeRedirected(response: HTTPURLResponse, to request: URLRequest, answer: @escaping (URLRequest?) -> Void) {
        lock.lock()
        let record = ApproovService.protectionRecord(of: sentRequest)
        lock.unlock()
        // the delegate of the app gets the request as if the app wrote it
        let followUp: URLRequest
        if let resumedHeaderNames {
            followUp = ApproovService.removingAddedHeaders(request, names: resumedHeaderNames)
        } else {
            followUp = ApproovService.redirectRequest(request, record: record, sessionConfig: context?.configuration,
                                                      isUpload: appTask is URLSessionUploadTask)
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
        // the delegate of a URLSession also gets the length
        let target = context?.independent == nil ? followUp : addingBodyLength(to: followUp)
        // the lock guards this
        var isAnswered = false
        #else
        let target = followUp
        #endif
        let decided: (URLRequest?) -> Void = { next in
            #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
            if self.context?.independent != nil {
                // a second answer must not change the body
                self.lock.lock()
                let isFirst = !isAnswered
                isAnswered = true
                self.lock.unlock()
                if isFirst {
                    // the route processes the request when it has a connection
                    answer(next.map(self.keepBody))
                }
                return
            }
            #endif
            // the target of a resumed download gets no protection
            guard let next, self.resumedHeaderNames == nil else {
                answer(next)
                return
            }
            // the server writes the URL of a target, so its values are looked up as secure strings only if it is
            // the URL that the app wrote
            let substitutesQuery = self.appURL != nil && next.url?.absoluteString == self.appURL?.absoluteString
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let finished = try self.process(next, substitutesQuery: substitutesQuery)
                    self.lock.lock()
                    self.sentRequest = finished
                    self.lock.unlock()
                    answer(finished)
                } catch {
                    self.fail(with: error)
                }
            }
        }
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        withDelegate(for: selector, { session, task, delegate in
            delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: target, completionHandler: decided)
        }, otherwise: { decided(target) })
    }

    func exchangeChallenged(_ challenge: URLAuthenticationChallenge,
                            answer: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let context, let appTask, let session = context.session else {
            answer(.cancelAuthenticationChallenge, nil)
            return
        }
        session.delegateQueue.addOperation {
            ApproovChallenges.forward(challenge, of: appTask, in: session, to: context.delegate, answer: answer)
        }
    }

    func exchangeNeedsNewBody(answer: @escaping (InputStream?) -> Void) {
        // A copy of a request has its own copy of a stream that is not open. URLSession stops the app if it gets a
        // stream that is open, or was, so this is checked. A stream of the app has no copies, and is used only once.
        lock.lock()
        let source = bodySource
        lock.unlock()
        if let stream = (source?.copy() as? NSURLRequest)?.httpBodyStream, stream.streamStatus == .notOpen {
            answer(stream)
            return
        }
        lock.lock()
        let first = firstStream
        firstStream = nil
        lock.unlock()
        if let first {
            answer(first)
            return
        }
        // URLSession waits without end if there is no stream, so the task fails
        let failTask = { self.fail(with: URLError(.requestBodyStreamExhausted)) }
        withDelegate(for: #selector(URLSessionTaskDelegate.urlSession(_:task:needNewBodyStream:)), { session, task, delegate in
            delegate.urlSession?(session, task: task, needNewBodyStream: { stream in
                if let stream {
                    answer(stream)
                } else {
                    failTask()
                }
            })
        }, otherwise: failTask)
    }

    func exchangeSent(bytes: Int64, total: Int64, expected: Int64) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didSendBodyData:totalBytesSent:totalBytesExpectedToSend:))
        withDelegate(for: selector, { session, task, delegate in
            delegate.urlSession?(session, task: task, didSendBodyData: bytes, totalBytesSent: total, totalBytesExpectedToSend: expected)
        })
    }

    func exchangeIsWaitingForConnectivity() {
        withDelegate(for: #selector(URLSessionTaskDelegate.urlSession(_:taskIsWaitingForConnectivity:)), { session, task, delegate in
            delegate.urlSession?(session, taskIsWaitingForConnectivity: task)
        })
    }

    func exchangeReceived(informational response: HTTPURLResponse) {
        guard #available(iOS 17.0, macOS 14.0, *) else {
            return
        }
        withDelegate(for: #selector(URLSessionTaskDelegate.urlSession(_:task:didReceiveInformationalResponse:)), { session, task, delegate in
            delegate.urlSession?(session, task: task, didReceiveInformationalResponse: response)
        })
    }

    func exchangeReceived(response: URLResponse, isCacheable: Bool) {
        lock.lock()
        if firstByteCount == nil {
            // this is not 0 for a download from resume data
            firstByteCount = appTask?.countOfBytesReceived ?? 0
        }
        lock.unlock()
        // the outer session has no cache, but the transport follows this policy
        withClient { $0.urlProtocol(self, didReceive: response, cacheStoragePolicy: isCacheable ? .allowed : .notAllowed) }
    }

    func exchangeReceived(data: Data) {
        withClient { $0.urlProtocol(self, didLoad: data) }
        lock.lock()
        deliveredByteCount += Int64(data.count)
        lock.unlock()
        guard let backlog, backlog > ApproovURLProtocol.maximumBacklog else {
            return
        }
        lock.lock()
        let paused = exchange
        let isAgain = isSuspended
        isSuspended = true
        lock.unlock()
        guard let paused else {
            return
        }
        if isAgain {
            // Some data comes after each suspension. More than that means that URLSession lost the suspension, which
            // happens if it comes immediately after the transfer is resumed.
            if backlog > 2 * ApproovURLProtocol.maximumBacklog {
                paused.resume()
                paused.suspend()
            }
            return
        }
        paused.suspend()
        whenBacklog(isAtMost: ApproovURLProtocol.maximumBacklog / 2) {
            self.lock.lock()
            self.isSuspended = false
            self.lock.unlock()
            paused.resume()
        }
    }

    var asksAboutCache: Bool {
        guard let context, let appTask else {
            return false
        }
        return ApproovProtectedSessionDelegate.cacheDelegate(for: appTask, sessionDelegate: context.delegate) != nil
    }

    func exchangeWillCache(_ proposal: ApproovCacheProposal) -> ApproovCacheDecision {
        // URLSession does not cache the file of a download task. A data task that became one is completed.
        guard let context, let appTask, !(appTask is URLSessionDownloadTask), !isCancelled else {
            return .drop
        }
        // The outer session can keep data back until the request ends, so nothing waits here. The delegate of the
        // session asks at its next callback for the task, which is after the data.
        if ApproovProtectedSessionDelegate.keep(proposal, for: appTask) {
            return .later
        }
        // the delegate of the task gets those callbacks
        context.session?.delegateQueue.addOperation {
            ApproovProtectedSessionDelegate.ask(proposal, for: appTask, in: context.session, sessionDelegate: context.delegate)
        }
        return .later
    }

    func exchangeCollected(metrics: URLSessionTaskMetrics) {
        if let appTask {
            ApproovProtectedSessionDelegate.keep(metrics, for: appTask)
        }
    }

    func exchangeEnded(error: Error?) {
        lock.lock()
        exchange = nil
        lock.unlock()
        withClient { client in
            if let error {
                client.urlProtocol(self, didFailWithError: ApproovRequestPathError.withoutTask(error))
            } else {
                client.urlProtocolDidFinishLoading(self)
            }
        }
    }
}
#endif
