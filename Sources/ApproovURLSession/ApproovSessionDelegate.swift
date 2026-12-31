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

import Foundation
import ObjectiveC

/// Gives the challenges that the package does not decide to the delegates of the app, in the order of URLSession.
enum ApproovChallenges {
    private static let forSession = #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))
    private static let forTask = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))

    // the challenges for a connection, which can carry the requests of many tasks
    private static let connectionMethods = [NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodClientCertificate,
                                            NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate]

    /**
     * Gives a challenge to the first delegate method that the app implements, or asks for the default handling.
     *
     * @param challenge is the challenge
     * @param task is the task of the app, or nil if URLSession does not tell it
     * @param session is the session of the app
     * @param sessionDelegate is the delegate of the session
     * @param answer gets the decision
     */
    static func forward(_ challenge: URLAuthenticationChallenge, of task: URLSessionTask?, in session: URLSession,
                        to sessionDelegate: URLSessionDelegate?,
                        answer: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        let taskDelegate = task?.delegate
        let candidates: [(URLSessionDelegate?, Selector)]
        if method == NSURLAuthenticationMethodServerTrust {
            // never the delegate of the task
            candidates = [(sessionDelegate, forSession), (sessionDelegate, forTask)]
        } else if connectionMethods.contains(method) {
            candidates = [(taskDelegate, forSession), (sessionDelegate, forSession), (taskDelegate, forTask), (sessionDelegate, forTask)]
        } else {
            candidates = [(taskDelegate, forTask), (sessionDelegate, forTask), (sessionDelegate, forSession)]
        }
        for (delegate, selector) in candidates {
            guard let delegate, delegate.responds(to: selector) else {
                continue
            }
            if selector == forSession {
                delegate.urlSession?(session, didReceive: challenge, completionHandler: answer)
                return
            }
            if let task, let delegate = delegate as? URLSessionTaskDelegate {
                delegate.urlSession?(session, task: task, didReceive: challenge, completionHandler: answer)
                return
            }
        }
        answer(.performDefaultHandling, nil)
    }
}

/// Stands between a session of the app and the delegate of the app. It forwards each callback that it does not
/// implement, and reports only the callbacks that it or the delegate of the app implements. It checks each
/// connection that the session itself opens against the pins.
class ApproovSessionDelegate: NSObject, URLSessionDataDelegate {
    // the delegate of the app; URLSession releases this object when the session is invalid
    let appDelegate: URLSessionDelegate?

    // guards the connections of this session that the connection check refused, by host and port
    private let refusedLock = NSLock()
    private var refused: Set<String> = []

    // key for a note on a task that it sent its last request, because then its connection was accepted
    private static var sentKey: UInt8 = 0

    init(appDelegate: URLSessionDelegate?) {
        self.appDelegate = appDelegate
    }

    override func responds(to selector: Selector!) -> Bool {
        return super.responds(to: selector) || appDelegate?.responds(to: selector) == true
    }

    // only for the methods that this class does not implement
    override func forwardingTarget(for selector: Selector!) -> Any? {
        return appDelegate?.responds(to: selector) == true ? appDelegate : nil
    }

    // tells if the session itself, and not the transport, sends the request of a task
    func isSentDirectly(_ task: URLSessionTask) -> Bool {
        return true
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        appDelegate?.urlSession?(session, didBecomeInvalidWithError: error)
    }

