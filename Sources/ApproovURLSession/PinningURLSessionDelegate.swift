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
import os.log

// Delegate class implementing all available URLSessionDelegate types and implementing Approov dynamic pinning
class PinningURLSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, URLSessionDownloadDelegate {
    
    // any optional further delegate provided
    var optionalURLDelegate: URLSessionDelegate?

    // the session that the app created, which its delegate sees in place of the underlying ones; it is kept
    // until that session is invalid, as URLSession keeps its delegate, and is guarded by appSessionLock
    private var appSession: ApproovURLSession?
    private let appSessionLock = NSLock()

    func setAppSession(_ session: ApproovURLSession?) {
        appSessionLock.lock()
        let previous = appSession
        appSession = session
        appSessionLock.unlock()
        // released outside the lock
        _ = previous
    }

    // the session to give to the delegate of the app for a callback of an underlying session
    private func visible(_ session: URLSession) -> URLSession {
        appSessionLock.lock()
        defer { appSessionLock.unlock() }
        return appSession ?? session
    }
    
    // the tasks that the package could not process, whose error the app got from fail; guarded by unprocessedLock
    private struct TaskKey: Hashable { let session: ObjectIdentifier; let identifier: Int }
    private var unprocessed: Set<TaskKey> = []
    private let unprocessedLock = NSLock()

    /**
     * Gives the delegate of the app the error of a task that the package cannot process, on the delegate queue.
     * The task can hide the one that URLSession knows, so the completion that URLSession gives for that one is
     * recognized by its identifier, and does not reach the delegate.
     *
     * @param task is the task that the app has
     * @param session is the underlying session that made it
     * @param error is the error for the app
     */
    func fail(_ task: URLSessionTask, in session: URLSession, with error: Error) {
        unprocessedLock.lock()
        unprocessed.insert(TaskKey(session: ObjectIdentifier(session), identifier: task.taskIdentifier))
        unprocessedLock.unlock()
        session.delegateQueue.addOperation {
            (self.optionalURLDelegate as? URLSessionTaskDelegate)?.urlSession?(self.visible(session), task: task, didCompleteWithError: error)
        }
    }

    // tells if fail gave the error of a task, and forgets the task
    private func takeUnprocessed(_ task: URLSessionTask, in session: URLSession) -> Bool {
        unprocessedLock.lock()
        defer { unprocessedLock.unlock() }
        return unprocessed.remove(TaskKey(session: ObjectIdentifier(session), identifier: task.taskIdentifier)) != nil
    }

    /**
     * Initialize the delegate, providing it another optional user provided delegate.
     *
     * @param delegate is the optional user delegate
     */
    init(with delegate: URLSessionDelegate?) {
        self.optionalURLDelegate = delegate
    }

    // MARK: URLSessionDelegate
    
    /**
     *  URLSessionDelegate
     *  A protocol that defines methods that URL session instances call on their delegates to handle session-level events,
     *  like session life cycle changes
     *  https://developer.apple.com/documentation/foundation/urlsessiondelegate
     */
    
