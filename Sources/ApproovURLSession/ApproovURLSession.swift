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

import Combine
import Foundation
import os.log

// Provides an implementation of URLSession with Approov protection, including dynamic pinning. Methods delegate to an underlying
// URLSession after adding Approov protection. Note that the "Performing Asynchronous Transfers" methods defined from iOS 15 do not
// currently add Approov protection.
public class ApproovURLSession: URLSession {
    // configuration for this session
    var urlSessionConfiguration: URLSessionConfiguration
    
    // delegate used to apply pinning to connections
    var pinningURLSessionDelegate: PinningURLSessionDelegate
    
    // The underlying URLSessions, whose delegate applies pinning. URLSession checks a connection only when it
    // opens, so a change of the pins needs a new URLSession for later tasks. The older ones stay valid until
    // the app invalidates this session, so their tasks complete, and a delegate or a publisher that holds one
    // can still use it. Guarded by sessionsLock.
    private let sessionsLock = NSLock()
    private var currentSession: URLSession
    private var openSessions: [URLSession]
    private var isEnding = false

    // the highest identifier of a task so far, and if there was more than one underlying session, guarded by sessionsLock
    private var lastIdentifier = 0
    private var hasReplacedSession = false

    // key for the mark on a task that has its final identifier
    private static var identifiedKey: UInt8 = 0

    // the count of ApproovPins when the current underlying session was created
    private var connectionGeneration: Int

    // the underlying URLSession for a new task
    var pinnedURLSession: URLSession {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        let generation = ApproovPins.connectionGeneration
        // there can be only one background session with an identifier
        if generation != connectionGeneration && !isEnding && currentSession.configuration.identifier == nil {
            // the cookies, credentials and cache are objects that the configuration refers to, so they stay
            currentSession = URLSession(configuration: currentSession.configuration, delegate: pinningURLSessionDelegate,
                                        delegateQueue: currentSession.delegateQueue)
            openSessions.append(currentSession)
            hasReplacedSession = true
            connectionGeneration = generation
            ApproovService.log(.debug, "ApproovService: later tasks use new connections")
        }
        return currentSession
    }

    /**
     * Gives a new task an identifier that no other task of this session has. Each underlying URLSession counts
     * its tasks from 1, and the app can use the identifier to find its own data for a task. The tasks keep their
     * identifiers while there is only one underlying session. URLSession has no public method to set an
     * identifier, so the method can be missing in a later OS version. A warning is then logged.
     *
     * @param task is the task, as URLSession made it
     */
    func identify(_ task: URLSessionTask) {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        guard objc_getAssociatedObject(task, &ApproovURLSession.identifiedKey) == nil else {
            return
        }
        objc_setAssociatedObject(task, &ApproovURLSession.identifiedKey, true, .OBJC_ASSOCIATION_RETAIN)
        guard hasReplacedSession else {
            lastIdentifier = max(lastIdentifier, task.taskIdentifier)
            return
        }
        lastIdentifier += 1
        if task.responds(to: NSSelectorFromString("setTaskIdentifier:")) {
            task.setValue(lastIdentifier, forKey: "taskIdentifier")
        }
        if task.taskIdentifier != lastIdentifier {
            ApproovService.log(.warning, "ApproovService: the identifier \(task.taskIdentifier) of a task may not be unique in its session")
        }
    }

    // the underlying sessions that are not invalid, or the last one if all are
    private var underlyingSessions: [URLSession] {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return openSessions.isEmpty ? [currentSession] : openSessions
    }

    // the last underlying session, for the settings that are the same in all
    private var latestSession: URLSession {
        sessionsLock.lock()
        defer { sessionsLock.unlock() }
        return currentSession
    }

    // takes the underlying sessions to invalidate, after which there are no new ones
    private func endSessions() -> [URLSession] {
        sessionsLock.lock()
        isEnding = true
        sessionsLock.unlock()
        return underlyingSessions
    }

