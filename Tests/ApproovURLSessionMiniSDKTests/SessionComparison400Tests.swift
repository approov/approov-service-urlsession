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

#if !os(watchOS)
import XCTest
import Combine
import Foundation
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

// a delegate that writes down each call; "options" are the methods that decide something, which it only has if asked
private final class TraceDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    let name: String
    var absent: Set<Selector> = []
    var redirect: ((URLRequest, @escaping (URLRequest?) -> Void) -> Void) = { $1($0) }
    var disposition = URLSession.ResponseDisposition.allow
    var credential: URLCredential? = URLCredential(user: "user", password: "password", persistence: .none)
    var cached: (CachedURLResponse) -> CachedURLResponse? = { $0 }
    var body = Data()
    private let lock = NSLock()
    private var lines: [String] = []
    var bytes = 0
    var onComplete: (() -> Void)?

    init(_ name: String, without absent: [Selector] = []) {
        self.name = name
        self.absent = Set(absent)
    }

    override func responds(to selector: Selector!) -> Bool {
        return !absent.contains(selector) && super.responds(to: selector)
    }

    var trace: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    // the same call more than once in a row is one line
    func add(_ line: String) {
        lock.lock()
        if lines.last != name + " " + line { lines.append(name + " " + line) }
        lock.unlock()
    }

    static func path(_ url: URL?) -> String { return url.map { $0.path + ($0.query.map { "?" + $0 } ?? "") } ?? "-" }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        add("redirect \(response.statusCode) \(request.httpMethod ?? "") \(TraceDelegate.path(request.url)) X-App=\(request.value(forHTTPHeaderField: "X-App") ?? "-")")
        redirect(request, completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        add("challenge \(challenge.protectionSpace.authenticationMethod) \(challenge.previousFailureCount)")
        completionHandler(credential == nil ? .performDefaultHandling : .useCredential, credential)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        add("new body")
        completionHandler(InputStream(data: body))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesSent == body.count { add("sent \(totalBytesSent) of \(totalBytesExpectedToSend)") }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        add("response \((response as? HTTPURLResponse)?.statusCode ?? 0) \(TraceDelegate.path(response.url)) \(response.expectedContentLength)")
        completionHandler(disposition)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask) { add("became download") }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { bytes += data.count; add("data") }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {
        add("will cache \(proposedResponse.data.count)")
        completionHandler(cached(proposedResponse))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // a transaction for the cache has no request start
        let sent = metrics.transactionMetrics.filter { $0.resourceFetchType == .networkLoad && $0.requestStartDate != nil }
        add("metrics \(sent.map { TraceDelegate.path($0.request.url) + " \(($0.response as? HTTPURLResponse)?.statusCode ?? 0)" })")
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        add("file \((try? Data(contentsOf: location))?.count ?? -1)")
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        add("resumed at \(fileOffset)")
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        add("complete \(SessionComparison400Tests.describe(error))")
        onComplete?()
    }
}

