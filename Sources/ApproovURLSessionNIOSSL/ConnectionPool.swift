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
import ApproovURLSessionPackage
import NIOCore
import NIOHTTP1

/// The connections of one session, and the requests that wait for one. Everything here runs on the event loop.
final class ConnectionPool: @unchecked Sendable {
    /// The most connections with HTTP/1.1 at one time.
    static let limit = 6
    /// The most new connections that a request can lose while it is processed.
    static let lostPlaceLimit = 3

    let loop: EventLoop
    let check: IndependentCheck
    let idleTimeout: TimeInterval
    let clock: @Sendable () -> UInt64
    private let connect: @Sendable (Connection) -> Void
    private(set) var connections: [Connection] = []
    // the next request is the first one
    private(set) var waiting: [RequestOperation] = []
    // these have a place on a connection, look for new pins, or wait for a body stream
    private var processing: [RequestOperation] = []
    private var lastID = 0
    // nil while the version of the server is not known
    private var isHTTP1: Bool?
    private var isEnded = false
    private var isServing = false
    private var mustServe = false

    /// Creates a pool. The closure starts to open a connection.
    init(loop: EventLoop, check: IndependentCheck, mode: HTTPMode, idleTimeout: TimeInterval, clock: @escaping @Sendable () -> UInt64,
         connect: @escaping @Sendable (Connection) -> Void) {
        self.loop = loop
        self.check = check
        self.idleTimeout = idleTimeout
        self.clock = clock
        self.connect = connect
        isHTTP1 = mode == .http1 ? true : nil
    }

    // MARK: requests

    func submit(_ operation: RequestOperation) {
        loop.preconditionInEventLoop()
        guard !isEnded else { return operation.finish(.failure(CancellationError())) }
        operation.pool = self
        waiting.append(operation)
        serve()
    }

    // Processes a request, and then sends it at once if it still has its place. Another connection needs new signatures,
    // and the processing can change the pins.
    private func process(_ operation: RequestOperation, on connection: Connection) {
        guard !operation.needsBody else { return getBody(for: operation) }
        connection.reserve(operation)
        run(operation) { message in
            connection.release(operation)
            self.retireOldConnections()
            if connection.canSend { return connection.send(operation, message) }
            if connection.isRetired, !operation.isOnUsedConnection {
                operation.lostPlaces += 1
                guard operation.lostPlaces < Self.lostPlaceLimit else { return operation.finish(.failure(TransportError.connectionLost)) }
            }
            self.waiting.insert(operation, at: 0)
            connection.rest()
        }
    }

    // Gets the body stream of a request before its processing, because the app can take longer than the signatures are
    // valid. The request has no place on a connection during this time, and looks for a connection after it.
    private func getBody(for operation: RequestOperation) {
        waiting.removeAll { $0 === operation }
        processing.append(operation)
        operation.getBody {
            self.processing.removeAll { $0 === operation }
            self.waiting.insert(operation, at: 0)
            self.serve()
        }
    }

    // The connection check refused the connection for a request. The SDK gives new pins only with a token fetch, which is
    // part of the processing, so a request that was not processed gets new pins first.
    private func refused(_ operation: RequestOperation, by connection: Connection) {
        guard operation.isProcessed else { return run(operation) { _ in self.refused(operation, by: connection) } }
        waiting.removeAll { $0 === operation }
        if connection.generation == check.generation() { return operation.finish(.failure(TransportError.refused)) }
        waiting.append(operation)
    }

    private func run(_ operation: RequestOperation, _ completion: @escaping (Message) -> Void) {
        waiting.removeAll { $0 === operation }
        processing.append(operation)
        operation.run { result in
            self.processing.removeAll { $0 === operation }
            operation.isProcessed = true
            switch result {
            case .success(let message): completion(message)
            case .failure(let error): operation.finish(.failure(error))
            }
            self.serve()
        }
    }

    /// Ends the wait of a request that has finished.
    func remove(_ operation: RequestOperation) {
        waiting.removeAll { $0 === operation }
        processing.removeAll { $0 === operation }
        guard let connection = operation.opening else { return }
        operation.opening = nil
        connection.opener = nil
        // the connection continues for the requests that wait for it
        if !waiting.contains(where: { $0.opening == nil }) { connection.close() }
    }