    /**
     * Notes that an underlying session is invalid. If the app did not invalidate this session, the others are
     * invalidated too, after their tasks finish.
     *
     * @param session is the underlying session
     * @return true if it was the last one, so that this session is now invalid
     */
    func underlyingSessionEnded(_ session: URLSession) -> Bool {
        sessionsLock.lock()
        let isFirst = !isEnding
        isEnding = true
        openSessions.removeAll { $0 === session }
        let remaining = openSessions
        sessionsLock.unlock()
        if isFirst {
            remaining.forEach { $0.finishTasksAndInvalidate() }
        }
        return remaining.isEmpty
    }

    // task observer used across all sessions
    static let taskObserver: ApproovSessionTaskObserver = ApproovSessionTaskObserver()
    
    /**
     *  URLSession initializer
     *  https://developer.apple.com/documentation/foundation/urlsession/1411597-init
     */
    public init(configuration: URLSessionConfiguration, delegate: URLSessionDelegate?, delegateQueue: OperationQueue?) {
        // a copy, so that a later change of the app's object has no effect, as for URLSession
        self.urlSessionConfiguration = configuration.copy() as? URLSessionConfiguration ?? configuration
        self.pinningURLSessionDelegate = PinningURLSessionDelegate(with: delegate)
        self.connectionGeneration = ApproovPins.connectionGeneration
        self.currentSession = URLSession(configuration: configuration, delegate: pinningURLSessionDelegate, delegateQueue: delegateQueue)
        self.openSessions = [currentSession]
        
        // note we are unable to initialize the URLSession base class as discussed here:
        // https://stackoverflow.com/questions/48158484/subclassing-factory-methods-of-urlsession-in-swift
        // this means that some methods called on URLSession extensions are not operable
        super.init()
        pinningURLSessionDelegate.setAppSession(self)
    }
    
    /**
     *  URLSession initializer
     *   https://developer.apple.com/documentation/foundation/urlsession/1411474-init
     */
    public convenience init(configuration: URLSessionConfiguration) {
        self.init(configuration: configuration, delegate: nil, delegateQueue: nil)
    }

    /**
     *  A copy of the configuration object for this session. The URLSession base class is never initialized (see
     *  init(configuration:delegate:delegateQueue:)), so its own value is not the configuration supplied by the caller.
     *  https://developer.apple.com/documentation/foundation/urlsession/1411477-configuration
     */
    public override var configuration: URLSessionConfiguration {
        return latestSession.configuration
    }

    /**
     *  The operation queue provided when this session was created, or the one created for it. The URLSession base
     *  class is never initialized, so its own value is not the queue supplied by the caller.
     *  https://developer.apple.com/documentation/foundation/urlsession/1411571-delegatequeue
     */
    public override var delegateQueue: OperationQueue {
        return latestSession.delegateQueue
    }

    /// Registers all task-specific Approov state as one record. The observer
    /// keys this by task object identity because taskIdentifier is only unique
    /// within a single session.
    ///
    /// @param task is the task
    /// @param session is the underlying session that made the task
    func observe(
        _ task: URLSessionTask,
        in session: URLSession,
        completionHandler: ApproovTaskCompletionHandling? = nil,
        guardOnly: Bool = false
    ) {
        // for an OS version whose delegate does not hear of a new task
        ApproovSessionTaskObserver.observableTask(for: task).map(identify)
        PinningURLSessionDelegate.noteSession(session, of: task)
        ApproovURLSession.taskObserver.observe(
            task: task,
            sessionConfig: urlSessionConfiguration,
            completionHandler: completionHandler,
            guardOnly: guardOnly
        ) { [pinningURLSessionDelegate] error in
            // the package cannot process the task, so the app gets the error on the delegate queue
            if let completionHandler {
                session.delegateQueue.addOperation { completionHandler.complete(with: error) }
            } else {
                pinningURLSessionDelegate.fail(task, in: session, with: error)
            }
        }
    }
    
    // MARK: URLSession dataTask
    /*  Creates a task that retrieves the contents of the specified URL
     *  https://developer.apple.com/documentation/foundation/urlsession/1411554-datatask
     */
    public override func dataTask(with url: URL) -> URLSessionDataTask {
        return dataTask(with: URLRequest(url: url))
    }
    
