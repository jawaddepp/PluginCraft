import Foundation

enum PanelHTTPTransfer {
    static func load(_ request: URLRequest, limit: Int,
                     progress: (@Sendable (Int, Int?) -> Void)? = nil) async throws -> (body: Data, response: HTTPURLResponse) {
        try Task.checkCancellation()
        guard limit >= 0 else { throw TransferError.responseTooLarge }
        let transfer = Transfer(limit: limit, progress: progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(request, continuation: continuation)
            }
        } onCancel: {
            transfer.cancel()
        }
    }

    private enum TransferError: LocalizedError {
        case unsupportedResponse
        case responseTooLarge

        var errorDescription: String? {
            switch self {
            case .unsupportedResponse: "The panel’s network service returned an unsupported response."
            case .responseTooLarge: "The network response is too large."
            }
        }
    }

    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        typealias Reply = (body: Data, response: HTTPURLResponse)

        private let limit: Int
        private let progress: (@Sendable (Int, Int?) -> Void)?
        private let completionLock = NSLock()
        private var completed = false
        private var pending: (CheckedContinuation<Reply, any Error>, URLSession)?

        // URLSession delivers these fields' callbacks on the same serial delegate queue.
        private var response: HTTPURLResponse?
        private var body = Data()
        private var expectedLength: Int?
        private var lastReport = ContinuousClock().now

        init(limit: Int, progress: (@Sendable (Int, Int?) -> Void)?) {
            self.limit = limit
            self.progress = progress
        }

        func start(_ request: URLRequest, continuation: CheckedContinuation<Reply, any Error>) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = request.timeoutInterval
            configuration.timeoutIntervalForResource = 90
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .utility
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            var request = request
            request.httpShouldHandleCookies = false
            let task = session.dataTask(with: request)
            let shouldStart = completionLock.withLock {
                guard !completed else { return false }
                pending = (continuation, session)
                return true
            }
            if shouldStart {
                task.resume()
            } else {
                session.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
            }
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private var isActive: Bool {
            completionLock.withLock { !completed }
        }

        private func finish(_ result: Result<Reply, any Error>, reportFinal: Bool = false) {
            let saved: (CheckedContinuation<Reply, any Error>, URLSession)? = completionLock.withLock {
                guard !completed else { return nil }
                completed = true
                defer { pending = nil }
                return pending
            }
            guard let (continuation, session) = saved else { return }
            session.invalidateAndCancel()
            if reportFinal, case .success(let reply) = result {
                progress?(reply.body.count, reply.body.count)
            }
            continuation.resume(with: result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
            finish(.success((Data(), response)))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard isActive else {
                completionHandler(.cancel)
                return
            }
            guard let response = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(TransferError.unsupportedResponse))
                return
            }
            if (300...399).contains(response.statusCode) {
                completionHandler(.cancel)
                finish(.success((Data(), response)))
                return
            }
            let length = response.expectedContentLength
            guard length <= Int64(limit) else {
                completionHandler(.cancel)
                finish(.failure(TransferError.responseTooLarge))
                return
            }
            if length >= 0, response.value(forHTTPHeaderField: "Content-Encoding") == nil {
                expectedLength = Int(length)
            }
            self.response = response
            progress?(0, expectedLength)
            lastReport = ContinuousClock().now
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard isActive else { return }
            guard data.count <= limit - body.count else {
                finish(.failure(TransferError.responseTooLarge))
                return
            }
            body.append(data)
            guard let progress else { return }
            let now = ContinuousClock().now
            if lastReport.duration(to: now) >= .milliseconds(100) {
                progress(body.count, expectedLength)
                lastReport = now
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error {
                finish(.failure(error))
            } else if let response {
                finish(.success((body, response)), reportFinal: true)
            } else {
                finish(.failure(TransferError.unsupportedResponse))
            }
        }
    }
}
