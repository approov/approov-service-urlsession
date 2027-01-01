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

/// What the package keeps for one session of the app. The delegate of that session owns it.
final class ApproovSessionContext {
    /// A copy of the configuration of the app. The transport uses it.
    let configuration: URLSessionConfiguration
    let transport: ApproovTransport
    #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
    /// The route of a session of the optional product, or nil for any other session. It is set before the session is made.
    var independent: IndependentRoute?
    #endif
    /// The session of the app. It is set immediately after it is created.
    weak var session: URLSession?

    private let lock = NSLock()
    private var appDelegate: URLSessionDelegate?
    private var linkedClass: AnyClass?

    init(configuration: URLSessionConfiguration, delegate: URLSessionDelegate?) {
        self.configuration = configuration
        self.appDelegate = delegate
        self.transport = ApproovTransport(configuration: configuration)
    }

    deinit { end() }

    /// The delegate of the app, or nil if there is none or the session is invalid.
    var delegate: URLSessionDelegate? {
        lock.lock()
        defer { lock.unlock() }
        return appDelegate
    }

    /// Gets the URLProtocol class for the session of this context.
    func linkProtocolClass() -> AnyClass {
        let linked: AnyClass = ApproovProtocolClasses.link(to: self)
        lock.lock()
        linkedClass = linked
        lock.unlock()
        return linked
    }

    /// Ends what the package made for the session, when the session is invalid.
    func end() {
        lock.lock()
        let released: AnyClass? = linkedClass
        let delegate = appDelegate
        linkedClass = nil
        appDelegate = nil
        lock.unlock()
        // released outside the lock
        _ = delegate
        transport.end()
        #if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
        independent?.transport.end()
        #endif
        if let released {
            ApproovProtocolClasses.release(released)
        }
    }
}

/// The subclasses of ApproovURLProtocol. URLSession does not tell a protocol which session it works for, so each
/// session has its own subclass. A session object can keep its classes after it is invalid, so a class is never
/// freed. It is used again for a later session, so there are only as many classes as sessions in use at one time.
enum ApproovProtocolClasses {
    private struct Link { weak var context: ApproovSessionContext? }

    private static let lock = NSLock()
    private static var links: [ObjectIdentifier: Link] = [:]
    // the oldest one is used first
    private static var unused: [AnyClass] = []
    private static var count = 0

    static func link(to context: ApproovSessionContext) -> AnyClass {
        lock.lock()
        defer { lock.unlock() }
        let linked: AnyClass = unused.isEmpty ? create() : unused.removeFirst()
        links[ObjectIdentifier(linked)] = Link(context: context)
        return linked
    }

    static func release(_ linked: AnyClass) {
        lock.lock()
        defer { lock.unlock() }
        links[ObjectIdentifier(linked)] = nil
        unused.append(linked)
    }

    /// Gets the context of the session that uses a class, or nil if no valid session uses it.
    static func context(of linked: AnyClass) -> ApproovSessionContext? {
        lock.lock()
        defer { lock.unlock() }
        return links[ObjectIdentifier(linked)]?.context
    }

    /// Tells if a class is one of these subclasses.
    static func contains(_ candidate: AnyClass) -> Bool {
        return class_getSuperclass(candidate) == ApproovURLProtocol.self
    }

    /// The number of classes that exist, for tests.
    static var countForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    // makes a new class, which the caller asks for while it holds the lock
    private static func create() -> AnyClass {
        while true {
            count += 1
            // nil means that the name is in use, such as by a second copy of the package in the app
            if let created: AnyClass = objc_allocateClassPair(ApproovURLProtocol.self, "ApproovURLProtocol_\(count)", 0) {
                objc_registerClassPair(created)
                return created
            }
        }
    }
}
#endif
