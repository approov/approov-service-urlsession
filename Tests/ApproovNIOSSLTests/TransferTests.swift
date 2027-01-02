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

/// The delegate of one task, which can wait in its first call with data.
private final class TaskDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let gate: DispatchSemaphore?
    private var received = Data()
    private var file: Data?
    private var error: Error?
    private var isDone = false
    private var isWaiting: Bool

    /// With a gate, the first call with data waits for it.
    init(gate: DispatchSemaphore? = nil) {
        self.gate = gate
        isWaiting = gate != nil
    }

    var data: Data { lock.withLock { received } }
    /// The bytes that are in the file of a download so far.
    private(set) var writtenCount: Int64 {
        get { lock.withLock { written } }
        set { lock.withLock { written = newValue } }
    }
    private var written: Int64 = 0
    /// The content of the complete file of a download.
    var content: Data? { lock.withLock { file } }
    var isEnded: Bool { lock.withLock { isDone } }
    var code: URLError.Code? { lock.withLock { (error as? URLError)?.code } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let mustWait = lock.withLock { () -> Bool in
            received.append(data)
            defer { isWaiting = false }
            return isWaiting
        }
        if mustWait { gate?.wait() }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) { writtenCount = totalBytesWritten }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let content = try? Data(contentsOf: location)
        lock.withLock { file = content }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock { self.error = error; isDone = true }
    }
}

/// Downloads, and the transfer of a response in parts.
final class TransferTests: NIOSSLTestCase, @unchecked Sendable {
    private func request(_ server: Loopback, _ path: String = "/", timeout: TimeInterval = 20) -> URLRequest {
        var request = server.request(path: path)
        request.setValue(nil, forHTTPHeaderField: "Approov-Token")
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

    // the memory that the process uses, in bytes
    private func memory() throws -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Int64(info.phys_footprint)
    }

    // runs a case with each HTTP version, and gives a session of each kind, or only the one from makeNIOSSLSession
    private func each(onlyNIO: Bool = false, _ respond: @escaping Respond,
                      _ body: (Loopback, URLSession, String) async throws -> Void) async throws {
        for http2 in [false, true] {
            for isNIO in onlyNIO ? [true] : [false, true] {
                let server = try await Loopback.start(respond: respond, http2: http2)
                let session = isNIO ? self.session(server) : ApproovService.makeSession(configuration: .ephemeral)
                try await body(server, session, "\(isNIO ? "makeNIOSSLSession" : "makeSession") \(http2)")
                session.invalidateAndCancel()
                try await server.server.close().get()
            }
        }
    }

    // MARK: responses in parts

    // URLSession holds the first bytes of a response without a type
    private static let binary = [("Content-Type", "application/octet-stream")]

    func testTheFirstPartComesBeforeTheLast() async throws {
        try initialize()
        try await each({ _ in Answer(headers: Self.binary, parts: ["first"], isComplete: false) }) { server, session, name in
            let task = session.dataTask(with: request(server)), delegate = TaskDelegate()
            task.delegate = delegate
            task.resume()
            await wait("the first part \(name)") { !delegate.data.isEmpty }
            XCTAssertEqual(String(decoding: delegate.data, as: UTF8.self), "first", name)
            XCTAssertEqual((task.response as? HTTPURLResponse)?.statusCode, 200, name)
            XCTAssertFalse(delegate.isEnded, name)
            task.cancel()
            await wait("the end \(name)") { delegate.isEnded }
            XCTAssertEqual(delegate.code, .cancelled, name)
        }
    }

    func testAConnectionThatClosesInTheMiddleOfAResponse() async throws {
        try initialize()
        try await each({ _ in Answer(headers: Self.binary, parts: ["first"], pause: 0.1, isComplete: false, closes: true) }) { server, session, name in
            let task = session.dataTask(with: request(server)), delegate = TaskDelegate()
            task.delegate = delegate
            task.resume()
            await wait("the end \(name)") { delegate.isEnded }
            XCTAssertEqual(delegate.code, .networkConnectionLost, name)
            // URLSession can drop the data that a URLProtocol gives immediately before an error
            let received = String(decoding: delegate.data, as: UTF8.self)
            XCTAssertTrue("first".hasPrefix(received), "\(name) \(received)")
        }
    }

    // a task from makeSession fails here, because URLSession counts the time that the delegate takes
    func testADelegateThatReadsSlowly() async throws {
        try initialize()
        let size = 300_000_000
        try await each(onlyNIO: true, { $0.head.uri == "/large" ? Answer(size: size) : Answer() }) { server, session, name in
            // the time without progress is shorter than the time that the delegate takes
            let gate = DispatchSemaphore(value: 0)
            let task = session.dataTask(with: request(server, "/large", timeout: 1)), delegate = TaskDelegate(gate: gate)
            task.delegate = delegate
            let before = try memory()
            task.resume()
            await wait("the first part \(name)") { !delegate.data.isEmpty }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            XCTAssertLessThan(try memory() - before, 50_000_000, name)
            let sent = server.capture.sentCount
            XCTAssertLessThan(sent, size / 3, name)
            XCTAssertFalse(delegate.isEnded, "\(name) \(String(describing: delegate.code))")
            XCTAssertNil(task.error, name)
            gate.signal()
            // the transfer continues
            await wait("more data \(name)", 20) { server.capture.sentCount > sent + 1 << 24 || delegate.isEnded }
            XCTAssertFalse(delegate.isEnded, "\(name) \(String(describing: delegate.code))")
            task.cancel()
            let (data, _) = try await session.data(for: request(server))
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok", name)
        }
    }