/// Each case runs on a plain URLSession and on a session from makeSession, and the results must be the same.
final class SessionComparison400Tests: XCTestCase {
    private static let redirectSelector = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
    private static let bodySelector = #selector(URLSessionTaskDelegate.urlSession(_:task:needNewBodyStream:))
    private static let challengeSelector = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))

    private let small = Data("the body of the request".utf8)
    private var file: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: testAccountID, comment: nil)
        file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try small.write(to: file)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "ok" }
        return "\(error.domain) \(error.code)"
    }

    // MARK: the server

    // /to/<status>/<path> redirects to /<path>, and /auth asks for a password
    private static func answer(_ request: LocalServer.Request) -> LocalServer.Response {
        var response = LocalServer.Response()
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        response.body = Data("answer to \(request.method) with \(request.body.count)".utf8)
        switch parts.first ?? "" {
        case "to":
            response.status = Int(parts[1]) ?? 302
            response.headers = [("Location", "/" + parts.dropFirst(2).joined(separator: "/"))]
        case "auth" where request.headers["authorization"] == nil:
            response.status = 401
            response.headers = [("WWW-Authenticate", "Basic realm=\"test\"")]
        case "cache":
            response.headers = [("Cache-Control", "max-age=600")]
        case "nostore":
            response.headers = [("Cache-Control", "no-store")]
        case "nocache":
            response.headers = [("Cache-Control", "no-cache"), ("ETag", "\"one\"")]
        case "vary":
            response.headers = [("Cache-Control", "max-age=600"), ("Vary", "X-App")]
        case "cookie":
            response.headers = [("Set-Cookie", "taste=good; Path=/")]
        case "slow":
            response.delay = 2
        default:
            break
        }
        return response
    }

    // what the server got, in a form that can be compared
    private func received(_ server: LocalServer) -> [String] {
        return server.requests.map { request in
            let names = request.headers.keys.filter { !["host", "user-agent", "accept-language"].contains($0) }.sorted()
            return "\(request.method) \(request.path) body \(request.body.count) " + names.map { "\($0)=\(request.headers[$0]!)" }.joined(separator: ", ")
        }
    }

    // Runs a case on both kinds of session, and compares what the app got and what the server got. A line of the
    // delegate that starts with an ignored text is not compared. These are the differences that a case accepts:
    // - "will cache": URLSession also asks about a response that the delegate cancelled, and for bytes(for:). The
    //   package does not know these.
    // - "sent": URLSession does not always report the progress of a small file.
    private func compare(_ name: String, configure: (URLSessionConfiguration) -> Void = { _ in }, readPause: TimeInterval = 0,
                         ignoring ignored: [String] = [], delegate make: () -> TraceDelegate? = { nil }, file: StaticString = #filePath, line: UInt = #line,
                         _ run: (URLSession, String, TraceDelegate?) async throws -> String) async throws {
        var results: [[String]] = []
        for isPlain in [true, false] {
            let server = try LocalServer(readPause: readPause, answer: SessionComparison400Tests.answer)
            defer { server.stop() }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            configure(configuration)
            let delegate = make()
            let session = isPlain ? URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                : ApproovService.makeSession(configuration: configuration, delegate: delegate)
            let result = try await run(session, server.url, delegate)
            session.invalidateAndCancel()
            let trace = (delegate?.trace ?? []).filter { line in !ignored.contains { line.hasPrefix("session " + $0) } }
            results.append([result] + trace + received(server))
        }
        XCTAssertEqual(results[1], results[0], name, file: file, line: line)
    }

    private func request(_ url: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("1", forHTTPHeaderField: "X-App")
        return request
    }

    // resumes a task and waits for the end of it
    private func finish(_ task: URLSessionTask, _ delegate: TraceDelegate) async throws {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            delegate.onComplete = { delegate.onComplete = nil; done.resume() }
            task.resume()
            // a task that never ends is a failure, and not a test that waits
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                if delegate.onComplete != nil { delegate.add("did not end"); task.cancel() }
            }
        }
        // time for a call that must not come
        try await Task.sleep(nanoseconds: 30_000_000)
    }

    // MARK: kinds of task

    private typealias Kind = (name: String, make: (URLSession, String) -> URLSessionTask)

    private func differences(of kind: Kind) -> [String] {
        return kind.name == "upload file" ? ["sent"] : []
    }

    private var bodyKinds: [Kind] {
        let body = small, file = self.file!
        return [
            ("data", { $0.dataTask(with: self.request($1, method: "POST", body: body)) }),
            ("data with stream", { session, url in
                var request = self.request(url, method: "POST")
                request.httpBodyStream = InputStream(data: body)
                return session.dataTask(with: request)
            }),
            ("upload data", { $0.uploadTask(with: self.request($1, method: "POST"), from: body) }),
            ("upload file", { $0.uploadTask(with: self.request($1, method: "PUT"), fromFile: file) }),
            ("upload stream", { $0.uploadTask(withStreamedRequest: self.request($1, method: "POST")) }),
        ]
    }

    private var kinds: [Kind] {
        return bodyKinds + [
            ("get", { $0.dataTask(with: self.request($1)) }),
            ("download", { $0.downloadTask(with: self.request($1)) }),
        ]
    }

    private func delegate(_ name: String = "session", without absent: [Selector] = []) -> TraceDelegate {
        let delegate = TraceDelegate(name, without: absent)
        delegate.body = small
        return delegate
    }

    func testEachKindOfTaskWithADelegate() async throws {
        for kind in kinds {
            try await compare(kind.name, ignoring: differences(of: kind), delegate: { self.delegate() }) { session, url, delegate in
                try await self.finish(kind.make(session, url + "/a?b=c"), delegate!)
                return "\(delegate!.bytes)"
            }
        }
    }

    // The delegate of a task gets the metrics of the outer session, and can be asked about the cache earlier.
    private func traceOfTask(_ delegate: TraceDelegate, ignoring ignored: [String] = []) -> String {
        let lines = delegate.trace.filter { line in !(ignored + ["metrics"]).contains { line.hasPrefix("task " + $0) } }
        return (lines.filter { !$0.contains("will cache") } + lines.filter { $0.contains("will cache") }).joined(separator: "\n")
    }

    func testEachKindOfTaskWithATaskDelegate() async throws {
        for kind in kinds {
            for path in ["/a", "/auth", "/to/302/a", "/to/307/a"] {
                try await compare(kind.name + path, delegate: { self.delegate() }) { session, url, _ in
                    let own = self.delegate("task")
                    let task = kind.make(session, url + path)
                    task.delegate = own
                    try await self.finish(task, own)
                    return self.traceOfTask(own, ignoring: self.differences(of: kind))
                }
            }
        }
    }

    func testEachMethodWithACompletionHandler() async throws {
        let body = small, file = self.file!
        typealias Handler = (Data?, URLResponse?, Error?) -> Void
        let ways: [(String, (URLSession, URLRequest, @escaping Handler) -> URLSessionTask)] = [
            ("data", { $0.dataTask(with: $1, completionHandler: $2) }),
            ("upload data", { $0.uploadTask(with: $1, from: body, completionHandler: $2) }),
            ("upload file", { $0.uploadTask(with: $1, fromFile: file, completionHandler: $2) }),
            ("download", { session, request, done in
                session.downloadTask(with: request) { location, response, error in done(location.flatMap { try? Data(contentsOf: $0) }, response, error) }
            }),
        ]
        for (name, make) in ways {
            for path in ["/a", "/to/302/a", "/auth", "/cache"] {
                try await compare(name + path, configure: { $0.httpAdditionalHeaders = ["X-Session": "2"] },
                                  ignoring: name == "upload file" ? ["sent"] : [], delegate: { self.delegate() }) { session, url, _ in
                    await withCheckedContinuation { result in
                        make(session, self.request(url + path, method: name == "data" ? "GET" : "POST")) { data, response, error in
                            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? "-"
                            result.resume(returning: "\(text) \((response as? HTTPURLResponse)?.statusCode ?? 0) \(Self.describe(error))")
                        }.resume()
                    }
                }
            }
        }
    }

    func testEachAsyncMethodAndThePublisher() async throws {
        let body = small, file = self.file!
        let ways: [(String, (URLSession, URLRequest, URLSessionTaskDelegate?) async throws -> (Data, URLResponse))] = [
            ("data", { try await $0.data(for: $1, delegate: $2) }),
            ("upload data", { try await $0.upload(for: $1, from: body, delegate: $2) }),
            ("upload file", { try await $0.upload(for: $1, fromFile: file, delegate: $2) }),
            ("download", {
                let (location, response) = try await $0.download(for: $1, delegate: $2)
                defer { try? FileManager.default.removeItem(at: location) }
                return (try Data(contentsOf: location), response)
            }),
            ("bytes", {
                let (bytes, response) = try await $0.bytes(for: $1, delegate: $2)
                var data = Data()
                for try await byte in bytes { data.append(byte) }
                return (data, response)
            }),
            ("publisher", { session, request, _ in
                for try await output in session.dataTaskPublisher(for: request).values { return output }
                throw URLError(.unknown)
            }),
        ]
        for (name, send) in ways {
            for (path, hasDelegate) in [("/a", false), ("/to/302/a", false), ("/to/302/a", true), ("/auth", true), ("/auth", false)] {
                try await compare("\(name) \(path) \(hasDelegate)", ignoring: ["upload file": ["sent"], "bytes": ["will cache"]][name] ?? [], delegate: { self.delegate() }) { session, url, _ in
                    let own = hasDelegate ? self.delegate("task") : nil
                    let result: String
                    do {
                        let (data, response) = try await send(session, self.request(url + path, method: name.hasPrefix("upload") ? "POST" : "GET"), own)
                        result = "\(String(decoding: data, as: UTF8.self)) \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                    } catch { result = Self.describe(error) }
                    try await Task.sleep(nanoseconds: 30_000_000)
                    return result + (own.map { self.traceOfTask($0, ignoring: ["upload file": ["sent"], "bytes": ["will cache"]][name] ?? []) } ?? "")
                }
            }
        }
    }

    // MARK: redirects

    func testRedirectsThatTheDelegateFollowsRefusesChangesAndDecidesLate() async throws {
        let decisions: [(String, (URLRequest, @escaping (URLRequest?) -> Void) -> Void)] = [
            ("follow", { $1($0) }),
            ("refuse", { $1(nil) }),
            ("refuse on another queue", { _, decide in DispatchQueue.global().async { decide(nil) } }),
            ("change", { request, decide in
                var changed = request
                changed.url = URL(string: "/changed", relativeTo: request.url)?.absoluteURL
                changed.setValue("changed", forHTTPHeaderField: "X-App")
                decide(changed)
            }),
            ("late", { request, decide in DispatchQueue.global().asyncAfter(deadline: .now() + 2) { decide(request) } }),
        ]
        for (name, decide) in decisions {
            // the timeout is shorter than the late decision
            try await compare(name, configure: { if name == "late" { $0.timeoutIntervalForRequest = 1 } }, delegate: {
                let delegate = self.delegate()
                delegate.redirect = decide
                return delegate
            }) { session, url, delegate in
                try await self.finish(session.dataTask(with: self.request(url + "/to/302/a")), delegate!)
                return ""
            }
        }
    }

    func testTwoRedirectsInARow() async throws {
        for absent in [[], [Self.redirectSelector]] {
            try await compare("two", delegate: { self.delegate(without: absent) }) { session, url, delegate in
                try await self.finish(session.dataTask(with: self.request(url + "/to/302/to/301/a")), delegate!)
                return ""
            }
        }
    }

    func testRedirectsWithEachKindOfBody() async throws {
        for kind in bodyKinds {
            for path in ["/to/303/a", "/to/307/a", "/to/308/a", "/to/307/to/308/a"] {
                try await compare(kind.name + path, ignoring: differences(of: kind), delegate: { self.delegate() }) { session, url, delegate in
                    try await self.finish(kind.make(session, url + path), delegate!)
                    return ""
                }
            }
        }
    }

    func testAuthenticationWithEachKindOfBody() async throws {
        for kind in bodyKinds {
            for hasCredential in [true, false] {
                try await compare("\(kind.name) \(hasCredential)", ignoring: differences(of: kind), delegate: {
                    let delegate = self.delegate()
                    if !hasCredential { delegate.credential = nil }
                    return delegate
                }) { session, url, delegate in
                    try await self.finish(kind.make(session, url + "/auth"), delegate!)
                    return ""
                }
            }
        }
    }

    // a streamed body cannot be sent again without a new stream, and the task must end
    func testABodyStreamThatCannotBeReplacedFailsTheTask() async throws {
        let server = try LocalServer(answer: Self.answer)
        defer { server.stop() }
        let delegate = self.delegate(without: [Self.bodySelector])
        let session = ApproovService.makeSession(configuration: .ephemeral, delegate: delegate)
        defer { session.invalidateAndCancel() }
        var request = self.request(server.url + "/to/307/a", method: "POST")
        request.httpBodyStream = InputStream(data: small)
        try await finish(session.dataTask(with: request), delegate)
        XCTAssertEqual(delegate.trace.last, "session complete \(NSURLErrorDomain) \(URLError.Code.requestBodyStreamExhausted.rawValue)")
    }

    // MARK: cookies, cache and headers

    func testCookiesAndTheHeadersOfTheConfiguration() async throws {
        try await compare("cookies", configure: { $0.httpAdditionalHeaders = ["X-Session": "2", "X-App": "session"] }) { session, url, _ in
            for path in ["/cookie", "/a", "/to/302/a"] { _ = try await session.data(for: self.request(url + path)) }
            return session.configuration.httpCookieStorage?.cookies?.map { $0.name }.joined() ?? "none"
        }
    }

    func testTheCache() async throws {
        for (name, keep) in [("keep", true), ("drop", false)] {
            for policy in [URLRequest.CachePolicy.useProtocolCachePolicy, .reloadIgnoringLocalCacheData, .returnCacheDataDontLoad] {
                for isOnConfiguration in [true, false] {
                    let cache = { URLCache(memoryCapacity: 1 << 22, diskCapacity: 0, diskPath: nil) }
                    try await compare("\(name) \(policy.rawValue) \(isOnConfiguration)", configure: {
                        $0.urlCache = cache()
                        if isOnConfiguration { $0.requestCachePolicy = policy }
                    }, delegate: {
                        let delegate = self.delegate()
                        if !keep { delegate.cached = { _ in nil } }
                        return delegate
                    }) { session, url, delegate in
                        for _ in 0..<2 {
                            var request = self.request(url + "/cache")
                            if !isOnConfiguration { request.cachePolicy = policy }
                            try await self.finish(session.dataTask(with: request), delegate!)
                        }
                        return ""
                    }
                }
            }
        }
    }

    // the server gives each answer once more, so the number of requests shows what is in the cache
    func testWhatIsPutInTheCache() async throws {
        for hasDelegate in [true, false] {
            for (first, second) in [("GET /cache", "GET /cache"), ("POST /cache", "GET /cache"), ("GET /nostore", "GET /nostore"),
                                    ("GET /nocache", "GET /nocache"), ("GET /vary", "GET /vary"), ("GET /to/301/cache", "GET /cache"),
                                    ("GET /to/301/cache", "GET /to/301/cache"), ("GET /a", "GET /a"),
                                    ("PUT /cache", "GET /cache"), ("HEAD /cache", "GET /cache"), ("DELETE /cache", "GET /cache"), ("GET /cache", "POST /cache"), ("GET /to/302/cache", "GET /to/302/cache")] {
                let cache = [URLCache(memoryCapacity: 1 << 22, diskCapacity: 0, diskPath: nil), URLCache(memoryCapacity: 1 << 22, diskCapacity: 0, diskPath: nil)]
                var index = 0
                try await compare("\(first) \(second) \(hasDelegate)", configure: { $0.urlCache = cache[index]; index += 1 },
                                  delegate: { self.delegate(without: hasDelegate ? [] : [#selector(URLSessionDataDelegate.urlSession(_:dataTask:willCacheResponse:completionHandler:))]) }) { session, url, delegate in
                    for text in [first, second] {
                        let words = text.components(separatedBy: " ")
                        try await self.finish(session.dataTask(with: self.request(url + words[1], method: words[0], body: words[0] == "POST" ? self.small : nil)), delegate!)
                    }
                    let last = self.request(url + second.components(separatedBy: " ")[1])
                    return "\(cache[index - 1].cachedResponse(for: last) != nil)"
                }
            }
        }
    }

    // MARK: dispositions, progress and resume data

    func testEachDisposition() async throws {
        for disposition in [URLSession.ResponseDisposition.allow, .cancel, .becomeDownload] {
            try await compare("\(disposition.rawValue)", ignoring: disposition == .cancel ? ["will cache"] : [], delegate: {
                let delegate = self.delegate()
                delegate.disposition = disposition
                return delegate
            }) { session, url, delegate in
                let task = session.dataTask(with: self.request(url + "/a"))
                try await self.finish(task, delegate!)
                // the metrics of a cancelled task depend on the time
                return ""
            }
        }
    }

    func testProgressAndTheCountsOfATask() async throws {
        try await compare("counts", delegate: { self.delegate() }) { session, url, delegate in
            let task = session.dataTask(with: self.request(url + "/a"))
            try await self.finish(task, delegate!)
            return "\(task.countOfBytesReceived) \(task.countOfBytesExpectedToReceive) \(task.progress.fractionCompleted) \(task.state.rawValue)"
        }
    }

    func testADownloadContinuesFromResumeData() async throws {
        let whole = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        for isPlain in [true, false] {
            let server = try LocalServer { request in
                var response = LocalServer.Response()
                response.headers = [("ETag", "\"one\""), ("Accept-Ranges", "bytes"), ("Last-Modified", "Wed, 21 Oct 2015 07:28:00 GMT")]
                if let range = request.headers["range"], let start = Int(range.dropFirst(6).dropLast()) {
                    response.status = 206
                    response.headers.append(("Content-Range", "bytes \(start)-\(whole.count - 1)/\(whole.count)"))
                    response.body = whole.subdata(in: start..<whole.count)
                } else {
                    response.body = whole
                    response.pause = 0.02
                }
                return response
            }
            defer { server.stop() }
            let delegate = self.delegate()
            let session = isPlain ? URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
                : ApproovService.makeSession(configuration: .ephemeral, delegate: delegate)
            defer { session.invalidateAndCancel() }
            let first = session.downloadTask(with: request(server.url + "/file"))
            first.resume()
            try await Task.sleep(nanoseconds: 300_000_000)
            let resumeData = await withCheckedContinuation { result in first.cancel { result.resume(returning: $0) } }
            let data = try XCTUnwrap(resumeData, "plain \(isPlain)")
            let result: (Data?, Error?) = await withCheckedContinuation { result in
                session.downloadTask(withResumeData: data) { location, _, error in
                    result.resume(returning: (location.flatMap { try? Data(contentsOf: $0) }, error))
                }.resume()
            }
            XCTAssertNil(result.1, "plain \(isPlain)")
            XCTAssertEqual(result.0, whole, "plain \(isPlain)")
            XCTAssertNotNil(server.requests.last?.headers["range"], "plain \(isPlain)")
            XCTAssertEqual(server.requests.last?.headers["x-app"], "1")
        }
    }

    // MARK: timeouts

    func testTimeouts() async throws {
        // the time that the server needs for the upload is longer than the timeout, but bytes move all the time
        let big = Data(count: 3_000_000)
        let cases: [(String, TimeInterval?, TimeInterval, Bool)] = [
            ("request", 1, 10, false), ("configuration", nil, 1, false), ("both", 4, 1, false), ("upload", 1, 10, true), ("upload on the configuration", nil, 1, true),
        ]
        for (name, onRequest, onConfiguration, isUpload) in cases {
            try await compare(name, configure: { $0.timeoutIntervalForRequest = onConfiguration }, readPause: isUpload ? 0.05 : 0) { session, url, _ in
                var request = self.request(url + (isUpload ? "/a" : "/slow"), method: isUpload ? "POST" : "GET")
                if let onRequest { request.timeoutInterval = onRequest }
                do {
                    let (data, _) = isUpload ? try await session.upload(for: request, from: big) : try await session.data(for: request)
                    return String(decoding: data, as: UTF8.self)
                } catch { return Self.describe(error) }
            }
        }
    }
}
#endif