    /// A connection lost a request, which is sent again if that does no harm or if the server did not process it.
    func lost(_ operation: RequestOperation, _ error: Error, isUnprocessed: Bool) {
        let reported = Self.reported(error)
        guard reported as? TransportError == .connectionLost, operation.isOnUsedConnection, !operation.isAnswered, !operation.isSentAgain,
              [.GET, .HEAD].contains(operation.method) || isUnprocessed, !isEnded else {
            return operation.finish(.failure(reported))
        }
        operation.isSentAgain = true
        // only a new connection, which can be one that opens for another request
        operation.oldestConnection = (connections.filter { $0.isOpen }.map { $0.id } + [operation.lastConnection]).max().map { $0 + 1 } ?? 0
        waiting.insert(operation, at: 0)
        serve()
    }

    // the error for the app does not depend on the layer that failed
    private static func reported(_ error: Error) -> Error {
        if error is TransportError || error is CancellationError { return error }
        if let error = error as? HTTPParserError, error != .invalidEOFState { return TransportError.badResponse }
        return TransportError.connectionLost
    }

    // MARK: connections

    func opened(_ connection: Connection) {
        isHTTP1 = connection.isHTTP1
        if let opener = connection.opener {
            connection.opener = nil
            opener.opening = nil
            // the pins can have changed during the check, and then the request waits for another connection
            if connection.generation == check.generation() { process(opener, on: connection) }
        }
        serve()
        connection.rest()
    }

    func failedToOpen(_ connection: Connection, _ error: Error) {
        connections.removeAll { $0 === connection }
        let isRefused = connection.isAccepted == false
        let error = isRefused ? TransportError.refused : error
        if let opener = connection.opener {
            connection.opener = nil
            opener.opening = nil
            isRefused ? refused(opener, by: connection) : opener.finish(.failure(error))
        }
        // the requests that waited for this connection have their own timeout
        var isTimeout = error as? TransportError == .timedOut
        if case ChannelError.connectTimeout = error { isTimeout = true }
        let isReplaced = connections.contains { !$0.isRetired && ($0.isOpen || !isRefused) }
        if !isTimeout, !isReplaced {
            for operation in waiting where operation.opening == nil && operation.oldestConnection <= connection.id {
                isRefused ? refused(operation, by: connection) : operation.finish(.failure(error))
            }
        }
        serve()
    }

    func closed(_ connection: Connection) {
        connections.removeAll { $0 === connection }
        serve()
    }

    /// Closes the connections, and fails the requests.
    func end() {
        loop.preconditionInEventLoop()
        isEnded = true
        for operation in waiting + processing { operation.finish(.failure(CancellationError())) }
        for connection in connections { connection.close(CancellationError()) }
    }

    // MARK: the choice of a connection

    /// Sends the requests that can go out, and opens the connections that the others need.
    func serve() {
        // a call from inside, such as for a connection that closes, runs after this one
        mustServe = true
        guard !isServing else { return }
        isServing = true
        while mustServe, !isEnded {
            mustServe = false
            serveOnce()
        }
        isServing = false
    }

    private func retireOldConnections() {
        // this waits while the SDK gives new pins, which is short
        let generation = check.generation()
        for connection in connections where connection.isOpen && (connection.generation != generation || connection.isExpired) {
            connection.retire()
        }
    }

    private func serveOnce() {
        guard !waiting.isEmpty else { return }
        retireOldConnections()
        for operation in waiting {
            guard let connection = connections.first(where: { $0.canSend && $0.id >= operation.oldestConnection }) else { continue }
            if let opening = operation.opening {
                // that connection stays for a later request
                operation.opening = nil
                opening.opener = nil
            }
            process(operation, on: connection)
        }
        let unassigned = waiting.filter { $0.opening == nil }
        if isHTTP1 == true {
            var unused = connections.filter { !$0.isOpen && !$0.isRetired && $0.opener == nil }
            for operation in unassigned {
                if let index = unused.firstIndex(where: { $0.id >= operation.oldestConnection }) {
                    unused.remove(at: index)
                } else if connections.filter({ !$0.isRetired }).count < Self.limit {
                    open(for: operation)
                }
            }
        } else if let operation = unassigned.first(where: { operation in
            !connections.contains { !$0.isRetired && $0.id >= operation.oldestConnection }
        }) {
            // one connection is enough for HTTP/2, and it tells the version if that is not known
            open(for: operation)
        }
    }

    private func open(for operation: RequestOperation) {
        lastID += 1
        let connection = Connection(id: lastID, pool: self, timeout: operation.timeout)
        connections.append(connection)
        connection.opener = operation
        operation.opening = connection
        connect(connection)
    }
}
#endif
