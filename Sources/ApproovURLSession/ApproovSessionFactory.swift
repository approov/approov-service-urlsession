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

import Foundation

extension ApproovService {
    /**
     * Makes a URLSession whose requests are protected by Approov. Use its standard methods. On watchOS and for a
     * background session, the session checks the connections only. Your app then calls signRequest immediately
     * before it sends each request.
     *
     * This method never fails. Your app can call it before initialize, and requests after initialize are then
     * protected. On watchOS, do not send a request on the session before initialize. Keep one session for the
     * whole life of your app. When you do not need a session anymore, invalidate it, as with any URLSession.
     *
     * @param configuration is the configuration, which is copied, so a later change to it has no effect
     * @param delegate is the delegate of the session, or nil for none
     * @param delegateQueue is the queue for the delegate calls and completion handlers, or nil for a new serial queue
     * @return the session
     */
    public static func makeSession(configuration: URLSessionConfiguration = .default, delegate: URLSessionDelegate? = nil,
                                   delegateQueue: OperationQueue? = nil) -> URLSession {
        let copy = configuration.copy() as? URLSessionConfiguration ?? configuration
        #if os(watchOS)
        return makeDirectSession(configuration: copy, delegate: delegate, delegateQueue: delegateQueue)
        #else
        // a configuration from another session of the package has the protocol of that session
        copy.protocolClasses = copy.protocolClasses?.filter { !ApproovProtocolClasses.contains($0) }
        if copy.identifier != nil {
            log(.error, "ApproovService: makeSession: a background session is not supported, its requests get no Approov protection")
            return makeDirectSession(configuration: copy, delegate: delegate, delegateQueue: delegateQueue)
        }
        let context = ApproovSessionContext(configuration: copy, delegate: delegate)
        return makeProtectedSession(context, delegateQueue: delegateQueue)
        #endif
    }

    #if !os(watchOS)
    static func makeProtectedSession(_ context: ApproovSessionContext, delegateQueue: OperationQueue?) -> URLSession {
        let copy = context.configuration
        let outer = copy.copy() as? URLSessionConfiguration ?? copy
        outer.protocolClasses = [context.linkProtocolClass()] + (copy.protocolClasses ?? [])
        // the transport uses the cache of the app
        outer.urlCache = nil
        let session = URLSession(configuration: outer, delegate: ApproovProtectedSessionDelegate(context: context),
                                 delegateQueue: delegateQueue)
        context.session = session
        return session
    }
    #endif

    /**
     * Makes a session that sends its requests itself, as watchOS and a background session need. It checks its
     * connections against the pins.
     */
    static func makeDirectSession(configuration: URLSessionConfiguration, delegate: URLSessionDelegate?,
                                  delegateQueue: OperationQueue?) -> URLSession {
        return URLSession(configuration: configuration, delegate: ApproovDirectSessionDelegate(appDelegate: delegate),
                          delegateQueue: delegateQueue)
    }
}
