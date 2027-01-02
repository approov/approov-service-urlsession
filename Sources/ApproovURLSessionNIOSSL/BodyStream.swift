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

/// The background thread that reads the body streams of all sessions.
private final class BodyThread: Thread, @unchecked Sendable {
    static let shared: BodyThread = {
        let thread = BodyThread()
        thread.name = "ApproovService.bodies"
        thread.qualityOfService = .userInitiated
        thread.start()
        thread.ready.wait()
        return thread
    }()

    private let ready = DispatchSemaphore(value: 0)
    // it is set before the semaphore, and does not change after that
    private var runLoop: CFRunLoop?

    override func main() {
        runLoop = CFRunLoopGetCurrent()
        // without a source, the run loop ends
        RunLoop.current.add(NSMachPort(), forMode: .default)
        ready.signal()
        while true { CFRunLoopRun() }
    }

    func perform(_ work: @escaping @Sendable () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { autoreleasepool(invoking: work) }
        CFRunLoopWakeUp(runLoop)
    }
}

/// Reads one body stream of the app in parts. It must be closed.
final class BodyStream: NSObject, StreamDelegate, @unchecked Sendable {
    /// The most bytes of one part.
    static let partSize = 1 << 16

    // these are used only on the background thread
    private let stream: InputStream
    private var completion: (@Sendable (Result<Data?, Error>) -> Void)?
    private var isOpen = false
    private var isClosed = false
    // the stream has data or its end, and gives no other event before the next read
    private var isReadable = false
    private var isEnded = false
    private var hasFailed = false

    init(_ stream: InputStream) { self.stream = stream }

    /// Gets the next part, or nil at the end. The closure is called on the background thread, and not after close.
    func read(_ completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
        BodyThread.shared.perform { [self] in
            guard !isClosed else { return }
            self.completion = completion
            if !isOpen {
                isOpen = true
                stream.delegate = self
                stream.schedule(in: .current, forMode: .default)
                stream.open()
            }
            readPart()
        }
    }

    /// Closes the stream.
    func close() {
        BodyThread.shared.perform { [self] in
            guard !isClosed else { return }
            isClosed = true
            completion = nil
            if isOpen {
                stream.delegate = nil
                stream.remove(from: .current, forMode: .default)
            }
            stream.close()
        }
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        if event.contains(.hasBytesAvailable) { isReadable = true }
        if event.contains(.endEncountered) { isEnded = true }
        if event.contains(.errorOccurred) { hasFailed = true }
        autoreleasepool { readPart() }
    }

    // reads only after an event, so that this does not wait for data
    private func readPart() {
        guard let completion else { return }
        let result: Result<Data?, Error>
        if hasFailed {
            result = .failure(stream.streamError ?? URLError(.requestBodyStreamExhausted))
        } else if isReadable {
            isReadable = false
            var part = Data(count: Self.partSize)
            let count = part.withUnsafeMutableBytes { bytes in
                bytes.bindMemory(to: UInt8.self).baseAddress.map { stream.read($0, maxLength: Self.partSize) } ?? -1
            }
            guard count >= 0 else {
                hasFailed = true
                return readPart()
            }
            if count == 0 { isEnded = true }
            result = .success(count == 0 ? nil : part.prefix(count))
        } else if isEnded {
            result = .success(nil)
        } else {
            return
        }
        self.completion = nil
        completion(result)
    }
}
#endif
