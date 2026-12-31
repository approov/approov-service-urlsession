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

import Foundation

/// An HTTP server on this device for tests. It answers each path as the function of the test decides.
final class LocalServer: @unchecked Sendable {
    struct Request {
        let method: String
        let path: String
        // by lower-case name
        let headers: [String: String]
        let body: Data
    }

    struct Response {
        var status = 200
        var headers: [(String, String)] = []
        var body = Data()
        // the time before the answer
        var delay: TimeInterval = 0
        // the body is sent in parts of this size with a pause after each
        var part = 1 << 16
        var pause: TimeInterval = 0
        // the number of times that the body is sent
        var repeats = 1
    }

    private let socketDescriptor: Int32
    let port: Int
    private let lock = NSLock()
    private var log: [Request] = []
    private var isStopped = false
    private let answer: (Request) -> Response
    // reads a request body slowly, as a slow network does
    private let readPause: TimeInterval

    var url: String { return "http://127.0.0.1:\(port)" }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    init(readPause: TimeInterval = 0, answer: @escaping (Request) -> Response) throws {
        self.answer = answer
        self.readPause = readPause
        socketDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let descriptor = socketDescriptor
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                guard bind(descriptor, pointer, length) == 0, listen(descriptor, 64) == 0 else { return -1 }
                return getsockname(descriptor, pointer, &length)
            }
        }
        guard result == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(descriptor, nil, nil)
                guard connection >= 0 else { return }
                var on: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self.serve(connection) }
            }
        }
    }

    func stop() {
        lock.lock()
        let first = !isStopped
        isStopped = true
        lock.unlock()
        if first { shutdown(socketDescriptor, SHUT_RDWR); close(socketDescriptor) }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        var buffer = Data()
        func more() -> Bool {
            var bytes = [UInt8](repeating: 0, count: 1 << 16)
            let count = read(connection, &bytes, bytes.count)
            guard count > 0 else { return false }
            buffer.append(contentsOf: bytes[..<count])
            return true
        }
        func line() -> String? {
            while true {
                if let end = buffer.range(of: Data("\r\n".utf8)) {
                    let text = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                    buffer = Data(buffer[end.upperBound...])
                    return text
                }
                guard more() else { return nil }
            }
        }
        func take(_ count: Int) -> Data? {
            while buffer.count < count {
                if readPause > 0 { Thread.sleep(forTimeInterval: readPause) }
                guard more() else { return nil }
            }
            let taken = Data(buffer.prefix(count))
            buffer = Data(buffer.dropFirst(count))
            return taken
        }
        while let first = line() {
            let words = first.components(separatedBy: " ")
            guard words.count == 3 else { return }
            var headers: [String: String] = [:]
            while let text = line(), !text.isEmpty {
                guard let colon = text.firstIndex(of: ":") else { continue }
                headers[text[..<colon].lowercased()] = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            var body = Data()
            if headers["transfer-encoding"]?.lowercased() == "chunked" {
                while let size = line().flatMap({ Int($0, radix: 16) }) {
                    guard let chunk = take(size), take(2) != nil else { return }
                    if size == 0 { break }
                    body.append(chunk)
                }
            } else if let size = headers["content-length"].flatMap({ Int($0) }) {
                guard let all = take(size) else { return }
                body = all
            }
            let request = Request(method: words[0], path: words[1], headers: headers, body: body)
            lock.lock(); log.append(request); lock.unlock()
            guard send(answer(request), to: connection, isHead: request.method == "HEAD") else { return }
        }
    }

    private func send(_ response: Response, to connection: Int32, isHead: Bool) -> Bool {
        if response.delay > 0 { Thread.sleep(forTimeInterval: response.delay) }
        var head = "HTTP/1.1 \(response.status) Status\r\nContent-Length: \(response.body.count * response.repeats)\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        func put(_ data: Data) -> Bool {
            var sent = 0
            while sent < data.count {
                let count = data.withUnsafeBytes { write(connection, $0.baseAddress! + sent, data.count - sent) }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
        guard put(Data((head + "\r\n").utf8)) else { return false }
        if isHead { return true }
        for _ in 0..<response.repeats {
            var start = 0
            while start < response.body.count {
                let end = min(start + response.part, response.body.count)
                guard put(response.body.subdata(in: start..<end)) else { return false }
                start = end
                if response.pause > 0 { Thread.sleep(forTimeInterval: response.pause) }
            }
        }
        return true
    }
}