    // This method must be here for each challenge of a connection. Without it, URLSession asks the task delegate
    // of the app about server trust, also if that delegate has only the method for a task.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        decide(challenge, of: nil, in: session, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        decide(challenge, of: task, in: session, completionHandler: completionHandler)
    }

    private func decide(_ challenge: URLAuthenticationChallenge, of task: URLSessionTask?, in session: URLSession,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, ApproovService.isApproovEnabled() else {
            ApproovChallenges.forward(challenge, of: task, in: session, to: appDelegate, answer: completionHandler)
            return
        }
        if let trust = ApproovConnectionCheck.acceptedTrust(of: space) {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        refusedLock.lock()
        refused.insert(ApproovSessionDelegate.connection(host: space.host, port: space.port))
        refusedLock.unlock()
        // No other answer is safe. After .rejectProtectionSpace, URLSession can accept the connection.
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    // A session that sends its requests itself decides a redirect here. The target gets nothing that signRequest
    // added, and is not signed.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let followUp = ApproovSessionDelegate.unprotectedRequest(request, of: task, in: session)
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        if let delegate = appDelegate as? URLSessionTaskDelegate, delegate.responds(to: selector) {
            delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: followUp,
                                 completionHandler: completionHandler)
        } else {
            completionHandler(followUp)
        }
    }

    // removes from the request for a target what signRequest added to the request of its task
    private static func unprotectedRequest(_ request: URLRequest, of task: URLSessionTask, in session: URLSession) -> URLRequest {
        let signed = [task.originalRequest, task.currentRequest]
        if task is URLSessionDownloadTask, request.value(forHTTPHeaderField: "Range") != nil,
           task.originalRequest?.value(forHTTPHeaderField: "Range") == nil {
            // a download from resume data, whose request has no record of what was added in each case
            return ApproovService.removingAddedHeaders(request, names: signed.flatMap { ApproovService.protectedHeaderNames(of: $0) })
        }
        // after the first redirect, the request has no record and nothing that was added
        return ApproovService.redirectRequest(request, record: ApproovService.protectionRecord(of: task.currentRequest),
                                              sessionConfig: session.configuration, isUpload: task is URLSessionUploadTask)
    }

    /**
     * Cancels a task that a session sends itself if its delegate would get a decision of the package. URLSession
     * asks the delegate of a task before this object about server trust, if it has the method for a session, and
     * about a redirect. That redirect request still has what signRequest added.
     *
     * @param task is a task that has not sent its request
     */
    static func cancelIfDelegateDecides(_ task: URLSessionTask) {
        guard ApproovService.isApproovEnabled(), let delegate = task.delegate else {
            return
        }
        let trust = #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))
        let redirect = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        let isSigned = ApproovService.protectionRecord(of: task.originalRequest) != nil
        guard delegate.responds(to: trust) || (isSigned && delegate.responds(to: redirect)) else {
            return
        }
        ApproovService.log(.error, "ApproovService: request to \(task.originalRequest?.url?.host ?? ""): cancelled, the delegate of the task would decide server trust or a redirect")
        task.cancel()
    }

    private static func connection(host: String, port: Int) -> String {
        return "\(ApproovService.normalisedHost(host)):\(port)"
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if metrics.transactionMetrics.last?.requestStartDate != nil {
            objc_setAssociatedObject(task, &ApproovSessionDelegate.sentKey, true, .OBJC_ASSOCIATION_RETAIN)
        }
        (appDelegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }

    // URLSession gives a refused connection as a cancellation, and does not tell the task in the challenge. So the
    // task must have been cancelled before it sent its request, and its connection must be a refused one.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var reported = error
        if isSentDirectly(task), (error as? URLError)?.code == .cancelled, let url = task.currentRequest?.url, let host = url.host,
           objc_getAssociatedObject(task, &ApproovSessionDelegate.sentKey) == nil {
            refusedLock.lock()
            let isRefused = refused.contains(ApproovSessionDelegate.connection(host: host, port: url.port ?? 443))
            refusedLock.unlock()
            reported = isRefused ? ApproovRequestPathError.refusedConnection(to: url, cause: error) : error
        }
        (appDelegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didCompleteWithError: reported)
    }
}

/// The delegate of a session that sends its requests itself, on watchOS and for a background session.
final class ApproovDirectSessionDelegate: ApproovSessionDelegate {
    private static var observationKey: UInt8 = 0

    // The app can set the delegate of a task until it resumes it, so the task is checked when it starts to run.
    // That is before it opens a connection.
    @available(iOS 16.0, macOS 13.0, watchOS 9.0, *)
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.observe(\.state) { task, _ in
            if task.state == .running { ApproovSessionDelegate.cancelIfDelegateDecides(task) }
        }
        objc_setAssociatedObject(task, &ApproovDirectSessionDelegate.observationKey, observation, .OBJC_ASSOCIATION_RETAIN)
        // an async method sets the delegate before this call
        ApproovSessionDelegate.cancelIfDelegateDecides(task)
        (appDelegate as? URLSessionTaskDelegate)?.urlSession?(session, didCreateTask: task)
    }

    override func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        objc_setAssociatedObject(task, &ApproovDirectSessionDelegate.observationKey, nil, .OBJC_ASSOCIATION_RETAIN)
        super.urlSession(session, task: task, didCompleteWithError: error)
    }
}

#if !os(watchOS)
/// The delegate of a session whose requests go through ApproovURLProtocol.
final class ApproovProtectedSessionDelegate: ApproovSessionDelegate {
    let context: ApproovSessionContext

    // keys for the metrics of the transport, and for a note that the delegate of the session got the response
    private static var metricsKey: UInt8 = 0
    private static var responseKey: UInt8 = 0
    private static var proposalKey: UInt8 = 0
    // key for the download task that a data task became
    private static var downloadKey: UInt8 = 0
    // key for a note that an async method made the task
    private static var asyncKey: UInt8 = 0

