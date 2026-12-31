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

import Approov
import Foundation

/**
 * ApproovPins holds the pins that the package read last from the SDK. It also counts the changes after which
 * a connection that is already open can be one that the current pins do not accept. URLSession checks a
 * connection only when it opens, so ApproovURLSession compares this count to know when to use new connections.
 */
enum ApproovPins {
    // guards the state below, and is held while the SDK gives the pins so that older pins never replace newer ones
    private static let lock = NSLock()

    // the pins for each host, or nil if they are not read, the last read failed or a pin is not valid
    private static var pins: [String: [String]]?

    // the last pins that were rejected because one is not valid, which are logged once
    private static var rejected: [String: [String]]?

    // the number of changes that need new connections
    private static var changes = 0

    // the number of changes that need new connections
    static var connectionGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return changes
    }

    // tells if a pin is the base64 form of a SHA-256 hash
    private static func isValid(_ pin: String) -> Bool {
        guard let hash = Data(base64Encoded: pin) else {
            return false
        }
        return hash.count == 32 && hash.base64EncodedString() == pin
    }

    // reads the pins from the SDK, which the caller does while it holds the lock
    private static func readLocked() {
        var latest = Approov.getPins("public-key-sha256")
        if let read = latest, !read.values.joined().allSatisfy(isValid) {
            if rejected != read {
                ApproovService.log(.error, "ApproovService: a pin from the Approov SDK is not valid, so no pins are used")
            }
            rejected = read
            latest = nil
        } else {
            rejected = nil
        }
        if let latest, latest != pins {
            // this is also the case after a failed read, when connections could open without a pin check
            changes += 1
            ApproovService.log(.debug, "ApproovService: pins updated")
        }
        // pins that were read earlier are not used after a failed read
        pins = latest
    }

    /// Reads the pins from the SDK. Pins that are the same as those in use change nothing.
    static func read() {
        lock.lock()
        defer { lock.unlock() }
        readLocked()
    }

    /**
     * Gets the pins in use. While there are none, they are first read again from the SDK.
     *
     * @return the pins for each host, or nil if they cannot be read
     */
    static func current() -> [String: [String]]? {
        lock.lock()
        defer { lock.unlock() }
        if pins?.isEmpty ?? true {
            readLocked()
        }
        return pins
    }

    /// Makes later tasks use new connections, because an open connection can be one that was not checked.
    static func requireNewConnections() {
        lock.lock()
        defer { lock.unlock() }
        changes += 1
    }

    static func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        pins = nil
        rejected = nil
        changes = 0
    }
}
