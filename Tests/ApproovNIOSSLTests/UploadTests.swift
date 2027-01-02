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

#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
@testable import ApproovURLSessionPackage
import ApproovURLSessionNIOSSL

/// The delegate of one task. It gives the body streams, and keeps what the task reports.
private class UploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Redirect = (inout URLRequest) -> Void
    private let lock = NSLock()
    private var streams: [InputStream?]
    private let redirect: Redirect
    private var received = Data()
    private var reports: [[Int64]] = []
    private var asked = 0
    private var failure: NSError?
    private var isDone = false
    private var kept: ((InputStream?) -> Void)?

    /// Gives these streams, one each time. After the last one, it does not answer.
    init(streams: [InputStream?] = [], redirect: @escaping Redirect = { _ in }) {
        self.streams = streams
        self.redirect = redirect
    }

    var body: String { lock.withLock { String(decoding: received, as: UTF8.self) } }
    /// The sizes of each report: the part, the parts so far, and the body.
    var progress: [[Int64]] { lock.withLock { reports } }
    var askedCount: Int { lock.withLock { asked } }
    var error: NSError? { lock.withLock { failure } }
    var code: URLError.Code? { (error as? URLError)?.code }
    var isEnded: Bool { lock.withLock { isDone } }
    /// Answers the question that had no stream.
    func give(_ stream: InputStream) { lock.withLock { kept }?(stream) }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        let next = lock.withLock { () -> InputStream?? in
            asked += 1
            if streams.isEmpty {
                kept = completionHandler
                return nil
            }
            return .some(streams.removeFirst())
        }
        if let next { completionHandler(next) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        lock.withLock { reports.append([bytesSent, totalBytesSent, totalBytesExpectedToSend]) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var next = request
        redirect(&next)
        completionHandler(next)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { lock.withLock { received.append(data) } }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock { failure = error as NSError?; isDone = true }
    }
}

/// The delegate of a task that becomes a download when its response arrives.
private final class DownloadingDelegate: UploadDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let fileLock = NSLock()
    private var file: String?
    /// The content of the complete file.
    var content: String? { fileLock.withLock { file } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) { completionHandler(.becomeDownload) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let content = (try? Data(contentsOf: location)).map { String(decoding: $0, as: UTF8.self) }
        fileLock.withLock { file = content }
    }
}

/// Counts how many times the package processes a request.
private final class ProcessingCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() -> ApproovDecision {
        lock.withLock { count += 1 }
        return .proceed
    }
}

/// The uploads of a session from makeNIOSSLSession. Most cases run also on a session from makeSession, and the results
/// must be the same.
final class UploadTests: NIOSSLTestCase, @unchecked Sendable {
    private enum Kind: CaseIterable { case data, file, stream, dataTask }

    // what a server got
    private struct Received: Equatable {
        let method: String
        let uri: String
        let body: String
        let length: [String]
        let coding: [String]
        // the parts of the request that a signature covers
        let covered: String
    }

    // the result of one upload
    private struct Result: Equatable {
        var status: Int?
        var body = ""
        var domain: String?
        var code: Int?
        var asked = 0
        // the last report, and if the parts of each report have the correct sum
        var progress: [Int64] = []
        var isSumCorrect = true
        var received: [Received] = []
    }

    private func request(_ server: Loopback, _ path: String = "/", _ method: String = "POST", timeout: TimeInterval = 20) -> URLRequest {
        var request = server.request(path: path)
        request.setValue(nil, forHTTPHeaderField: "Approov-Token")
        request.httpMethod = method
        request.timeoutInterval = timeout
        return request
    }

