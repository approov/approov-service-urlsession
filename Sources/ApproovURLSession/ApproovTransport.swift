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

/// Gets what happens to a request that the transport sent. The calls come one at a time and in order. A call
/// with an answer waits for it, and the answer can come from any thread.
protocol ApproovExchangeHandler: AnyObject {
    /// Tells if the app cancelled the task, or if the task ended. It can be read from any thread.
    var isCancelled: Bool { get }
    /// The server redirects the request. The answer is the request to send next, or nil to keep the redirect response.
    func exchangeRedirected(response: HTTPURLResponse, to request: URLRequest, answer: @escaping (URLRequest?) -> Void)
    /// The server or the connection asks for a credential. It is a server trust challenge only while Approov protection is off.
    func exchangeChallenged(_ challenge: URLAuthenticationChallenge,
                            answer: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)
    /// The body stream must be sent again from its start.
    func exchangeNeedsNewBody(answer: @escaping (InputStream?) -> Void)
    func exchangeSent(bytes: Int64, total: Int64, expected: Int64)
    func exchangeIsWaitingForConnectivity()
    func exchangeReceived(informational response: HTTPURLResponse)
    func exchangeReceived(response: URLResponse, isCacheable: Bool)
    func exchangeReceived(data: Data)
    /// Tells if the handler decides what is put in the cache.
    var asksAboutCache: Bool { get }

    /// The response can be put in the cache. The exchange does not wait for a later decision.
    func exchangeWillCache(_ proposal: ApproovCacheProposal) -> ApproovCacheDecision
    func exchangeCollected(metrics: URLSessionTaskMetrics)
    /// The last call, with nil if the exchange is complete.
    func exchangeEnded(error: Error?)
}

/// A response that can be put in the cache.
struct ApproovCacheProposal {
    let response: CachedURLResponse
    /// Puts a response in the cache, for a decision that comes later.
    let store: (CachedURLResponse) -> Void
}

/// The decision about a response that can be put in the cache.
enum ApproovCacheDecision {
    case store
    case drop
    /// The handler calls the function of the proposal later, or never.
    case later
}

/// One request that the transport sent, with its redirects.
protocol ApproovExchange: AnyObject {
    /// Stops the exchange. The handler gets no more calls.
    func cancel()
    /// Stops the transfer until resume is called.
    func suspend()
    func resume()
}

/// Sends finished requests, and checks each connection against the pins. This is the only code that knows that
/// a URLSession does it.
final class ApproovTransport: NSObject {
    // URLSession checks a connection only when it opens, so a change of the pins needs a new URLSession for
    // later requests. The lock is held while a task is created, so that its session is not invalid.
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private var session: URLSession?
    private var connectionGeneration = 0
    private var isEnded = false

    // one queue for all the sessions, so that the calls for a request are in order
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "ApproovService.transport"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private let cacheQuestion = CacheQuestion()

    /// Creates a transport that uses the configuration of the app.
    init(configuration: URLSessionConfiguration) {
        self.configuration = configuration
    }

    /**
     * Sends a finished request.
     *
     * @param request is the request
     * @param isUpload is true for a request of an upload task, whose handler gives the body as a stream
     * @param priority is the priority of the task of the app
     * @param handler gets what happens to the request
     * @return the exchange, or nil if the transport has ended
     */
    func send(_ request: URLRequest, isUpload: Bool, priority: Float, handler: ApproovExchangeHandler) -> ApproovExchange? {
        lock.lock()
        guard !isEnded else {
            lock.unlock()
            return nil
        }
        let session = lockedCurrentSession()
        // URLSession adds the headers for uploads that can continue only to the request of an upload task
        let task = isUpload ? session.uploadTask(withStreamedRequest: request) : session.dataTask(with: request)
        lock.unlock()
        task.priority = priority
        let exchange = URLSessionExchange(task: task, handler: handler)
        URLSessionExchange.attach(exchange, to: task)
        if handler.asksAboutCache {
            task.delegate = cacheQuestion
        }
        task.resume()
        return exchange
    }

    /// The session for a new request.
    var currentSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        return lockedCurrentSession()
    }

    // the caller holds the lock
    private func lockedCurrentSession() -> URLSession {
        let generation = ApproovPins.connectionGeneration
        if let session, generation == connectionGeneration {
            return session
        }
        if let session {
            // its tasks complete
            session.finishTasksAndInvalidate()
            ApproovService.log(.debug, "ApproovService: later requests use new connections")
        }
        // the cookies, credentials and cache are objects that the configuration refers to, so they stay
        let next = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        session = next
        connectionGeneration = generation
        return next
    }

    // Tells if URLSession puts a response in the cache. The response has a storage policy, and the outer session sets
    // it when it gets the response. That replaces the decision of the transport, so it must be the same decision.
    private static func isCacheable(_ response: URLResponse, to request: URLRequest?) -> Bool {
        guard let response = response as? HTTPURLResponse, [200, 203, 301, 304, 308, 404, 410].contains(response.statusCode),
              request?.httpMethod != "PUT" else {
            return false
        }
        let ofResponse = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        let ofRequest = request?.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        return !ofResponse.contains("no-store") && !ofRequest.contains("no-store") && !ofRequest.contains("no-cache")
    }

    /// Ends the transport. Its requests are cancelled, and it sends no more.
    func end() {
        lock.lock()
        let last = session
        session = nil
        isEnded = true
        lock.unlock()
        last?.invalidateAndCancel()
    }
}