    func testTheWindowsOfHTTP2() async throws {
        try initialize()
        let server = try await Loopback.start(http2: true), session = self.session(server)
        let (data, _) = try await session.data(for: request(server))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
        XCTAssertEqual(server.capture.clientSettings.last { $0.parameter == .initialWindowSize }?.value, 1 << 21)
        // the client adds to the window after the first data
        await wait("the window of the connection") { server.capture.connectionWindow > 10_000_000 }
        session.invalidateAndCancel()
        try await server.server.close().get()
    }

    // a response can be complete while its transfer is stopped, and then the connection must read again
    func testTheNextRequestAfterAStoppedTransfer() async throws {
        try initialize()
        let size = 3_000_000
        try await each({ $0.head.uri == "/large" ? Answer(size: size) : Answer() }) { server, session, name in
            for _ in 0..<3 {
                let gate = DispatchSemaphore(value: 0)
                let task = session.dataTask(with: request(server, "/large")), delegate = TaskDelegate(gate: gate)
                task.delegate = delegate
                task.resume()
                await wait("the first part \(name)") { !delegate.data.isEmpty }
                try await Task.sleep(nanoseconds: 300_000_000)
                gate.signal()
                await wait("the end \(name)") { delegate.isEnded }
                XCTAssertEqual(delegate.data.count, size, name)
                XCTAssertNil(delegate.code, name)
                let (data, _) = try await session.data(for: request(server))
                XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok", name)
            }
            XCTAssertEqual(server.capture.connections, 1, name)
        }
    }

    // MARK: downloads

    func testADownloadToAFile() async throws {
        try initialize()
        let content = Data((0..<3_000_000).map { UInt8(97 + $0 % 23) })
        try await each({ _ in Answer(bytes: Array(content)) }) { server, session, name in
            let task = session.downloadTask(with: request(server)), delegate = TaskDelegate()
            task.delegate = delegate
            task.resume()
            await wait("the end \(name)") { delegate.isEnded }
            XCTAssertNil(delegate.code, name)
            XCTAssertTrue(delegate.content == content, "\(name) \(delegate.content?.count ?? -1)")
            XCTAssertEqual(delegate.writtenCount, Int64(content.count), name)
            try assertSigned(try XCTUnwrap(server.capture.heads.first), name)
        }
    }

    // gives the first part of a file, and then the rest of it to a request with a range
    private static func answer(_ request: ServerRequest, _ first: String, _ last: String) -> Answer {
        let count = first.utf8.count + last.utf8.count
        let fields = [("ETag", "\"1\""), ("Last-Modified", "Thu, 01 Jan 2026 00:00:00 GMT"), ("Accept-Ranges", "bytes")]
        guard let range = request.head.headers.first(name: "range"), let start = Int(range.dropFirst("bytes=".count).prefix { $0.isNumber }) else {
            return Answer(headers: fields, parts: [first], isComplete: false)
        }
        return Answer(status: 206, headers: fields + [("Content-Range", "bytes \(start)-\(count - 1)/\(count)")],
                      parts: [String(decoding: (first + last).utf8.dropFirst(start), as: UTF8.self)])
    }

    func testAResumedDownload() async throws {
        try initialize()
        // the server adds 10 bytes to the length of a body that is not complete
        let first = String(repeating: "a", count: 500_000), last = "0123456789"
        for isRedirected in [false, true] {
            let target = try await Loopback.start(respond: { Self.answer($0, first, last) })
            let location = "https://localhost:\(target.port)/file"
            try await each({ request in
                guard isRedirected, request.head.headers.contains(name: "range") else { return Self.answer(request, first, last) }
                return Answer(status: 302, headers: [("Location", location)])
            }) { server, session, text in
                let name = "\(text) \(isRedirected)", count = target.capture.heads.count
                let task = session.downloadTask(with: request(server, "/file")), delegate = TaskDelegate()
                task.delegate = delegate
                task.resume()
                await wait("the first part \(name)") { delegate.writtenCount > 0 }
                let data = await task.cancelByProducingResumeData()
                let resumed = session.downloadTask(withResumeData: try XCTUnwrap(data, name)), other = TaskDelegate()
                resumed.delegate = other
                resumed.resume()
                await wait("the end \(name)") { other.isEnded }
                XCTAssertNil(other.code, name)
                XCTAssertTrue(other.content == Data((first + last).utf8), "\(name) \(other.content?.count ?? -1)")
                let head = try XCTUnwrap(server.capture.heads.last, name)
                XCTAssertTrue(head.headers.contains(name: "range"), name)
                try assertSigned(head, name)
                let heads = target.capture.heads.dropFirst(count)
                XCTAssertEqual(heads.count, isRedirected ? 1 : 0, name)
                for head in heads {
                    XCTAssertTrue(head.headers.contains(name: "range"), name)
                    for header in ["approov-token", "approov-status", "approov-traceid", "signature", "signature-input", "content-digest"] {
                        XCTAssertFalse(head.headers.contains(name: header), "\(name) \(header)")
                    }
                }
            }
            try await target.server.close().get()
        }
    }
}
#endif