    /**
     *  Creates a task that retrieves the contents of a URL based on the specified URL request object
     *  https://developer.apple.com/documentation/foundation/urlsession/1410592-datatask
     */
    public override func dataTask(with request: URLRequest) -> URLSessionDataTask {
        let session = pinnedURLSession
        let task = session.dataTask(with: request)
        observe(task, in: session)
        return task
    }
    
    /**
     *  Creates a task that retrieves the contents of the specified URL, then calls a handler upon completion
     *  https://developer.apple.com/documentation/foundation/urlsession/1410330-datatask
     */
    public override func dataTask(with url: URL, completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        return dataTask(with: URLRequest(url: url), completionHandler: completionHandler)
    }
    
    /**
     *  Creates a task that retrieves the contents of a URL based on the specified URL request object, and calls a handler upon completion
     *  https://developer.apple.com/documentation/foundation/urlsession/1407613-datatask
     */
    public override func dataTask(with request: URLRequest, completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask {
        let completionGate = ApproovTaskCompletionGate<Data>(handler: completionHandler)
        let session = pinnedURLSession
        let task = session.dataTask(with: request) { data, response, error in
            completionGate.complete(value: data, response: response, error: error)
        }
        observe(task, in: session, completionHandler: completionGate)
        return task
    }
    
    
    // MARK: URLSession downloadTask
    /**
     *  Creates a download task that retrieves the contents of the specified URL and saves the results to a file
     *  https://developer.apple.com/documentation/foundation/urlsession/1411482-downloadtask
     */
    public override func downloadTask(with url: URL) -> URLSessionDownloadTask {
        return downloadTask(with: URLRequest(url: url))
    }
    
    /**
     *  Creates a download task that retrieves the contents of a URL based on the specified URL request object
     *  and saves the results to a file
     *  https://developer.apple.com/documentation/foundation/urlsession/1411481-downloadtask
     */
    public override func downloadTask(with request: URLRequest) -> URLSessionDownloadTask {
        let session = pinnedURLSession
        let task = session.downloadTask(with: request)
        observe(task, in: session)
        return task
    }
    
    /**
     *  Creates a download task that retrieves the contents of the specified URL, saves the results to a file,
     *  and calls a handler upon completion
     *  https://developer.apple.com/documentation/foundation/urlsession/1411608-downloadtask
     */
    public override func downloadTask(with: URL, completionHandler: @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask {
        return downloadTask(with: URLRequest(url: with), completionHandler: completionHandler)
    }
    
    /**
     *  Creates a download task that retrieves the contents of a URL based on the specified URL request object,
     *  saves the results to a file, and calls a handler upon completion.
     *  https://developer.apple.com/documentation/foundation/nsurlsession/1411511-downloadtaskwithrequest?language=objc
     */
    public override func downloadTask(with request: URLRequest, completionHandler: @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask {
        let completionGate = ApproovTaskCompletionGate<URL>(handler: completionHandler)
        let session = pinnedURLSession
        let task = session.downloadTask(with: request) { url, response, error in
            completionGate.complete(value: url, response: response, error: error)
        }
        observe(task, in: session, completionHandler: completionGate)
        return task
    }
    
    /**
     *  Creates a download task to resume a previously canceled or failed download
     *  https://developer.apple.com/documentation/foundation/urlsession/1409226-downloadtask
     *
     *  NOT SUPPORTED BY APPROOV. A resumed download replays a request whose Approov token was
     *  embedded in the resume data and has since expired, so no valid token can be presented and
     *  none is added. Start a fresh downloadTask instead. On a redirect, the headers that the package
     *  can add are removed by name, and the target gets no protection.
     *
     *  The override is kept rather than removed: without it the inherited URLSession implementation
     *  would run against a base class this subclass cannot initialise.
     */
    @available(*, deprecated, message: "Not supported by Approov. A resumed download replays a request whose Approov token was embedded in the resume data and has since expired, so no valid token can be presented and none is added. Start a fresh downloadTask instead.")
    public override func downloadTask(withResumeData: Data) -> URLSessionDownloadTask {
        let session = pinnedURLSession
        let task = session.downloadTask(withResumeData: withResumeData)
        PinningURLSessionDelegate.noteResumedDownload(task)
        observe(task, in: session, guardOnly: true)
        return task
    }
    
    /**
     *  Creates a download task to resume a previously canceled or failed download and calls a handler upon completion
     *  https://developer.apple.com/documentation/foundation/urlsession/1411598-downloadtask
     *
     *  NOT SUPPORTED BY APPROOV. A resumed download replays a request whose Approov token was
     *  embedded in the resume data and has since expired, so no valid token can be presented and
     *  none is added. Start a fresh downloadTask instead. On a redirect, the headers that the package
     *  can add are removed by name, and the target gets no protection.
     *
     *  The override is kept rather than removed: without it the inherited URLSession implementation
     *  would run against a base class this subclass cannot initialise.
     */
    @available(*, deprecated, message: "Not supported by Approov. A resumed download replays a request whose Approov token was embedded in the resume data and has since expired, so no valid token can be presented and none is added. Start a fresh downloadTask instead.")
    public override func downloadTask(withResumeData: Data, completionHandler: @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask {
        let gate = ApproovTaskCompletionGate<URL>(handler: completionHandler)
        let session = pinnedURLSession
        let task = session.downloadTask(withResumeData: withResumeData) { location, response, error in
            gate.complete(value: location, response: response, error: error)
        }
        PinningURLSessionDelegate.noteResumedDownload(task)
        observe(task, in: session, completionHandler: gate, guardOnly: true)
        return task
    }
    
    // MARK: Upload Tasks
    /**
     *  Creates a task that performs an HTTP request for the specified URL request object and uploads the provided data
     *  https://developer.apple.com/documentation/foundation/urlsession/1409763-uploadtask
     */
    public override func uploadTask(with request: URLRequest, from: Data) -> URLSessionUploadTask {
        let session = pinnedURLSession
        let task = session.uploadTask(with: request, from: from)
        observe(task, in: session)
        return task
    }
    
    /**
     *  Creates a task that performs an HTTP request for the specified URL request object, uploads the provided data,
     *  and calls a handler upon completion
     *  https://developer.apple.com/documentation/foundation/urlsession/1411518-uploadtask
     */
    public override func uploadTask(with request: URLRequest, from: Data?, completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask {
        let completionGate = ApproovTaskCompletionGate<Data>(handler: completionHandler)
        let session = pinnedURLSession
        let task = session.uploadTask(with: request, from: from) { data, response, error in
            completionGate.complete(value: data, response: response, error: error)
        }
        observe(task, in: session, completionHandler: completionGate)
        return task
    }
    
    /**
     *  Creates a task that performs an HTTP request for uploading the specified file
     *  https://developer.apple.com/documentation/foundation/urlsession/1411550-uploadtask
     */
    public override func uploadTask(with request: URLRequest, fromFile: URL) -> URLSessionUploadTask {
        let session = pinnedURLSession
        let task = session.uploadTask(with: request, fromFile: fromFile)
        observe(task, in: session)
        return task
    }
    
    /**
     *  Creates a task that performs an HTTP request for the specified URL request object, uploads the provided data,
     *  and calls a handler upon completion
     *  https://developer.apple.com/documentation/foundation/urlsession/1411518-uploadtask
     */
    public override func uploadTask(with request: URLRequest, fromFile: URL, completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask {
        let completionGate = ApproovTaskCompletionGate<Data>(handler: completionHandler)
        let session = pinnedURLSession
        let task = session.uploadTask(with: request, fromFile: fromFile) { data, response, error in
            completionGate.complete(value: data, response: response, error: error)
        }
        observe(task, in: session, completionHandler: completionGate)
        return task
    }
    
    /**
     *  Creates a task that performs an HTTP request for uploading data based on the specified URL request
     *  https://developer.apple.com/documentation/foundation/urlsession/1410934-uploadtask
     */
    public override func uploadTask(withStreamedRequest: URLRequest) -> URLSessionUploadTask {
        let session = pinnedURLSession
        let task = session.uploadTask(withStreamedRequest: withStreamedRequest)
        observe(task, in: session)
        return task
    }
    
    // MARK: Combine Publisher Tasks
    /**
     * Returns a publisher that sends a request with Approov protection, in place of
     * URLSession.dataTaskPublisher(for:), which an extension of URLSession defines and a subclass cannot
     * override. The package processes the request when a subscriber asks for data, and not on the thread of
     * the caller. Each subscription sends its own request. If the package fails the request, the subscriber
     * gets the error and nothing is sent. A subscription that is cancelled before the request goes out sends
     * nothing.
     *
     * @param request is the request to send
     * @return a publisher of the data and the response
     */
    public func dataTaskPublisherWithApproov(for request: URLRequest) -> AnyPublisher<URLSession.DataTaskPublisher.Output, Error> {
        return ApproovDataTaskPublisher(request: request, session: self).eraseToAnyPublisher()
    }

    // MARK: Managing the Session
    // does an action on each session in turn, and calls the handler where the last one does
    private func forEachSession(_ sessions: [URLSession], _ action: @escaping (URLSession, @escaping () -> Void) -> Void,
                                completionHandler: @escaping () -> Void) {
        guard let session = sessions.first else {
            completionHandler()
            return
        }
        action(session) {
            self.forEachSession(Array(sessions.dropFirst()), action, completionHandler: completionHandler)
        }
    }

    // gets the tasks of each session in turn, and calls the handler where the last one does
    private static func collectTasks(_ sessions: ArraySlice<URLSession>, found: [URLSessionTask],
                                     completionHandler: @escaping ([URLSessionTask]) -> Void) {
        guard let session = sessions.first else {
            completionHandler(found)
            return
        }
        session.getAllTasks { tasks in
            collectTasks(sessions.dropFirst(), found: found + tasks, completionHandler: completionHandler)
        }
    }

    // gets the data, upload and download tasks of each session, as collectTasks does
    private static func collectTasksByKind(_ sessions: ArraySlice<URLSession>, data: [URLSessionDataTask],
                                           upload: [URLSessionUploadTask], download: [URLSessionDownloadTask],
                                           completionHandler: @escaping ([URLSessionDataTask], [URLSessionUploadTask], [URLSessionDownloadTask]) -> Void) {
        guard let session = sessions.first else {
            completionHandler(data, upload, download)
            return
        }
        session.getTasksWithCompletionHandler { moreData, moreUpload, moreDownload in
            collectTasksByKind(sessions.dropFirst(), data: data + moreData, upload: upload + moreUpload,
                               download: download + moreDownload, completionHandler: completionHandler)
        }
    }

    /**
     *  Invalidates the session, allowing any outstanding tasks to finish
     *  https://developer.apple.com/documentation/foundation/urlsession/1407428-finishtasksandinvalidate
     */
    public override func finishTasksAndInvalidate() {
        endSessions().forEach { $0.finishTasksAndInvalidate() }
    }
    
    /**
     *  Flushes cookies and credentials to disk, clears transient caches, and ensures that future requests
     *  occur on a new TCP connection
     *  https://developer.apple.com/documentation/foundation/urlsession/1411622-flush
     */
    public override func flush(completionHandler: @escaping () -> Void){
        forEachSession(underlyingSessions, { $0.flush(completionHandler: $1) }, completionHandler: completionHandler)
    }
    
    /**
     *  Asynchronously calls a completion callback with all data, upload, and download tasks in a session
     *  https://developer.apple.com/documentation/foundation/urlsession/1411578-gettaskswithcompletionhandler
     */
    public override func getTasksWithCompletionHandler(_ completionHandler: @escaping ([URLSessionDataTask], [URLSessionUploadTask], [URLSessionDownloadTask]) -> Void) {
        ApproovURLSession.collectTasksByKind(underlyingSessions[...], data: [], upload: [], download: [],
                                             completionHandler: completionHandler)
    }
    
    /**
     *  Asynchronously calls a completion callback with all tasks in a session
     *  https://developer.apple.com/documentation/foundation/urlsession/1411618-getalltasks
     */
    public override func getAllTasks(completionHandler: @escaping ([URLSessionTask]) -> Void) {
        ApproovURLSession.collectTasks(underlyingSessions[...], found: [], completionHandler: completionHandler)
    }
    
    /**
     *  Cancels all outstanding tasks and then invalidates the session
     *  https://developer.apple.com/documentation/foundation/urlsession/1411538-invalidateandcancel
     */
    public override func invalidateAndCancel() {
        endSessions().forEach { $0.invalidateAndCancel() }
    }
    
    /**
     *  Empties all cookies, caches and credential stores, removes disk files, flushes in-progress downloads to disk,
     *  and ensures that future requests occur on a new socket
     *  https://developer.apple.com/documentation/foundation/urlsession/1411479-reset
     */
    public override func reset(completionHandler: @escaping () -> Void) {
        forEachSession(underlyingSessions, { $0.reset(completionHandler: $1) }, completionHandler: completionHandler)
    }
    
    // MARK: Instance methods
    
    /**
     *  Creates a WebSocket task for the provided URL
     *  https://developer.apple.com/documentation/foundation/urlsession/3181171-websockettask
     */
    public override func webSocketTask(with: URL) -> URLSessionWebSocketTask {
        return webSocketTask(with: URLRequest(url: with))
    }
    
    /**
     *  Creates a WebSocket task for the provided URL request
     *  https://developer.apple.com/documentation/foundation/urlsession/3235750-websockettask
     */
    public override func webSocketTask(with: URLRequest) -> URLSessionWebSocketTask {
        let session = pinnedURLSession
        let task = session.webSocketTask(with: with)
        observe(task, in: session, guardOnly: true)
        return task
    }
    
    /**
     *  Creates a WebSocket task given a URL and an array of protocols
     *  https://developer.apple.com/documentation/foundation/urlsession/3181172-websockettask
     */
    public override func webSocketTask(with: URL, protocols: [String]) -> URLSessionWebSocketTask {
        let session = pinnedURLSession
        let task = session.webSocketTask(with: with, protocols: protocols)
        observe(task, in: session, guardOnly: true)
        return task
    }
    
    // cancels the URLSession task of an async method when the app cancels the Swift task, which can come first
    private final class TaskCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var isCancelled = false

        // starts a task, or cancels it if the Swift task is already cancelled
        func resume(_ task: URLSessionTask) {
            lock.lock()
            self.task = task
            let isCancelled = self.isCancelled
            lock.unlock()
            // a cancellation that comes between leaves nothing to resume
            isCancelled ? task.cancel() : task.resume()
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    /**
     * Runs a task created on the pinned session and returns its result, for the async convenience methods below.
     * A delegate supplied by the caller is attached to the task alone, as URLSession does for its own async methods:
     * the request still uses this session's configuration and connections, callbacks the delegate does not
     * implement are delivered to the session delegate, and the task releases the delegate when it completes.
     * Authentication challenges are still subject to Approov pinning, see PinningTaskDelegate. If the app cancels the
     * Swift task, the URLSession task is cancelled, and the method throws the cancellation error of URLSession.
     */
    private func performWithApproov<Value>(
        delegate: URLSessionTaskDelegate?,
        makeTask: (URLSession, @escaping @Sendable (Value?, URLResponse?, Error?) -> Void) -> URLSessionTask
    ) async throws -> (Value, URLResponse) {
        let cancellation = TaskCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completionGate = ApproovTaskCompletionGate<Value> { value, response, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                    } else if let value = value, let response = response {
                        continuation.resume(returning: (value, response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                let session = self.pinnedURLSession
                let task = makeTask(session) { value, response, error in
                    completionGate.complete(value: value, response: response, error: error)
                }
                // the task delegate must be set before the task is first resumed
                if let delegate = delegate {
                    task.delegate = PinningTaskDelegate(wrapping: delegate, session: self)
                }
                observe(task, in: session, completionHandler: completionGate)
                cancellation.resume(task)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /**
     * Implementation of "data(for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)" that is defined
     * in an extension of URLSession and therefore cannot be overridden. The URLSession version cannot be used directly because it is not possible to
     * fully initialize the base URLSession class instance. If a delegate is provided then it receives the callbacks for this task that it implements,
     * and the delegate supplied during the construction of the URLSession receives the rest.
     */
    public func dataWithApproov(for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse) {
        return try await performWithApproov(delegate: delegate) { session, completionHandler in
            session.dataTask(with: request, completionHandler: completionHandler)
        }
    }

    /**
     * Implementation of "data(from url: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)" that is defined
     * in an extension of URLSession and therefore cannot be overridden. The URLSession version cannot be used directly because it is not possible to
     * fully initialize the base URLSession class instance. If a delegate is provided then it receives the callbacks for this task that it implements,
     * and the delegate supplied during the construction of the URLSession receives the rest.
     */
    public func dataWithApproov(from url: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse) {
        return try await performWithApproov(delegate: delegate) { session, completionHandler in
            session.dataTask(with: url, completionHandler: completionHandler)
        }
    }

    /**
     * Implementation of "upload(for request: URLRequest, fromFile fileURL: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)" that is defined
     * in an extension of URLSession and therefore cannot be overridden. The URLSession version cannot be used directly because it is not possible to
     * fully initialize the base URLSession class instance. If a delegate is provided then it receives the callbacks for this task that it implements,
     * and the delegate supplied during the construction of the URLSession receives the rest.
     */
    public func uploadWithApproov(for request: URLRequest, fromFile fileURL: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse) {
        return try await performWithApproov(delegate: delegate) { session, completionHandler in
            session.uploadTask(with: request, fromFile: fileURL, completionHandler: completionHandler)
        }
    }

    /**
     * Implementation of "upload(for request: URLRequest, from bodyData: Data, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)" that is defined
     * in an extension of URLSession and therefore cannot be overridden. The URLSession version cannot be used directly because it is not possible to
     * fully initialize the base URLSession class instance. If a delegate is provided then it receives the callbacks for this task that it implements,
     * and the delegate supplied during the construction of the URLSession receives the rest.
     */
    public func uploadWithApproov(for request: URLRequest, from bodyData: Data, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse) {
        return try await performWithApproov(delegate: delegate) { session, completionHandler in
            session.uploadTask(with: request, from: bodyData, completionHandler: completionHandler)
        }
    }

    /**
     * Implementation of "download(for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (URL, URLResponse)" that is defined
     * in an extension of URLSession and therefore cannot be overridden. The URLSession version cannot be used directly because it is not possible to
     * fully initialize the base URLSession class instance. If a delegate is provided then it receives the callbacks for this task that it implements,
     * and the delegate supplied during the construction of the URLSession receives the rest.
     */
    public func downloadWithApproov(for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (URL, URLResponse) {
        return try await performWithApproov(delegate: delegate) { session, completionHandler in
            session.downloadTask(with: request, completionHandler: ApproovURLSession.keepingDownloadedFile(completionHandler))
        }
    }

    /**
     * Implementation of "download(from url: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (URL, URLResponse)" that is defined
     * in an extension of URLSession and therefore cannot be overridden. The URLSession version cannot be used directly because it is not possible to
     * fully initialize the base URLSession class instance. If a delegate is provided then it receives the callbacks for this task that it implements,
     * and the delegate supplied during the construction of the URLSession receives the rest.
     */
    public func downloadWithApproov(from url: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (URL, URLResponse) {
        return try await performWithApproov(delegate: delegate) { session, completionHandler in
            session.downloadTask(with: url, completionHandler: ApproovURLSession.keepingDownloadedFile(completionHandler))
        }
    }

    /**
     * URLSession deletes the file it passes to a download task's completion handler as soon as the handler returns, but
     * the async download methods return to their caller after that. Like URLSession.download(for:), they must hand the file
     * to the caller, so the file is first moved to a new location in the temporary directory. The caller owns the file and
     * must move or delete it.
     */
    private static func keepingDownloadedFile(
        _ completionHandler: @escaping @Sendable (URL?, URLResponse?, Error?) -> Void
    ) -> @Sendable (URL?, URLResponse?, Error?) -> Void {
        return { location, response, error in
            guard let location = location, error == nil else {
                completionHandler(location, response, error)
                return
            }
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("ApproovDownload_\(UUID().uuidString).tmp")
            do {
                try FileManager.default.moveItem(at: location, to: destination)
                completionHandler(destination, response, nil)
            } catch {
                completionHandler(nil, response, error)
            }
        }
    }
}
