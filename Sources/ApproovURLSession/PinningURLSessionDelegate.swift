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
import CommonCrypto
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

    // constants to provide the SPKI headers for the public key hashes
    struct Constants {
        static let rsa2048SPKIHeader:[UInt8] = [
            0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
            0x00, 0x03, 0x82, 0x01, 0x0f, 0x00
        ]
        static let rsa3072SPKIHeader:[UInt8] = [
            0x30, 0x82, 0x01, 0xa2, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
            0x00, 0x03, 0x82, 0x01, 0x8f, 0x00
        ]
        static let rsa4096SPKIHeader:[UInt8]  = [
            0x30, 0x82, 0x02, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
            0x00, 0x03, 0x82, 0x02, 0x0f, 0x00
        ]
        static let ecdsaSecp256r1SPKIHeader:[UInt8]  = [
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
            0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
        ]
        static let ecdsaSecp384r1SPKIHeader:[UInt8]  = [
            0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04,
            0x00, 0x22, 0x03, 0x62, 0x00
        ]
    }
    
    // the PKI queue to manage serial access to the PKI initialization
    private static let pkiQueue = DispatchQueue(label: "ApproovService.pki", qos: .userInitiated)
    
    // SPKI headers for both RSA and ECC
    private static var spkiHeaders = [String:[Int:Data]]()
    
    // Indicates if the SPKI headers have been initialized
    private static var isInitialized = false
    
    /**
     * Initialize the SPKI dictionary.
     */
    private static func initializeSPKI() {
        pkiQueue.sync {
            if !isInitialized {
                var rsaDict = [Int:Data]()
                rsaDict[2048] = Data(Constants.rsa2048SPKIHeader)
                rsaDict[3072] = Data(Constants.rsa3072SPKIHeader)
                rsaDict[4096] = Data(Constants.rsa4096SPKIHeader)
                var eccDict = [Int:Data]()
                eccDict[256] = Data(Constants.ecdsaSecp256r1SPKIHeader)
                eccDict[384] = Data(Constants.ecdsaSecp384r1SPKIHeader)
                spkiHeaders[kSecAttrKeyTypeRSA as String] = rsaDict
                spkiHeaders[kSecAttrKeyTypeECSECPrimeRandom as String] = eccDict
                isInitialized = true
            }
        }
    }
    
    /**
     * Initialize the delegate, providing it another optional user provided delegate.
     *
     * @param delegate is the optional user delegate
     */
    init(with delegate: URLSessionDelegate?) {
        PinningURLSessionDelegate.initializeSPKI()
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
        
        do {
            if let serverTrust = try shouldAcceptAuthenticationChallenge(challenge: challenge) {
                // the pinning check succeeded
                completionHandler(.useCredential, URLCredential.init(trust: serverTrust))
                return
            }
        } catch {
            ApproovService.log(.error, "ApproovService: urlSession error \(error.localizedDescription)")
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
        
        do {
            if let serverTrust = try shouldAcceptAuthenticationChallenge(challenge: challenge) {
                // the pinning check succeeded
                completionHandler(.useCredential, URLCredential.init(trust: serverTrust))
                return
            }
        } catch {
            ApproovService.log(.error, "ApproovService: urlSession error \(error.localizedDescription)")
        }
        PinningURLSessionDelegate.recordRefusal(for: task)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
    
    /**
     *  Tells the delegate that the task finished transferring data
     *  https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/1411610-urlsession
     */
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // the app does not know this task
        if ApproovURLSession.isPlaceholder(task) {
            return
        }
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
        if ApproovURLSession.isPlaceholder(task) {
            return
        }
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
        // this also comes while the session holds its lock to make the placeholders
        if ApproovURLSession.isPlaceholder(task) {
            return
        }
        (visible(session) as? ApproovURLSession)?.noteIdentifier(of: task)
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
    
    /**
     * Gets the Subject Public Key Info (SPKI) header depending on a public key's type and size.
     *
     * @param publlcKey is the public key of the certificate
     * @return the public key SPKI header, or nil if there was a problem
     */
    private func publicKeyInfoHeaderForKey(publicKey: SecKey) -> Data? {
        guard let publicKeyAttributes = SecKeyCopyAttributes(publicKey) else {
            return nil
        }
        if let keyType = (publicKeyAttributes as NSDictionary).value(forKey: kSecAttrKeyType as String) {
            if let keyLength = (publicKeyAttributes as NSDictionary).value(forKey: kSecAttrKeySizeInBits as String) {
                // find the header
                if let spkiHeader:Data = PinningURLSessionDelegate.spkiHeaders[keyType as! String]?[keyLength as! Int] {
                    return spkiHeader
                }
            }
        }
        return nil
    }
    
    /**
     * Gets a certificate's subject public key info (SPKI).
     *
     *@param certificate is the one being analyzed
     *@return certificate data with the appropriate SPKI header, or nil if there was a problem
     */
    private func publicKeyInfoOfCertificate(certificate: SecCertificate) -> Data? {
        guard let publicKey = SecCertificateCopyKey(certificate) else {
            return nil
        }
        
        // get the SPKI header depending on the public key's type and size
        guard var spkiData = publicKeyInfoHeaderForKey(publicKey: publicKey) else {
            return nil
        }
        
        // combine the public key header and the public key data to form the public key info
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            return nil
        }
        spkiData.append(publicKeyData as Data)
        return spkiData
    }
    
    /**
     * SHA256 of given input bytes.
     *
     * @param data is the input data
     * @return the hash data
     */
    private func sha256(data: Data) -> Data {
        var hash = [UInt8](repeating: 0,  count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }
    
    /**
     *  Evaluates a URLAuthenticationChallenge deciding if to proceed further.
     *
     *  @param  challenge is the  URLAuthenticationChallenge
     *  @return SecTrust?: valid SecTrust if authentication should proceed, nil otherwise
     */
    private func shouldAcceptAuthenticationChallenge(challenge: URLAuthenticationChallenge) throws -> SecTrust? {
        // Bypass-mode early return is now handled by the calling challenge handlers before
        // this method is invoked, so this point is only reached when Approov is enabled.

        // check we have a server trust, ignore any other challenges
        guard let serverTrust = challenge.protectionSpace.serverTrust else {
            return nil
        }
        
        // check the validity of the server cert
        if !SecTrustEvaluateWithError(serverTrust, nil) {
            throw ApproovError.pinningError(message: "Error during Certificate Trust Evaluation for host \(challenge.protectionSpace.host)")
        }
        
        // an excluded host relies on OS trust
        let host = challenge.protectionSpace.host
        if ApproovService.isExcludedConnection(host: host, port: challenge.protectionSpace.port) {
            ApproovService.log(.debug, "ApproovService: pin verification \(host) excluded")
            return serverTrust
        }

        // the connection relies on OS trust while the pins cannot be read
        guard let approovPins = ApproovPins.current() else {
            ApproovService.log(.error, "ApproovService: pin verification: pins cannot be read, so the connection to \(host) relies on OS trust")
            return serverTrust
        }

        // the pins for the host, looked up without regard to case or a trailing dot; a host that is not
        // listed is not pinned
        let wanted = ApproovService.normalisedHost(host)
        var listed = false
        var pinsForHost: [String] = []
        for (key, pins) in approovPins where key != "*" && ApproovService.normalisedHost(key) == wanted {
            listed = true
            pinsForHost.append(contentsOf: pins)
        }
        if !listed {
            ApproovService.log(.debug, "ApproovService: pin verification \(host) unpinned")
            return serverTrust
        }
        if pinsForHost.isEmpty {
            // no pins of its own, so the Managed Trust Roots apply, and with none of those either the
            // connection relies on OS trust
            pinsForHost = approovPins["*"] ?? []
            if pinsForHost.isEmpty {
                PinningURLSessionDelegate.warnOfOSTrust(host: wanted, pins: approovPins)
                return serverTrust
            }
        }

        // iterate over the certificate chain
        guard let certificates = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate] else {
            throw ApproovError.pinningError(message: "Error getting the certificate chain for host \(host)")
        }
        for serverCert in certificates {
            // get the subject public key info from the certificate
            if let publicKeyInfo = publicKeyInfoOfCertificate(certificate: serverCert) {
                // compute the SHA-256 hash of the public key info and base64 encode to create the pin value
                let publicKeyHash = sha256(data: publicKeyInfo)
                let publicKeyHashBase64 = String(data:publicKeyHash.base64EncodedData(), encoding: .utf8)
                
                // see if we have a match on a pin for this certificate in the chain
                for pin in pinsForHost {
                    if publicKeyHashBase64 == pin {
                        ApproovService.log(.debug, "ApproovService: matched pin \(pin) for \(host) from \(pinsForHost.count) pins")
                        return serverTrust
                    }
                }
            }
            else {
                ApproovService.log(.info, "ApproovService: skipping unsupported certificate type")
            }
        }
        
        // we return nil if no match in current set of pins from Approov SDK and certificate chain seen during the TLS handshake
        ApproovService.log(.error, "ApproovService: pin verification failed for \(host) with no match for \(pinsForHost.count) pins")
        return nil
    }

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

    // the refused connections of one underlying session: the value of refusalCount at the last refusal for each
    // normalised host and port, guarded by verdictLock
    private final class Refusals { var last: [String: Int] = [:] }

    // the number of connections that the pin check refused, and the hosts warned of OS trust for the current pin
    // set, guarded by verdictLock
    private static let verdictLock = NSLock()
    private static var refusalCount = 0
    private static var osTrustWarnings: Set<String> = []
    private static var osTrustPins: [String: [String]] = [:]

    // keys for what is noted on a task: the number of refusals when it started, and that its last request was sent
    private static var startKey: UInt8 = 0
    private static var sentKey: UInt8 = 0

    // key for the mark on a task whose own challenge the pin check refused
    private static var refusedKey: UInt8 = 0

    // key for the refused connections of a session, which its tasks have too
    private static var refusalsKey: UInt8 = 0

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

    // gets the refused connections of a session; the caller holds verdictLock
    private static func refusals(of session: URLSession) -> Refusals {
        if let refusals = objc_getAssociatedObject(session, &refusalsKey) as? Refusals {
            return refusals
        }
        let refusals = Refusals()
        objc_setAssociatedObject(session, &refusalsKey, refusals, .OBJC_ASSOCIATION_RETAIN)
        return refusals
    }

    private static func connectionKey(host: String, port: Int) -> String {
        return "\(ApproovService.normalisedHost(host)):\(port)"
    }

    /**
     * Notes the underlying session of a task, because only a connection of that session can be its own.
     *
     * @param session is the underlying session that made the task
     * @param task is the task
     */
    static func noteSession(_ session: URLSession, of task: URLSessionTask) {
        verdictLock.lock()
        let refusals = refusals(of: session)
        verdictLock.unlock()
        objc_setAssociatedObject(ApproovSessionTaskObserver.observableTask(for: task) ?? task, &refusalsKey, refusals, .OBJC_ASSOCIATION_RETAIN)
    }

    /**
     * Records that the pin check refused a connection, so that the cancellation of a task that waited for it
     * can be reported as an untrusted certificate. The challenge does not tell which tasks waited.
     *
     * @param session is the underlying session of the connection
     * @param host is the host of the connection
     * @param port is the port of the connection
     */
    static func recordRefusal(in session: URLSession, host: String, port: Int) {
        verdictLock.lock()
        defer { verdictLock.unlock() }
        refusalCount += 1
        refusals(of: session).last[connectionKey(host: host, port: port)] = refusalCount
    }

    /**
     * Records that the pin check refused the connection of one task, which the challenge named.
     *
     * @param task is the task
     */
    static func recordRefusal(for task: URLSessionTask) {
        objc_setAssociatedObject(task, &refusedKey, true, .OBJC_ASSOCIATION_RETAIN)
    }

    /**
     * Notes that a task starts to send its request, because only a connection that is refused later can be its own.
     *
     * @param task is the task
     */
    static func noteStart(of task: URLSessionTask) {
        verdictLock.lock()
        let count = refusalCount
        verdictLock.unlock()
        objc_setAssociatedObject(task, &startKey, count, .OBJC_ASSOCIATION_RETAIN)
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

    // logs once per host and pin set that a listed host with no pins and no Managed Trust Roots relies on
    // OS trust, naming the host and never a pin
    private static func warnOfOSTrust(host: String, pins: [String: [String]]) {
        verdictLock.lock()
        if osTrustPins != pins {
            osTrustPins = pins
            osTrustWarnings.removeAll()
        }
        let first = osTrustWarnings.insert(host).inserted
        verdictLock.unlock()
        if first {
            ApproovService.log(.warning, "ApproovService: pin verification \(host) has no pins and no Managed Trust Roots, so its connections rely on OS trust")
        }
    }

    /**
     * Restates the cancellation of a task whose connection the pin check refused as
     * NSURLErrorServerCertificateUntrusted, so the app does not read it as its own cancellation. The
     * cancellation is kept as the underlying error, and any other error passes through unchanged. URLSession
     * gives the same error if the app cancels the task. So the refusal must be for the task itself, or for its
     * session, host and port after its start, and the task must not have sent its last request.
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
        // a task whose request was never ready has no connection
        guard let task, let start = objc_getAssociatedObject(task, &startKey) as? Int,
              let refusals = objc_getAssociatedObject(task, &refusalsKey) as? Refusals,
              objc_getAssociatedObject(task, &sentKey) as? Bool != true else {
            return error
        }
        verdictLock.lock()
        let refusal = refusals.last[connectionKey(host: host, port: failingURL?.port ?? 443)] ?? 0
        verdictLock.unlock()
        guard refusal > start || objc_getAssociatedObject(task, &refusedKey) != nil else {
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

    // forgets the verdicts and warnings, for tests
    static func resetForTesting() {
        verdictLock.lock()
        osTrustWarnings.removeAll()
        osTrustPins = [:]
        verdictLock.unlock()
    }
}