    private static let willCache = #selector(URLSessionDataDelegate.urlSession(_:dataTask:willCacheResponse:completionHandler:))
    private static let didReceiveResponse = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:))
    private static let didCollect = #selector(URLSessionTaskDelegate.urlSession(_:task:didFinishCollecting:))
    private static let didComplete = #selector(URLSessionTaskDelegate.urlSession(_:task:didCompleteWithError:))

    init(context: ApproovSessionContext) {
        self.context = context
        super.init(appDelegate: context.delegate)
    }

    override func isSentDirectly(_ task: URLSessionTask) -> Bool {
        return task is URLSessionWebSocketTask
    }

    override func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        context.end()
        super.urlSession(session, didBecomeInvalidWithError: error)
    }

    /// Keeps the metrics of the transport for the delegate of the app.
    static func keep(_ metrics: URLSessionTaskMetrics, for task: URLSessionTask) {
        objc_setAssociatedObject(task, &metricsKey, metrics, .OBJC_ASSOCIATION_RETAIN)
        if let download = objc_getAssociatedObject(task, &downloadKey) as? URLSessionTask {
            objc_setAssociatedObject(download, &metricsKey, metrics, .OBJC_ASSOCIATION_RETAIN)
        }
    }

    /// Gets the delegate of the app that decides what is put in the cache for a task, or nil if none does.
    static func cacheDelegate(for task: URLSessionTask, sessionDelegate: URLSessionDelegate?) -> URLSessionDataDelegate? {
        guard objc_getAssociatedObject(task, &asyncKey) == nil else {
            return nil
        }
        return [task.delegate, sessionDelegate].compactMap { $0 }.first { $0.responds(to: willCache) } as? URLSessionDataDelegate
    }

    /// Keeps a proposal for the cache until the delegate of the session gets its next callback for the task.
    /// Returns false if the delegate of the task gets those callbacks.
    static func keep(_ proposal: ApproovCacheProposal, for task: URLSessionTask) -> Bool {
        if let delegate = task.delegate, delegate.responds(to: didReceiveResponse)
            || (delegate.responds(to: didCollect) && delegate.responds(to: didComplete)) {
            return false
        }
        objc_setAssociatedObject(task, &proposalKey, proposal, .OBJC_ASSOCIATION_RETAIN)
        return true
    }

    /// Asks the delegate of the app what to put in the cache.
    static func ask(_ proposal: ApproovCacheProposal, for task: URLSessionTask, in session: URLSession?, sessionDelegate: URLSessionDelegate?) {
        guard let session, let task = task as? URLSessionDataTask,
              let delegate = cacheDelegate(for: task, sessionDelegate: sessionDelegate) else {
            proposal.store(proposal.response)
            return
        }
        delegate.urlSession?(session, dataTask: task, willCacheResponse: proposal.response) { decided in
            if let decided { proposal.store(decided) }
        }
    }

    // the app sees only the download task from now on
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask) {
        objc_setAssociatedObject(dataTask, &ApproovProtectedSessionDelegate.downloadKey, downloadTask, .OBJC_ASSOCIATION_RETAIN)
        // the metrics can come before or after this call
        if let metrics = objc_getAssociatedObject(dataTask, &ApproovProtectedSessionDelegate.metricsKey) as? URLSessionTaskMetrics {
            ApproovProtectedSessionDelegate.keep(metrics, for: downloadTask)
        }
        (appDelegate as? URLSessionDataDelegate)?.urlSession?(session, dataTask: dataTask, didBecome: downloadTask)
    }

    // Only the async methods make a task that has its delegate from the start. URLSession does not ask that delegate
    // about the cache.
    @available(iOS 16.0, macOS 13.0, *)
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if task.delegate != nil {
            objc_setAssociatedObject(task, &ApproovProtectedSessionDelegate.asyncKey, true, .OBJC_ASSOCIATION_RETAIN)
        }
        (appDelegate as? URLSessionTaskDelegate)?.urlSession?(session, didCreateTask: task)
    }

    // decides about a proposal that was kept for the task
    private func settleProposal(for task: URLSessionTask, in session: URLSession) {
        guard let proposal = objc_getAssociatedObject(task, &ApproovProtectedSessionDelegate.proposalKey) as? ApproovCacheProposal else {
            return
        }
        objc_setAssociatedObject(task, &ApproovProtectedSessionDelegate.proposalKey, nil, .OBJC_ASSOCIATION_RETAIN)
        guard task.error == nil else {
            return
        }
        // URLSession does not ask for a task that has a completion handler, and such a task gives no response here
        if objc_getAssociatedObject(task, &ApproovProtectedSessionDelegate.responseKey) != nil {
            ApproovProtectedSessionDelegate.ask(proposal, for: task, in: session, sessionDelegate: appDelegate)
        } else {
            proposal.store(proposal.response)
        }
    }

    override func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        settleProposal(for: task, in: session)
        super.urlSession(session, task: task, didCompleteWithError: error)
    }

    override func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        settleProposal(for: task, in: session)
        let kept = objc_getAssociatedObject(task, &ApproovProtectedSessionDelegate.metricsKey) as? URLSessionTaskMetrics
        super.urlSession(session, task: task, didFinishCollecting: kept ?? metrics)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        objc_setAssociatedObject(dataTask, &ApproovProtectedSessionDelegate.responseKey, true, .OBJC_ASSOCIATION_RETAIN)
        let selector = #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:))
        if let delegate = appDelegate as? URLSessionDataDelegate, delegate.responds(to: selector) {
            delegate.urlSession?(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
        } else {
            completionHandler(.allow)
        }
    }
}
#endif