    /**
     *  Tells the URL session that the session has been invalidated
     *  https://developer.apple.com/documentation/foundation/urlsessiondelegate/1407776-urlsession
     */
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        guard let appSession = visible(session) as? ApproovURLSession else {
            optionalURLDelegate?.urlSession?(session, didBecomeInvalidWithError: error)
            return
        }
        // the app sees one session, which ends with the last underlying one
        guard appSession.underlyingSessionEnded(session) else {
            return
        }
        optionalURLDelegate?.urlSession?(appSession, didBecomeInvalidWithError: error)
        setAppSession(nil)
    }
    
    /**
     *  Tells the delegate that all messages enqueued for a session have been delivered
     *  https://developer.apple.com/documentation/foundation/urlsessiondelegate/1617185-urlsessiondidfinishevents
     */
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        optionalURLDelegate?.urlSessionDidFinishEvents?(forBackgroundURLSession: visible(session))
    }
    
    /**
     *  Requests credentials from the delegate in response to a session-level authentication request from the remote server
     *  https://developer.apple.com/documentation/foundation/urlsessiondelegate/1409308-urlsession
     */
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if !challenge.protectionSpace.authenticationMethod.isEqual(NSURLAuthenticationMethodServerTrust) {
            if let userDelegate = optionalURLDelegate,
               userDelegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))) {
                // delegate any challenge that is not to do with pinning
                userDelegate.urlSession?(visible(session), didReceive: challenge, completionHandler: completionHandler)
            } else {
                // We only handle server trust challenges. For all other challenge types (e.g. HTTP
                // Basic Auth, client certificates) we have no credential to offer, so we ask the OS
                // to apply its default handling rather than supplying a nil credential with
                // .useCredential (which is undefined behaviour per Apple's documentation).
                completionHandler(.performDefaultHandling, nil)
            }
            return // return after handling non-pinning challenge
        }
        
        // we have a server trust challenge
        // In bypass mode (empty-config initialization) skip dynamic pinning, but still require the OS
        // to perform standard certificate chain validation. Returning the raw SecTrust with
        // .useCredential without evaluating it can silently accept untrusted certificates on some
        // iOS versions. .performDefaultHandling delegates full trust evaluation to the OS.
        if !ApproovService.isApproovEnabled() {
            if let userDelegate = optionalURLDelegate,
               userDelegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))) {
                userDelegate.urlSession?(visible(session), didReceive: challenge, completionHandler: completionHandler)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }
        
        if let serverTrust = ApproovConnectionCheck.acceptedTrust(of: challenge.protectionSpace) {
            // the pinning check succeeded
            completionHandler(.useCredential, URLCredential.init(trust: serverTrust))
            return
        }
        PinningURLSessionDelegate.recordRefusal(in: session, host: challenge.protectionSpace.host, port: challenge.protectionSpace.port)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
    
    // MARK: URLSessionTaskDelegate
    
    /**
     *  URLSessionTaskDelegate
     *  A protocol that defines methods that URL session instances call on their delegates to handle task-level events
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate
     */
    
    /**
     *  Requests credentials from the delegate in response to an authentication request from the remote server
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1411595-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if !challenge.protectionSpace.authenticationMethod.isEqual(NSURLAuthenticationMethodServerTrust) {
            if let taskDelegate = optionalURLDelegate as? URLSessionTaskDelegate,
               taskDelegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))) {
                // delegate any challenge that is not to do with pinning
                taskDelegate.urlSession?(visible(session), task: task, didReceive: challenge, completionHandler: completionHandler)
            } else if let userDelegate = optionalURLDelegate,
                      userDelegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))) {
                // fall back to session-level delegate handling if provided
                userDelegate.urlSession?(visible(session), didReceive: challenge, completionHandler: completionHandler)
            } else {
                // We only handle server trust challenges. For all other challenge types (e.g. HTTP
                // Basic Auth, client certificates) we have no credential to offer, so we ask the OS
                // to apply its default handling rather than supplying a nil credential with
                // .useCredential (which is undefined behaviour per Apple's documentation).
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }
        
        // we have a server trust challenge
        // In bypass mode (empty-config initialization) skip dynamic pinning but preserve OS-level
        // certificate trust validation. See session-level handler for full rationale.
        if !ApproovService.isApproovEnabled() {
            if let taskDelegate = optionalURLDelegate as? URLSessionTaskDelegate,
               taskDelegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))) {
                taskDelegate.urlSession?(visible(session), task: task, didReceive: challenge, completionHandler: completionHandler)
            } else if let userDelegate = optionalURLDelegate,
                      userDelegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))) {
                userDelegate.urlSession?(visible(session), didReceive: challenge, completionHandler: completionHandler)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }
        
        if let serverTrust = ApproovConnectionCheck.acceptedTrust(of: challenge.protectionSpace) {
            // the pinning check succeeded
            completionHandler(.useCredential, URLCredential.init(trust: serverTrust))
            return
        }
        PinningURLSessionDelegate.recordRefusal(for: task, host: challenge.protectionSpace.host, port: challenge.protectionSpace.port)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
    
    /**
     *  Tells the delegate that the task finished transferring data
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1411610-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // the app already got the error of a task that the package could not process
        if takeUnprocessed(task, in: session) {
            return
        }
        // a task the package failed reports the error it was failed with, not its cancellation
        let delivered = ApproovSessionTaskObserver.takeFailure(for: task) ?? PinningURLSessionDelegate.pinningError(replacing: error, of: task)
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate {
            delegate.urlSession?(visible(session), task: task, didCompleteWithError: delivered)
        }
    }
    
    /**
     *  Tells the delegate that the remote server requested an HTTP redirect
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1411626-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // the package does not process a WebSocket task
        if task is URLSessionWebSocketTask {
            forwardRedirect(session, task: task, response: response, request: request, completionHandler: completionHandler)
            return
        }
        // the target of a resumed download gets no protection
        if let names = PinningURLSessionDelegate.resumedHeaderNames(of: task) {
            forwardRedirect(session, task: task, response: response, request: ApproovService.removingAddedHeaders(request, names: names),
                            completionHandler: completionHandler)
            return
        }
        // the target is a new request, which the delegate of the app gets as if the app wrote it, and the
        // package then processes the one that the delegate returns
        let record = ApproovService.protectionRecord(of: task.currentRequest) ?? ApproovService.protectionRecord(of: request)
        let followUp = ApproovService.redirectRequest(request, record: record, sessionConfig: session.configuration,
                                                      isUpload: task is URLSessionUploadTask)
        let protect: (URLRequest?) -> Void = { next in
            guard let next, ApproovService.isApproovEnabled() else {
                completionHandler(next)
                return
            }
            // the server writes the URL of a target, so its values are looked up as secure strings only if it
            // is the URL that the app wrote
            let appURL = task.originalRequest.flatMap { ApproovService.stripProtection($0).url }
            let substitutesQuery = appURL != nil && next.url?.absoluteString == appURL?.absoluteString
            // the token fetch may take a while, so it is not made on the delegate queue
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    completionHandler(try ApproovService.process(next, sessionConfig: session.configuration,
                                                                 substitutesQuery: substitutesQuery,
                                                                 digestsBody: !(task is URLSessionUploadTask),
                                                                 isCancelled: { ApproovSessionTaskObserver.isCancelled(task) }))
                } catch {
                    // the redirect fails the request, which reports the error rather than its cancellation
                    // or the redirect response: a completion handler or async caller gets it in their place,
                    // on the session's delegate queue
                    ApproovSessionTaskObserver.fail(task, with: error)
                    completionHandler(nil)
                    task.cancel()
                }
            }
        }
        forwardRedirect(session, task: task, response: response, request: followUp, completionHandler: protect)
    }

    // asks the delegate of the app about a redirect, or follows it if the delegate does not decide redirects
    private func forwardRedirect(_ session: URLSession, task: URLSessionTask, response: HTTPURLResponse, request: URLRequest,
                                 completionHandler: @escaping (URLRequest?) -> Void) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate,
           delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))) {
            delegate.urlSession?(visible(session), task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
        } else {
            completionHandler(request)
        }
    }
    
    /**
     *  Tells the delegate when a task requires a new request body stream to send to the remote server
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1410001-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate,
           delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:needNewBodyStream:))) {
            delegate.urlSession?(visible(session), task: task, needNewBodyStream: completionHandler)
        } else {
            // No delegate implementation, so there is no replacement stream to offer. The handler
            // must still be called or the task never finishes.
            completionHandler(nil)
        }
    }
    
    /**
     *  Periodically informs the delegate of the progress of sending body content to the server
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1408299-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate {
            delegate.urlSession?(visible(session), task: task, didSendBodyData: bytesSent, totalBytesSent: totalBytesSent, totalBytesExpectedToSend: totalBytesExpectedToSend)
        }
    }
    
    /**
     *  Tells the delegate that a delayed URL session task will now begin loading
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/2873415-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, willBeginDelayedRequest request: URLRequest, completionHandler: @escaping (URLSession.DelayedRequestDisposition, URLRequest?) -> Void) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate,
           delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:willBeginDelayedRequest:completionHandler:))) {
            delegate.urlSession?(visible(session), task:task, willBeginDelayedRequest: request, completionHandler: completionHandler)
        } else {
            completionHandler(URLSession.DelayedRequestDisposition.continueLoading, request)
        }
    }
    
    /**
     *  Tells the delegate that the session finished collecting metrics for the task
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1643148-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        PinningURLSessionDelegate.noteMetrics(metrics, of: task)
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate {
            delegate.urlSession?(visible(session), task: task, didFinishCollecting: metrics)
        }
    }
    
    /**
     *  Tells the delegate that the task is waiting until suitable connectivity is available before beginning the network load
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/2908819-urlsession
     */
    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate {
            delegate.urlSession?(visible(session), taskIsWaitingForConnectivity: task)
        }
    }

    /**
     *  Tells the delegate that a new task was created
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/3929682-urlsession
     */
    @available(iOS 16.0, watchOS 9.0, *)
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate {
            delegate.urlSession?(visible(session), didCreateTask: task)
        }
    }
    
    /**
     *  Tells the delegate that a task received an informational response
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/4165504-urlsession
     */
    @available(iOS 17.0, macOS 14.0, watchOS 10.0, *)
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceiveInformationalResponse response: HTTPURLResponse) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate {
            delegate.urlSession?(visible(session), task: task, didReceiveInformationalResponse: response)
        }
    }
    
    /**
     *  Tells the delegate that a task received an informational response
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/4165504-urlsession
     */
    @available(iOS 17.0, macOS 14.0, watchOS 10.0, *)
    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStreamFrom offset: Int64, completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        if let delegate = optionalURLDelegate as? URLSessionTaskDelegate,
           delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:needNewBodyStreamFrom:completionHandler:))) {
            delegate.urlSession?(visible(session), task: task, needNewBodyStreamFrom: offset, completionHandler: completionHandler)
        } else {
            // As above: no implementation means no stream to offer, but the handler must be called.
            completionHandler(nil)
        }
    }
    
    // MARK: URLSessionDataDelegate
    
    /**
     *  URLSessionDataDelegate
     *  A protocol that defines methods that URL session instances call on their delegates to handle task-level events
     *  specific to data and upload tasks
     *  https://developer.apple.com/documentation/foundation/urlsessiondatadelegate
     */
    
    /**
     *  Tells the delegate that the data task received the initial reply (headers) from the server
     *  https://developer.apple.com/documentation/foundation/urlsessiondatadelegate/1410027-urlsession
     */
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        if let delegate = optionalURLDelegate as? URLSessionDataDelegate,
           delegate.responds(to: #selector(URLSessionDataDelegate.urlSession(_:dataTask:didReceive:completionHandler:))) {
            delegate.urlSession?(visible(session), dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
        } else {
            completionHandler(URLSession.ResponseDisposition.allow)
        }
    }
    
    /**
     *  Tells the delegate that the data task was changed to a download task
     *  https://developer.apple.com/documentation/foundation/urlsessiondatadelegate/1409936-urlsession
     */
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask) {
        if let delegate = optionalURLDelegate as? URLSessionDataDelegate {
            delegate.urlSession?(visible(session), dataTask: dataTask, didBecome: downloadTask)
        }
    }
    
    /**
     *  Tells the delegate that the data task was changed to a stream task
     *  https://developer.apple.com/documentation/foundation/urlsessiondatadelegate/1411648-urlsession
     */
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome streamTask: URLSessionStreamTask) {
        if let delegate = optionalURLDelegate as? URLSessionDataDelegate {
            delegate.urlSession?(visible(session), dataTask: dataTask, didBecome: streamTask)
        }
    }
    
    /**
     *  Tells the delegate that the data task has received some of the expected data
     *  https://developer.apple.com/documentation/foundation/urlsessiondatadelegate/1411528-urlsession
     */
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let delegate = optionalURLDelegate as? URLSessionDataDelegate {
            delegate.urlSession?(visible(session),dataTask: dataTask, didReceive: data)
        }
    }
    
    /**
     *  Asks the delegate whether the data (or upload) task should store the response in the cache
     *  https://developer.apple.com/documentation/foundation/urlsessiondatadelegate/1411612-urlsession
     */
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse proposedResponse: CachedURLResponse, completionHandler: @escaping (CachedURLResponse?) -> Void) {
        if let delegate = optionalURLDelegate as? URLSessionDataDelegate,
           delegate.responds(to: #selector(URLSessionDataDelegate.urlSession(_:dataTask:willCacheResponse:completionHandler:))) {
            delegate.urlSession?(visible(session), dataTask: dataTask, willCacheResponse: proposedResponse, completionHandler: completionHandler)
        } else {
            completionHandler(proposedResponse)
        }
    }
    
    // MARK: URLSessionDownloadDelegate
    
    /**
     *  A protocol that defines methods that URL session instances call on their delegates to handle
     *  task-level events specific to download tasks
     *  https://developer.apple.com/documentation/foundation/urlsessiondownloaddelegate
     */
    
    /**
     *  Tells the delegate that a download task has finished downloading
     *  https://developer.apple.com/documentation/foundation/urlsessiondownloaddelegate/1411575-urlsession
     */
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let delegate = optionalURLDelegate as? URLSessionDownloadDelegate {
            delegate.urlSession(visible(session), downloadTask: downloadTask, didFinishDownloadingTo: location)
        }
    }
    
    /**
     *  Tells the delegate that the download task has resumed downloading
     *  https://developer.apple.com/documentation/foundation/urlsessiondownloaddelegate/1408142-urlsession
     */
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset: Int64, expectedTotalBytes: Int64) {
        if let delegate = optionalURLDelegate as? URLSessionDownloadDelegate {
            delegate.urlSession?(visible(session), downloadTask: downloadTask, didResumeAtOffset: didResumeAtOffset, expectedTotalBytes: expectedTotalBytes)
        }
    }
    
    /**
     *  Periodically informs the delegate about the download’s progress
     *  https://developer.apple.com/documentation/foundation/urlsessiondownloaddelegate/1409408-urlsession
     */
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let delegate = optionalURLDelegate as? URLSessionDownloadDelegate {
            delegate.urlSession?(visible(session), downloadTask: downloadTask, didWriteData: didWriteData, totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
        }
    }
    
    
    
    // MARK: Utilities
    
    // MARK: URLSessionWebSocketDelegate

    /**
     *  Tells the delegate that the WebSocket task successfully negotiated the handshake with the endpoint
     *  https://developer.apple.com/documentation/foundation/urlsessionwebsocketdelegate/3197570-urlsession
     */
    @objc(URLSession:webSocketTask:didOpenWithProtocol:)
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        if let delegate = optionalURLDelegate as? URLSessionWebSocketDelegate {
            delegate.urlSession?(visible(session), webSocketTask: webSocketTask, didOpenWithProtocol: `protocol`)
        }
    }

    /**
     *  Tells the delegate that the WebSocket task received a close frame from the server endpoint
     *  https://developer.apple.com/documentation/foundation/urlsessionwebsocketdelegate/3197569-urlsession
     */
    @objc(URLSession:webSocketTask:didCloseWithCode:reason:)
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if let delegate = optionalURLDelegate as? URLSessionWebSocketDelegate {
            delegate.urlSession?(visible(session), webSocketTask: webSocketTask, didCloseWith: closeCode, reason: reason)
        }
    }

    // guards the tasks of each underlying session
    private static let verdictLock = NSLock()

    // keys for what is noted on a task: the refused connection that it waited for, and that its last request was sent
    private static var refusedKey: UInt8 = 0
    private static var sentKey: UInt8 = 0

    // key for the tasks of an underlying session, which are not kept alive
    private static var tasksKey: UInt8 = 0

    // key for the header names on a download from resume data
    private static var resumedKey: UInt8 = 0

    /**
     * Marks a download from resume data with the names of the headers that the package set on its request. That
     * data keeps the record of the request, so the names are those of the time when the package protected it.
     *
     * @param task is the task that resumes the download
     */
    static func noteResumedDownload(_ task: URLSessionTask) {
        let names = [task.originalRequest, task.currentRequest].flatMap { ApproovService.protectedHeaderNames(of: $0) }
        objc_setAssociatedObject(ApproovSessionTaskObserver.observableTask(for: task) ?? task, &resumedKey, names, .OBJC_ASSOCIATION_RETAIN)
    }

    // the names from noteResumedDownload, or nil if the task is not a download from resume data
    private static func resumedHeaderNames(of task: URLSessionTask) -> [String]? {
        return objc_getAssociatedObject(task, &resumedKey) as? [String]
    }

    private static func connectionKey(host: String, port: Int) -> String {
        return "\(ApproovService.normalisedHost(host)):\(port)"
    }

    /**
     * Notes a new task of an underlying session, so that a refused connection can be matched to the tasks that
     * wait for it.
     *
     * @param task is the task
     * @param session is the underlying session that made the task
     */
    static func noteTask(_ task: URLSessionTask, in session: URLSession) {
        verdictLock.lock()
        defer { verdictLock.unlock() }
        let tasks = objc_getAssociatedObject(session, &tasksKey) as? NSHashTable<URLSessionTask> ?? .weakObjects()
        tasks.add(ApproovSessionTaskObserver.observableTask(for: task) ?? task)
        objc_setAssociatedObject(session, &tasksKey, tasks, .OBJC_ASSOCIATION_RETAIN)
    }

    /**
     * Records that the pin check refused a connection. Each task that can wait for it is marked, so that its
     * cancellation can be reported as an untrusted certificate. A task that the app cancelled before, or whose
     * request is not ready, is not marked. A suspended task is marked, because URLSession ends it too when its
     * connection is refused. The challenge does not tell which tasks wait, so a marked task that the app cancels
     * later can report an untrusted certificate too.
     *
     * @param session is the underlying session of the connection
     * @param host is the host of the connection
     * @param port is the port of the connection
     */
    static func recordRefusal(in session: URLSession, host: String, port: Int) {
        verdictLock.lock()
        let tasks = (objc_getAssociatedObject(session, &tasksKey) as? NSHashTable<URLSessionTask>)?.allObjects ?? []
        verdictLock.unlock()
        let refused = connectionKey(host: host, port: port)
        for task in tasks where !ApproovSessionTaskObserver.isCancelled(task) && ApproovURLSession.taskObserver.isReady(task) {
            if let url = task.currentRequest?.url, let host = url.host, connectionKey(host: host, port: url.port ?? 443) == refused {
                recordRefusal(for: task, host: host, port: port)
            }
        }
    }

    /**
     * Records that the pin check refused the connection of one task.
     *
     * @param task is the task
     * @param host is the host of the connection
     * @param port is the port of the connection
     */
    static func recordRefusal(for task: URLSessionTask, host: String, port: Int) {
        objc_setAssociatedObject(task, &refusedKey, connectionKey(host: host, port: port), .OBJC_ASSOCIATION_RETAIN)
    }

    /**
     * Notes if the last request of a task was sent, because then its connection was accepted. URLSession gives
     * the metrics before the completion of the task.
     *
     * @param metrics are the metrics of the task
     * @param task is the task
     */
    static func noteMetrics(_ metrics: URLSessionTaskMetrics, of task: URLSessionTask) {
        let isSent = metrics.transactionMetrics.last?.requestStartDate != nil
        objc_setAssociatedObject(task, &sentKey, isSent, .OBJC_ASSOCIATION_RETAIN)
    }

    /**
     * Restates the cancellation of a task whose connection the pin check refused as
     * NSURLErrorServerCertificateUntrusted, so the app does not read it as its own cancellation. The
     * cancellation is kept as the underlying error, and any other error passes through unchanged. URLSession
     * gives the same error if the app cancels the task. So the task must be marked by recordRefusal, and it must
     * not have sent its last request.
     *
     * @param error is the error the task completed with
     * @param task is the task
     * @return the error to report to the app
     */
    static func pinningError(replacing error: Error?, of task: URLSessionTask?) -> Error? {
        guard let cancelled = error as NSError?, cancelled.domain == NSURLErrorDomain,
              cancelled.code == NSURLErrorCancelled else {
            return error
        }
        let failingURL = (cancelled.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (cancelled.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap { URL(string: $0) }
        guard let host = failingURL?.host else {
            return error
        }
        guard let task, objc_getAssociatedObject(task, &sentKey) as? Bool != true,
              objc_getAssociatedObject(task, &refusedKey) as? String == connectionKey(host: host, port: failingURL?.port ?? 443) else {
            return error
        }
        var info: [String: Any] = [NSLocalizedDescriptionKey: "Approov pinning: certificate not trusted for \(host)",
                                   NSUnderlyingErrorKey: cancelled]
        if let failingURL {
            info[NSURLErrorFailingURLErrorKey] = failingURL
            info[NSURLErrorFailingURLStringErrorKey] = failingURL.absoluteString
        }
        return NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted, userInfo: info)
    }

}