// a data task of the transport
private final class URLSessionExchange: ApproovExchange {
    private static var key: UInt8 = 0
    private let task: URLSessionDataTask
    private let lock = NSLock()
    private var currentHandler: ApproovExchangeHandler?

    // set on the queue of the transport when the connection check refuses the connection of this task
    var isRefused = false

    init(task: URLSessionDataTask, handler: ApproovExchangeHandler) {
        self.task = task
        self.currentHandler = handler
    }

    // the handler, or nil after the exchange was cancelled or has ended
    var handler: ApproovExchangeHandler? {
        lock.lock()
        defer { lock.unlock() }
        return currentHandler
    }

    // each task keeps its exchange until it ends
    static func attach(_ exchange: URLSessionExchange?, to task: URLSessionTask) {
        objc_setAssociatedObject(task, &key, exchange, .OBJC_ASSOCIATION_RETAIN)
    }

    static func of(_ task: URLSessionTask) -> URLSessionExchange? {
        return objc_getAssociatedObject(task, &key) as? URLSessionExchange
    }

    // takes the handler for its last call
    func end() -> ApproovExchangeHandler? {
        lock.lock()
        defer { lock.unlock() }
        let last = currentHandler
        currentHandler = nil
        return last
    }

    func cancel() {
        _ = end()
        task.cancel()
    }

    func suspend() { task.suspend() }

    func resume() { task.resume() }
}

// The delegate of a task whose answer can only go into the cache after a question. For any other task, URLSession puts
// the answer into the cache itself.
private final class CacheQuestion: NSObject, URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {
        let cache = session.configuration.urlCache
        let request = dataTask.currentRequest
        let proposal = ApproovCacheProposal(response: proposedResponse) { response in
            // a cache gives the answer to a HEAD also for a later GET, so it is not stored
            if let request, request.httpMethod != "HEAD" { cache?.storeCachedResponse(response, for: request) }
        }
        let isStored = URLSessionExchange.of(dataTask)?.handler?.exchangeWillCache(proposal) == .store
        completionHandler(isStored ? proposedResponse : nil)
    }
}

// The session-level challenge method is not here on purpose. URLSession then gives each challenge of a connection
// to the method for a task, so a refused connection belongs to one task.
extension ApproovTransport: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let exchange = URLSessionExchange.of(task)
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust && ApproovService.isApproovEnabled() {
            if let trust = ApproovConnectionCheck.acceptedTrust(of: space) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                exchange?.isRefused = true
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        guard let handler = exchange?.handler else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        handler.exchangeChallenged(challenge, answer: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let handler = URLSessionExchange.of(task)?.handler else {
            completionHandler(nil)
            return
        }
        handler.exchangeRedirected(response: response, to: request, answer: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        guard let handler = URLSessionExchange.of(task)?.handler else {
            completionHandler(nil)
            return
        }
        handler.exchangeNeedsNewBody(answer: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        URLSessionExchange.of(task)?.handler?.exchangeSent(bytes: bytesSent, total: totalBytesSent, expected: totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        URLSessionExchange.of(task)?.handler?.exchangeIsWaitingForConnectivity()
    }

    @available(iOS 17.0, macOS 14.0, *)
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceiveInformationalResponse response: HTTPURLResponse) {
        URLSessionExchange.of(task)?.handler?.exchangeReceived(informational: response)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        URLSessionExchange.of(dataTask)?.handler?.exchangeReceived(response: response, isCacheable: ApproovTransport.isCacheable(response, to: dataTask.currentRequest))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        URLSessionExchange.of(dataTask)?.handler?.exchangeReceived(data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        URLSessionExchange.of(task)?.handler?.exchangeCollected(metrics: metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let exchange = URLSessionExchange.of(task) else {
            return
        }
        URLSessionExchange.attach(nil, to: task)
        // the task is not cancelled by the package here, because a cancelled exchange has no handler
        let isRefused = exchange.isRefused && (error as? URLError)?.code == .cancelled
        exchange.end()?.exchangeEnded(error: isRefused ? ApproovRequestPathError.refusedConnection(to: task.currentRequest?.url, cause: error) : error)
    }
}
#endif
