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

import Combine
import Foundation

/**
 * ApproovDataTaskPublisher publishes the result of one request. Each subscription makes its own data task on
 * the session when its subscriber first asks for data, so the request is processed as for any other task: not
 * on the thread of the caller, and with the error of the package if the package fails it.
 */
struct ApproovDataTaskPublisher: Publisher {
    typealias Output = URLSession.DataTaskPublisher.Output
    typealias Failure = Error

    let request: URLRequest
    let session: ApproovURLSession

    func receive<S: Subscriber>(subscriber: S) where S.Input == Output, S.Failure == Failure {
        subscriber.receive(subscription: DataTaskSubscription(request: request, session: session, subscriber: subscriber))
    }

    private final class DataTaskSubscription<S: Subscriber>: Subscription where S.Input == Output, S.Failure == Failure {
        private let request: URLRequest
        private let session: ApproovURLSession

        // guards the subscriber, which is nil after the result or a cancellation, and the task
        private let lock = NSLock()
        private var subscriber: S?
        private var task: URLSessionDataTask?

        init(request: URLRequest, session: ApproovURLSession, subscriber: S) {
            self.request = request
            self.session = session
            self.subscriber = subscriber
        }

        func request(_ demand: Subscribers.Demand) {
            lock.lock()
            guard demand > .none, subscriber != nil, task == nil else {
                lock.unlock()
                return
            }
            // the task keeps the subscription until it completes
            let task = session.dataTask(with: request) { data, response, error in
                self.complete(data: data, response: response, error: error)
            }
            self.task = task
            lock.unlock()
            // a cancellation that comes first leaves nothing to resume
            task.resume()
        }

        func cancel() {
            lock.lock()
            let task = self.task
            let subscriber = self.subscriber
            self.subscriber = nil
            lock.unlock()
            task?.cancel()
            // released outside the lock
            _ = subscriber
        }

        private func complete(data: Data?, response: URLResponse?, error: Error?) {
            lock.lock()
            let subscriber = self.subscriber
            self.subscriber = nil
            lock.unlock()
            guard let subscriber else {
                return
            }
            if let error {
                subscriber.receive(completion: .failure(error))
            } else if let response {
                _ = subscriber.receive((data: data ?? Data(), response: response))
                subscriber.receive(completion: .finished)
            } else {
                subscriber.receive(completion: .failure(URLError(.badServerResponse)))
            }
        }
    }
}