    private func wait(_ name: String, _ seconds: TimeInterval = 10, line: UInt = #line, until isTrue: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !isTrue() {
            guard Date() < end else { return XCTFail("time passed: \(name)", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // runs a case with each HTTP version, and gives a session of each kind: first the one from makeSession
    private func each(_ respond: @escaping Respond = { _ in Answer() }, answersHead: @escaping AnswersHead = { _ in false },
                      _ body: (Loopback, [URLSession], Bool) async throws -> Void) async throws {
        for http2 in [false, true] {
            let server = try await Loopback.start(respond: respond, answersHead: answersHead, http2: http2)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            let sessions = [ApproovService.makeSession(configuration: configuration), self.session(server)]
            try await body(server, sessions, http2)
            sessions.forEach { $0.invalidateAndCancel() }
            try await server.server.close().get()
        }
    }

    private func upload(_ kind: Kind, _ content: Data, _ request: URLRequest, on session: URLSession, file: URL) -> URLSessionTask {
        var request = request
        switch kind {
        case .data: return session.uploadTask(with: request, from: content)
        case .file: return session.uploadTask(with: request, fromFile: file)
        case .stream: return session.uploadTask(withStreamedRequest: request)
        case .dataTask:
            request.httpBodyStream = InputStream(data: content)
            return session.dataTask(with: request)
        }
    }

    // Sends the same upload on each session, and checks that the results are the same. With isRedirected, the signatures can
    // cover other headers of the body. With isChanged, the delegate sends another body to the target of the redirect.
    @discardableResult
    private func compare(_ server: Loopback, _ sessions: [URLSession], _ kind: Kind, _ content: Data, _ request: URLRequest, _ name: String,
                         isRedirected: Bool = false, isChanged: Bool = false,
                         redirect: @escaping UploadDelegate.Redirect = { _ in }, line: UInt = #line) async throws -> Result {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try content.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var results: [Result] = []
        for (index, session) in sessions.enumerated() {
            let count = server.capture.requests.count
            let task = upload(kind, content, request, on: session, file: file)
            let delegate = UploadDelegate(streams: (0..<3).map { _ in InputStream(data: content) }, redirect: redirect)
            task.delegate = delegate
            task.resume()
            await wait("the end: \(name)", 30, line: line) { delegate.isEnded }
            var result = Result(status: (task.response as? HTTPURLResponse)?.statusCode, body: delegate.body, domain: delegate.error?.domain,
                                code: delegate.error?.code, asked: delegate.askedCount, progress: Array((delegate.progress.last ?? []).dropFirst()))
            var total: Int64 = 0
            for report in delegate.progress {
                // the count starts again when the body is sent again
                total = report[1] == report[0] ? report[0] : total + report[0]
                if total != report[1] { result.isSumCorrect = false }
            }
            result.received = try server.capture.requests.dropFirst(count).map { got in
                // the body of the delegate can have a digest, and the signatures of makeSession are not checked for it
                let isOther = isChanged && got.head.uri == "/end"
                if !isOther || index == 1 { try assertSigned(got.head, name, line: line) }
                if !isOther { XCTAssertFalse(got.head.headers.contains(name: "content-digest"), name, line: line) }
                let input = try XCTUnwrap(got.head.headers.first(name: "signature-input"), name, line: line)
                var covered = String(input.prefix { $0 != ")" })
                if isRedirected {
                    // URLSession adds these headers itself
                    for header in ["content-type", "content-length"] { covered = covered.replacingOccurrences(of: " \"\(header)\"", with: "") }
                }
                // the codec of the server adds the coding with HTTP/2
                let coding = got.head.version.major == 2 ? [] : got.head.headers["transfer-encoding"]
                return Received(method: got.head.method.rawValue, uri: got.head.uri, body: got.body, length: got.head.headers["content-length"],
                                coding: coding, covered: covered)
            }
            if isChanged {
                result.progress = []
                result.isSumCorrect = true
            }
            results.append(result)
        }
        // URLSession sometimes gives no report for a small body
        var expected = results[0]
        if expected.progress.isEmpty { expected.progress = results[1].progress }
        // not XCTAssertEqual, which writes the bodies
        XCTAssertTrue(expected == results[1], "\(name): \(results.map(describe))", line: line)
        return results[1]
    }

    private func describe(_ result: Result) -> String {
        let received = result.received.map { "\($0.method) \($0.uri) \($0.body.utf8.count) \($0.length) \($0.coding) \($0.covered)" }
        return "\(result.status ?? 0) \(result.domain ?? "") \(result.code ?? 0) asked \(result.asked) \(result.progress) \(result.isSumCorrect) \(received)"
    }

    // gives some bytes, and then nothing, but does not end
    private func stream(thatStopsAfter text: String) throws -> (InputStream, OutputStream) {
        var input: InputStream?, output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 1 << 16, inputStream: &input, outputStream: &output)
        let source = try XCTUnwrap(output)
        source.open()
        XCTAssertEqual(source.write(Array(text.utf8), maxLength: text.utf8.count), text.utf8.count)
        return (try XCTUnwrap(input), source)
    }

    // MARK: the body

    func testEachKindOfUpload() async throws {
        try initialize()
        try await each { server, sessions, http2 in
            for size in [0, 11, 300_000] {
                // the content does not repeat with the size of a part, so that parts in a wrong order are found
                let content = Data((0..<size).map { UInt8(97 + $0 % 23) }), text = String(decoding: content, as: UTF8.self)
                for method in ["POST", "PUT", "PATCH", "DELETE"] {
                    for kind in Kind.allCases {
                        let name = "\(kind) \(method) \(size) \(http2)"
                        let result = try await compare(server, sessions, kind, content, request(server, "/", method), name)
                        XCTAssertEqual(result.status, 200, name)
                        XCTAssertEqual(result.body, "ok", name)
                        let hasLength = kind == .data || kind == .file
                        XCTAssertEqual(result.progress, size == 0 ? [] : [Int64(size), hasLength ? Int64(size) : -1], name)
                        XCTAssertTrue(result.isSumCorrect, name)
                        let received = try XCTUnwrap(result.received.first, name)
                        XCTAssertTrue(received.body == text, "\(name) \(received.body.utf8.count)")
                        XCTAssertEqual(received.length, hasLength ? [String(size)] : [], name)
                        XCTAssertEqual(received.coding, hasLength || http2 ? [] : ["chunked"], name)
                    }
                }
            }
        }
    }

    func testTheLengthOfTheApp() async throws {
        try initialize()
        let content = Data("hello world".utf8)
        try await each { server, sessions, http2 in
            for length in [5, 20, 11] {
                let name = "\(length) \(http2)", path = "/\(length)"
                var request = self.request(server, path)
                request.setValue(String(length), forHTTPHeaderField: "Content-Length")
                let stream = InputStream(data: content), delegate = UploadDelegate(streams: [stream])
                let task = sessions[1].uploadTask(withStreamedRequest: request)
                task.delegate = delegate
                task.resume()
                await wait("the end \(name)") { delegate.isEnded }
                XCTAssertEqual(delegate.code, length == 11 ? nil : .requestBodyStreamExhausted, name)
                XCTAssertEqual(server.capture.requests.filter { $0.head.uri == path }.map { $0.body }, length == 11 ? ["hello world"] : [], name)
                await wait("the stream closes \(name)") { stream.streamStatus == .closed }
                let (data, _) = try await sessions[1].data(for: self.request(server, "/next", "GET"))
                XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok", name)
            }
            XCTAssertEqual(server.capture.requests.map { $0.head.uri }, ["/next", "/next", "/11", "/next"], "\(http2)")
        }
    }

    func testAGETWithABody() async throws {
        try initialize()
        try await each { server, sessions, http2 in
            for method in ["GET", "HEAD"] {
                for kind in Kind.allCases {
                    let name = "\(kind) \(method) \(http2)", file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try Data("body".utf8).write(to: file)
                    defer { try? FileManager.default.removeItem(at: file) }
                    let delegate = UploadDelegate(streams: [InputStream(data: Data("body".utf8))])
                    let task = upload(kind, Data("body".utf8), request(server, "/", method), on: sessions[1], file: file)
                    task.delegate = delegate
                    task.resume()
                    await wait("the end \(name)") { delegate.isEnded }
                    XCTAssertEqual(delegate.code, .dataLengthExceedsMaximum, name)
                }
            }
            XCTAssertEqual(server.capture.connections, 0, "\(http2)")
        }
    }

    // MARK: redirects

    func testRedirectsOfUploads() async throws {
        try initialize()
        let content = Data("upload body".utf8)
        try await each({ request in
            guard let status = Int(request.head.uri.dropFirst()) else { return Answer() }
            return Answer(status: status, headers: [("Location", "/end")], parts: ["moved"])
        }) { server, sessions, http2 in
            for status in [302, 303, 307] {
                for kind in Kind.allCases {
                    for method in ["POST", "PUT"] {
                        let name = "\(status) \(kind) \(method) \(http2)"
                        let result = try await compare(server, sessions, kind, content, request(server, "/\(status)", method), name, isRedirected: true)
                        XCTAssertEqual(result.status, 200, name)
                        let hasBody = status == 307 || (status == 302 && method == "PUT")
                        XCTAssertEqual(result.received.map { $0.body }, ["upload body", hasBody ? "upload body" : ""], name)
                        XCTAssertEqual(result.received.last?.method, hasBody ? method : "GET", name)
                    }
                    // the delegate sends another body
                    let name = "\(status) \(kind) \(http2)"
                    let changed = try await compare(server, sessions, kind, content, request(server, "/\(status)"), "changed \(name)",
                                                    isRedirected: true, isChanged: true, redirect: {
                        $0.httpMethod = "POST"
                        $0.httpBody = Data("other".utf8)
                    })
                    XCTAssertEqual(changed.received.last?.body, "other", name)
                    XCTAssertEqual(changed.received.last?.length, ["5"], name)
                }
            }
        }
    }

    func testADelegateThatGivesAStreamToARedirect() async throws {
        try initialize()
        let content = Data("upload body".utf8)
        try await each({ request in
            guard let status = Int(request.head.uri.dropFirst()) else { return Answer() }
            return Answer(status: status, headers: [("Location", "/end")], parts: ["moved"])
        }) { server, sessions, http2 in
            for status in [303, 307] {
                for kind in Kind.allCases {
                    let name = "\(status) \(kind) \(http2)"
                    let result = try await compare(server, sessions, kind, content, request(server, "/\(status)"), name,
                                                   isRedirected: true, isChanged: true, redirect: {
                        $0.httpMethod = "PUT"
                        $0.httpBodyStream = InputStream(data: Data("other".utf8))
                        $0.setValue("5", forHTTPHeaderField: "Content-Length")
                    })
                    XCTAssertEqual(result.status, 200, name)
                    XCTAssertEqual(result.received.map { $0.body }, ["upload body", "other"], name)
                    XCTAssertEqual(result.received.last?.method, "PUT", name)
                    XCTAssertEqual(result.received.last?.length, ["5"], name)
                    // only the first stream of an upload of a stream
                    XCTAssertEqual(result.asked, kind == .stream ? 1 : 0, name)
                }
            }
        }
    }

    // URLSession sends a part of the stream with HTTP/1.1, so this case has no comparison
    func testADelegateThatGivesAStreamWithAnotherLength() async throws {
        try initialize()
        let content = Data("upload body".utf8), file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try content.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await each({ $0.head.uri == "/307" ? Answer(status: 307, headers: [("Location", "/end")]) : Answer() }) { server, sessions, http2 in
            for kind in [Kind.data, .file] {
                for other in ["short", "a longer body"] {
                    let name = "\(kind) \(other) \(http2)"
                    let delegate = UploadDelegate(redirect: { $0.httpBodyStream = InputStream(data: Data(other.utf8)) })
                    let task = upload(kind, content, request(server, "/307"), on: sessions[1], file: file)
                    task.delegate = delegate
                    task.resume()
                    await wait("the end \(name)") { delegate.isEnded }
                    XCTAssertEqual(delegate.code, .requestBodyStreamExhausted, name)
                    XCTAssertEqual(delegate.askedCount, 0, name)
                }
            }
            XCTAssertFalse(server.capture.heads.contains { $0.uri == "/end" }, "\(http2)")
        }
    }

    // MARK: streams that fail

    func testThereIsNoStreamForARedirect() async throws {
        try initialize()
        try await each({ $0.head.uri == "/end" ? Answer() : Answer(status: 307, headers: [("Location", "/end")]) }) { server, sessions, http2 in
            for session in sessions {
                let delegate = UploadDelegate(streams: [InputStream(data: Data("body".utf8)), nil])
                let task = session.uploadTask(withStreamedRequest: request(server))
                task.delegate = delegate
                task.resume()
                await wait("the end \(http2)") { delegate.isEnded }
                XCTAssertEqual(delegate.code, .requestBodyStreamExhausted, "\(http2)")
            }
            XCTAssertFalse(server.capture.heads.contains { $0.uri == "/end" }, "\(http2)")
        }
    }

    // with HTTP/2, URLSession does not give the error of the stream
    func testAStreamWithAnError() async throws {
        try initialize()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try await each { server, sessions, http2 in
            for session in sessions {
                let delegate = UploadDelegate(streams: [try XCTUnwrap(InputStream(url: missing))])
                let task = session.uploadTask(withStreamedRequest: request(server))
                task.delegate = delegate
                task.resume()
                await wait("the end \(http2)") { delegate.isEnded }
                XCTAssertEqual(delegate.error?.domain, http2 ? NSURLErrorDomain : NSPOSIXErrorDomain, "\(http2)")
                XCTAssertEqual(delegate.error?.code, http2 ? NSURLErrorNetworkConnectionLost : Int(ENOENT), "\(http2)")
            }
            XCTAssertTrue(server.capture.requests.isEmpty, "\(http2)")
        }
    }

    func testAStreamThatStops() async throws {
        try initialize()
        try await each { server, sessions, http2 in
            // URLSession can complete the request of a task that ended when its stream ends, so these stay open until the check
            var outputs: [OutputStream] = []
            for end in ["timeout", "cancel"] {
                for (index, session) in sessions.enumerated() {
                    let name = "\(end) \(index) \(http2)"
                    let (input, output) = try stream(thatStopsAfter: "hello world"), delegate = UploadDelegate(streams: [input])
                    let task = session.uploadTask(withStreamedRequest: request(server, timeout: end == "timeout" ? 1 : 20))
                    task.delegate = delegate
                    task.resume()
                    await wait("the first part \(name)") { !delegate.progress.isEmpty || delegate.isEnded }
                    XCTAssertFalse(delegate.isEnded, name)
                    if end == "cancel" { task.cancel() }
                    // the end of the stream of a cancelled task is not the end of the body
                    if end == "cancel", index == 1 { output.close() } else { outputs.append(output) }
                    await wait("the end \(name)") { delegate.isEnded }
                    XCTAssertEqual(delegate.code, end == "cancel" ? .cancelled : .timedOut, name)
                    if index == 1 { await wait("the stream closes \(name)") { input.streamStatus == .closed } }
                }
            }
            // a request that was completed needs some time to arrive
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(server.capture.requests.isEmpty, "\(http2)")
            outputs.forEach { $0.close() }
        }
    }

    // redirects to /end; an idle HTTP/1.1 connection then closes after one second
    private let redirectsOnce: Respond = { request in
        if request.head.uri != "/redirected" { return Answer() }
        return Answer(status: 307, headers: [("Location", "/end")] + (request.head.version.major == 2 ? [] : [("Keep-Alive", "timeout=1")]))
    }

    // The time without progress does not count while the delegate has no stream yet, and the package processes the request
    // after that. A task from makeSession fails with timedOut here.
    func testADelegateThatGivesTheStreamLate() async throws {
        try initialize()
        try await each(redirectsOnce) { server, sessions, http2 in
            let processed = ProcessingCount()
            ApproovService.setRequestDecider { _ in processed.add() }
            let delegate = UploadDelegate(streams: [InputStream(data: Data("body".utf8))])
            let task = sessions[1].uploadTask(withStreamedRequest: request(server, "/redirected", timeout: 1))
            task.delegate = delegate
            task.resume()
            await wait("the second question \(http2)") { delegate.askedCount == 2 }
            try await Task.sleep(nanoseconds: 2_500_000_000)
            XCTAssertFalse(delegate.isEnded, "\(http2)")
            XCTAssertEqual(processed.value, 1, "\(http2)")
            delegate.give(InputStream(data: Data("late".utf8)))
            await wait("the end \(http2)") { delegate.isEnded }
            XCTAssertNil(delegate.error, "\(http2)")
            XCTAssertEqual(processed.value, 2, "\(http2)")
            let last = try XCTUnwrap(server.capture.requests.last)
            XCTAssertEqual(last.body, "late", "\(http2)")
            try assertSigned(last.head, "\(http2)")
            XCTAssertEqual(server.capture.requests.map { $0.connection }, http2 ? [0, 0] : [0, 1], "\(http2)")
        }
    }

    func testACancelWhileTheDelegateHasNoStream() async throws {
        try initialize()
        try await each({ $0.head.uri == "/redirected" ? Answer(status: 307, headers: [("Location", "/end")]) : Answer() }) { server, sessions, http2 in
            let delegate = UploadDelegate(streams: [InputStream(data: Data("body".utf8))])
            let task = sessions[1].uploadTask(withStreamedRequest: request(server, "/redirected"))
            task.delegate = delegate
            task.resume()
            await wait("the second question \(http2)") { delegate.askedCount == 2 }
            task.cancel()
            await wait("the end \(http2)") { delegate.isEnded }
            XCTAssertEqual(delegate.code, .cancelled, "\(http2)")
            delegate.give(InputStream(data: Data("late".utf8)))
            try await Task.sleep(nanoseconds: 200_000_000)
            let (data, _) = try await sessions[1].data(for: request(server, "/next", "GET"))
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok", "\(http2)")
            XCTAssertEqual(server.capture.requests.map { $0.head.uri }, ["/redirected", "/next"], "\(http2)")
            XCTAssertEqual(server.capture.connections, 1, "\(http2)")
        }
    }

    // MARK: an early answer

    func testAnAnswerBeforeTheUploadIsComplete() async throws {
        try initialize()
        try await each(answersHead: { $0.uri == "/early" }) { server, sessions, http2 in
            let (input, output) = try stream(thatStopsAfter: "hello world"), delegate = UploadDelegate(streams: [input])
            let task = sessions[1].uploadTask(withStreamedRequest: request(server, "/early"))
            task.delegate = delegate
            task.resume()
            await wait("the end \(http2)") { delegate.isEnded }
            XCTAssertNil(delegate.error, "\(http2)")
            XCTAssertEqual((task.response as? HTTPURLResponse)?.statusCode, 200, "\(http2)")
            XCTAssertEqual(delegate.body, "ok", "\(http2)")
            await wait("the stream closes \(http2)") { input.streamStatus == .closed }
            output.close()
            let (data, _) = try await sessions[1].data(for: request(server, "/next", "GET"))
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok", "\(http2)")
            XCTAssertEqual(server.capture.requests.map { $0.head.uri }, ["/early", "/next"], "\(http2)")
            // only a stream of HTTP/2 can be reset alone
            XCTAssertEqual(server.capture.requests.map { $0.connection }, http2 ? [0, 0] : [0, 1], "\(http2)")
        }
    }

    // the data task is completed then, but the request and its body continue
    func testAnUploadThatBecomesADownload() async throws {
        try initialize()
        // URLSession holds a response without a type
        let answer = Answer(headers: [("Content-Type", "application/octet-stream")], parts: ["first", "second"], pause: 0.5)
        try await each({ _ in answer }, answersHead: { _ in true }) { server, sessions, http2 in
            for (index, session) in sessions.enumerated() {
                let name = "\(index) \(http2)"
                let (input, output) = try stream(thatStopsAfter: "hello world"), delegate = DownloadingDelegate(streams: [input])
                let task = session.uploadTask(withStreamedRequest: request(server))
                task.delegate = delegate
                task.resume()
                await wait("the download starts \(name)") { task.state == .completed }
                XCTAssertFalse(delegate.isEnded, name)
                output.close()
                await wait("the end \(name)") { delegate.isEnded }
                XCTAssertNil(delegate.error, name)
                XCTAssertEqual(delegate.content, "firstsecond", name)
            }
        }
    }
}
#endif
