import Foundation

enum PanelHTTPTransfer {
    // Keep the verifier and CDN connections reusable across files. Cookies, credentials
    // and HTTP cache remain disabled, and each task has its own body limit.
    private static let transport: (session: URLSession, delegate: Delegate) = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 240
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        let delegate = Delegate()
        return (URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue), delegate)
    }()

    static func load(_ request: URLRequest, limit: Int,
                     progress: (@Sendable (Int, Int?) -> Void)? = nil,
                     retriesAssetRequest: Bool = false) async throws -> (body: Data, response: HTTPURLResponse) {
        let delay: Duration
        do {
            let reply = try await loadOnce(request, limit: limit, progress: progress)
            guard retriesAssetRequest, request.httpMethod == "GET",
                  let retryDelay = retryDelay(for: reply.response) else { return reply }
            delay = retryDelay
        } catch let error as URLError where retriesAssetRequest && request.httpMethod == "GET" &&
            [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {
            delay = .milliseconds(500)
        }
        try await Task.sleep(for: delay)
        return try await loadOnce(request, limit: limit, progress: progress)
    }

    private static func retryDelay(for response: HTTPURLResponse) -> Duration? {
        guard [429, 502, 503, 504].contains(response.statusCode) else { return nil }
        if let retryAfter = response.value(forHTTPHeaderField: "Retry-After") {
            // Leave longer server delays to the caller. Never retry earlier than requested.
            guard let seconds = Int(retryAfter.trimmingCharacters(in: .whitespaces)), (0...5).contains(seconds) else { return nil }
            return .milliseconds(max(500, seconds * 1_000))
        }
        return .milliseconds(500)
    }

    private static func loadOnce(_ request: URLRequest, limit: Int,
                                 progress: (@Sendable (Int, Int?) -> Void)?) async throws -> Transfer.Reply {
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

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var transfers: [Int: Transfer] = [:]

        func register(_ transfer: Transfer, for task: URLSessionTask) {
            lock.withLock { transfers[task.taskIdentifier] = transfer }
        }

        func remove(_ task: URLSessionTask) {
            lock.withLock { transfers[task.taskIdentifier] = nil }
        }

        private func transfer(for task: URLSessionTask) -> Transfer? {
            lock.withLock { transfers[task.taskIdentifier] }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
            transfer(for: task)?.redirected(response)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let transfer = transfer(for: dataTask) else { completionHandler(.cancel); return }
            transfer.receive(response, completion: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            transfer(for: dataTask)?.receive(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            transfer(for: task)?.complete(error)
        }
    }

    private final class Transfer: @unchecked Sendable {
        typealias Reply = (body: Data, response: HTTPURLResponse)

        private let limit: Int
        private let progress: (@Sendable (Int, Int?) -> Void)?
        private let completionLock = NSLock()
        private var completed = false
        private var pending: (CheckedContinuation<Reply, any Error>, URLSessionDataTask)?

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
            var request = request
            request.httpShouldHandleCookies = false
            let task = transport.session.dataTask(with: request)
            let shouldStart = completionLock.withLock {
                guard !completed else { return false }
                pending = (continuation, task)
                transport.delegate.register(self, for: task)
                return true
            }
            if shouldStart {
                task.resume()
            } else {
                task.cancel()
                continuation.resume(throwing: CancellationError())
            }
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private var isActive: Bool {
            completionLock.withLock { !completed }
        }

        private func finish(_ result: Result<Reply, any Error>, taskCompleted: Bool = false) {
            let saved: (CheckedContinuation<Reply, any Error>, URLSessionDataTask)? = completionLock.withLock {
                guard !completed else { return nil }
                completed = true
                defer { pending = nil }
                return pending
            }
            guard let (continuation, task) = saved else { return }
            transport.delegate.remove(task)
            if !taskCompleted { task.cancel() }
            if taskCompleted, case .success(let reply) = result {
                progress?(reply.body.count, reply.body.count)
            }
            continuation.resume(with: result)
        }

        func redirected(_ response: HTTPURLResponse) {
            finish(.success((Data(), response)))
        }

        func receive(_ response: URLResponse, completion completionHandler: (URLSession.ResponseDisposition) -> Void) {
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

        func receive(_ data: Data) {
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

        func complete(_ error: (any Error)?) {
            if let error {
                finish(.failure(error), taskCompleted: true)
            } else if let response {
                finish(.success((body, response)), taskCompleted: true)
            } else {
                finish(.failure(TransferError.unsupportedResponse), taskCompleted: true)
            }
        }
    }
}
