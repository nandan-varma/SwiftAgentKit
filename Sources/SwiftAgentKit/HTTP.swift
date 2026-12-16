import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Case-insensitive HTTP header fields.
public struct HTTPHeaders: Sendable, Hashable, ExpressibleByDictionaryLiteral {
    private var storage: [String: String]

    /// Creates headers from ordered name-value pairs. Later fields with the same name replace earlier ones.
    public init(_ fields: [(name: String, value: String)] = []) {
        var storage: [String: String] = [:]
        for field in fields {
            storage[field.name.lowercased()] = field.value
        }
        self.storage = storage
    }

    /// Creates headers from a dictionary. Names are matched case-insensitively.
    public init(_ dictionary: [String: String]) {
        var storage: [String: String] = [:]
        for (name, value) in dictionary {
            storage[name.lowercased()] = value
        }
        self.storage = storage
    }

    /// Creates headers from a dictionary literal.
    public init(dictionaryLiteral elements: (String, String)...) {
        self.init(elements.map { (name: $0.0, value: $0.1) })
    }

    /// Accesses a header by case-insensitive name.
    public subscript(name: String) -> String? {
        get { storage[name.lowercased()] }
        set { storage[name.lowercased()] = newValue }
    }

    /// Whether no headers are present.
    public var isEmpty: Bool {
        storage.isEmpty
    }

    /// Lowercased header names in sorted order.
    public var names: [String] {
        storage.keys.sorted()
    }

    /// The fields as a plain dictionary with lowercased names.
    public var dictionary: [String: String] {
        storage
    }
}

/// A transport-independent HTTP request.
public struct HTTPRequest: Sendable, Hashable {
    /// HTTP method such as `GET` or `POST`.
    public var method: String
    /// Request URL.
    public var url: URL
    /// Case-insensitive request headers.
    public var headers: HTTPHeaders
    /// Optional request body bytes.
    public var body: Data?

    /// Creates an HTTP request.
    public init(method: String = "GET", url: URL, headers: HTTPHeaders = HTTPHeaders(), body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// A complete non-streamed HTTP response.
public struct HTTPResponse: Sendable, Hashable {
    /// HTTP status code.
    public let statusCode: Int
    /// Case-insensitive response headers.
    public let headers: HTTPHeaders
    /// Complete response body bytes.
    public let body: Data

    /// Creates a complete HTTP response.
    public init(statusCode: Int, headers: HTTPHeaders, body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// A single-consumer asynchronous sequence of response body byte chunks.
public struct HTTPByteStream: AsyncSequence, Sendable {
    /// Element type: one chunk of response body bytes.
    public typealias Element = Data
    private let stream: AsyncThrowingStream<Data, Error>

    /// Wraps an existing asynchronous byte stream.
    public init(_ stream: AsyncThrowingStream<Data, Error>) {
        self.stream = stream
    }

    /// Creates a byte stream from a continuation-building closure.
    public init(_ build: @escaping @Sendable (AsyncThrowingStream<Data, Error>.Continuation) -> Void) {
        self.stream = AsyncThrowingStream(bufferingPolicy: .unbounded, build)
    }

    /// Creates an async iterator over body bytes.
    public func makeAsyncIterator() -> AsyncThrowingStream<Data, Error>.AsyncIterator {
        stream.makeAsyncIterator()
    }

    /// Collects all remaining bytes, enforcing a maximum total size.
    ///
    /// - Parameter maxBytes: Maximum total bytes accepted. Defaults to the JSON document limit.
    /// - Returns: All remaining body bytes.
    /// - Throws: ``AIError`` with kind ``AIError/Kind/streamCapacity`` when the limit is exceeded,
    ///   or the underlying stream's error.
    public func collect(maxBytes: Int = JSONParsingLimits.default.maxBytes) async throws -> Data {
        var result = Data()
        for try await chunk in self {
            guard result.count + chunk.count <= maxBytes else {
                throw AIError(kind: .streamCapacity, message: "HTTP response body exceeded the maximum size of \(maxBytes) bytes.")
            }
            result.append(chunk)
        }
        return result
    }
}

/// HTTP response status and headers followed by a streaming body.
public struct HTTPStreamResponse: Sendable {
    /// HTTP status code.
    public let statusCode: Int
    /// Case-insensitive response headers.
    public let headers: HTTPHeaders
    /// Streaming response body.
    public let body: HTTPByteStream

    /// Creates a streaming HTTP response.
    public init(statusCode: Int, headers: HTTPHeaders, body: HTTPByteStream) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// An injectable HTTP transport used by provider adapters.
public protocol HTTPTransport: Sendable {
    /// Sends a request and buffers the complete response body.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
    /// Sends a request and returns status, headers and a streaming body.
    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse
}

/// A `URLSession`-backed ``HTTPTransport`` implemented without Darwin-only `bytes(for:)`.
///
/// Streaming uses one `URLSessionDataDelegate` bridge with a bounded byte buffer. When the
/// consumer is too slow and the buffer would drop bytes, the request is cancelled and the
/// stream throws an ``AIError`` with kind ``AIError/Kind/streamCapacity``.
public struct URLSessionHTTPTransport: HTTPTransport, Sendable {
    private let session: URLSession
    private let maxResponseBytes: Int

    /// Creates a transport that owns a session built from the supplied configuration.
    ///
    /// - Parameters:
    ///   - configuration: Session configuration copied for each request.
    ///   - maxResponseBytes: Maximum buffered response body size accepted by `send(_:)`.
    ///     Defaults to `JSONParsingLimits.default.maxBytes` (1 MiB).
    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        maxResponseBytes: Int = JSONParsingLimits.default.maxBytes
    ) {
        self.session = URLSession(configuration: configuration)
        self.maxResponseBytes = maxResponseBytes
    }

    /// Creates a transport that sends requests through an existing session.
    ///
    /// Each request uses a per-request session copied from the supplied session's configuration
    /// so that a private delegate can enforce redirect and response-size policies.
    ///
    /// - Parameters:
    ///   - session: Session whose configuration is copied for each request.
    ///   - maxResponseBytes: Maximum buffered response body size accepted by `send(_:)`.
    ///     Defaults to `JSONParsingLimits.default.maxBytes` (1 MiB).
    public init(
        session: URLSession,
        maxResponseBytes: Int = JSONParsingLimits.default.maxBytes
    ) {
        self.session = session
        self.maxResponseBytes = maxResponseBytes
    }

    /// Sends a request and buffers the complete response body.
    ///
    /// Cross-origin redirects (scheme, host or port changes) are rejected with a transport
    /// `AIError`, and the body is capped while reading so an oversized response is not
    /// downloaded in full.
    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if Task.isCancelled {
            throw CancellationError()
        }
        guard maxResponseBytes > 0 else {
            throw AIError(kind: .configuration, message: "URLSessionHTTPTransport.maxResponseBytes must be greater than zero.")
        }
        let delegate = URLSessionBufferedDelegate(originalURL: request.url, maxBytes: maxResponseBytes)
        let requestSession = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
        let task = requestSession.dataTask(with: makeURLRequest(request))
        delegate.attach(task: task, session: requestSession)
        task.resume()
        do {
            return try await withTaskCancellationHandler {
                try await delegate.waitForResponse()
            } onCancel: {
                delegate.cancel()
            }
        } catch {
            requestSession.invalidateAndCancel()
            if error is CancellationError {
                throw CancellationError()
            }
            if let aiError = error as? AIError {
                throw aiError
            }
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AIError(kind: .transport, message: "The HTTP request failed.")
        }
    }

    /// Sends a request and streams the response body through a bounded byte buffer.
    public func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        if Task.isCancelled {
            throw CancellationError()
        }
        // URLSession may deliver bursty body chunks before the consumer attaches its
        // iterator (especially on Linux); keep a bounded but generous chunk buffer.
        let (byteStream, byteContinuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        let delegate = URLSessionStreamDelegate(continuation: byteContinuation, originalURL: request.url)
        let configuration = session.configuration
        let streamSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = streamSession.dataTask(with: makeURLRequest(request))
        delegate.attach(task: task, session: streamSession)
        byteContinuation.onTermination = { [weak delegate] _ in
            delegate?.cancel()
        }
        task.resume()
        do {
            let head = try await withTaskCancellationHandler {
                try await delegate.waitForHead()
            } onCancel: {
                delegate.cancel()
            }
            return HTTPStreamResponse(
                statusCode: head.statusCode,
                headers: head.headers,
                body: HTTPByteStream(byteStream)
            )
        } catch {
            byteContinuation.finish(throwing: error)
            streamSession.invalidateAndCancel()
            if error is CancellationError {
                throw error
            }
            if let aiError = error as? AIError {
                throw aiError
            }
            throw AIError(kind: .transport, message: "The HTTP stream failed before receiving response headers.")
        }
    }

    private func makeURLRequest(_ request: HTTPRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for name in request.headers.names {
            if let value = request.headers[name] {
                urlRequest.setValue(value, forHTTPHeaderField: name)
            }
        }
        return urlRequest
    }
}

private func makeHTTPHeaders(from http: HTTPURLResponse) -> HTTPHeaders {
    HTTPHeaders(http.allHeaderFields.reduce(into: [String: String]()) { result, entry in
        if let name = entry.key as? String, let value = entry.value as? String {
            result[name] = value
        } else if let name = entry.key as? String {
            result[name] = String(describing: entry.value)
        }
    })
}

private enum HTTPRedirectPolicy {
    static func rejectionError(originalURL: URL, redirectURL: URL?) -> AIError? {
        guard let redirectURL, sameOrigin(originalURL, redirectURL) else {
            return AIError(kind: .transport, message: "Rejected a cross-origin HTTP redirect.")
        }
        return nil
    }

    private static func sameOrigin(_ original: URL, _ redirect: URL) -> Bool {
        guard let originalScheme = original.scheme?.lowercased(),
              let redirectScheme = redirect.scheme?.lowercased(),
              originalScheme == redirectScheme,
              let originalHost = original.host?.lowercased(),
              let redirectHost = redirect.host?.lowercased(),
              !originalHost.isEmpty,
              originalHost == redirectHost
        else {
            return false
        }
        return effectivePort(original) == effectivePort(redirect)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port {
            return port
        }
        switch url.scheme?.lowercased() {
        case "https":
            return 443
        case "http":
            return 80
        default:
            return nil
        }
    }
}

private func mapURLError(_ error: URLError) -> any Error {
    switch error.code {
    case .cancelled:
        return CancellationError()
    case .timedOut:
        return AIError(kind: .timeout(.transport), message: "The HTTP request timed out.")
    default:
        return AIError(kind: .transport, message: "The HTTP request failed (\(error.code.rawValue)).")
    }
}

private struct HTTPResponseHead: Sendable {
    let statusCode: Int
    let headers: HTTPHeaders
}

private final class URLSessionStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let originalURL: URL
    private var headContinuation: CheckedContinuation<HTTPResponseHead, Error>?
    private var deliveredHead: HTTPResponseHead?
    private var headError: (any Error)?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var bodyFinished = false

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation, originalURL: URL) {
        self.continuation = continuation
        self.originalURL = originalURL
        super.init()
    }

    func attach(task: URLSessionDataTask, session: URLSession) {
        lock.lock()
        self.task = task
        self.session = session
        lock.unlock()
    }

    func waitForHead() async throws -> HTTPResponseHead {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let headError {
                lock.unlock()
                continuation.resume(throwing: headError)
                return
            }
            if let deliveredHead {
                lock.unlock()
                continuation.resume(returning: deliveredHead)
                return
            }
            headContinuation = continuation
            lock.unlock()
        }
    }

    func cancel() {
        lock.lock()
        if bodyFinished {
            lock.unlock()
            return
        }
        bodyFinished = true
        let pendingHead = headContinuation
        headContinuation = nil
        if pendingHead == nil && deliveredHead == nil && headError == nil {
            headError = CancellationError()
        }
        let currentTask = task
        let currentSession = session
        task = nil
        session = nil
        lock.unlock()
        currentTask?.cancel()
        currentSession?.invalidateAndCancel()
        pendingHead?.resume(throwing: CancellationError())
        continuation.finish(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let error = HTTPRedirectPolicy.rejectionError(originalURL: originalURL, redirectURL: request.url) {
            finishHead(throwing: error)
            finishBody(throwing: error, cancelTask: true)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let alreadyFailed = bodyFinished || headError != nil
        lock.unlock()
        if alreadyFailed {
            completionHandler(.cancel)
            return
        }
        let head: HTTPResponseHead
        if let http = response as? HTTPURLResponse {
            head = HTTPResponseHead(statusCode: http.statusCode, headers: makeHTTPHeaders(from: http))
        } else {
            let error = AIError(kind: .malformedProtocol, message: "HTTP transport received a non-HTTP response.")
            finishHead(throwing: error)
            finishBody(throwing: error, cancelTask: true)
            completionHandler(.cancel)
            return
        }
        lock.lock()
        if bodyFinished || headError != nil {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let pending = headContinuation
        headContinuation = nil
        if pending == nil {
            deliveredHead = head
        }
        let alreadyFinished = bodyFinished
        lock.unlock()
        pending?.resume(returning: head)
        completionHandler(alreadyFinished ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let finished = bodyFinished
        lock.unlock()
        if finished { return }
        switch continuation.yield(data) {
        case .enqueued:
            break
        case .dropped:
            let error = AIError(kind: .streamCapacity, message: "The HTTP byte stream buffer overflowed because the consumer was too slow.")
            finishHead(throwing: error)
            finishBody(throwing: error, cancelTask: true)
        case .terminated:
            cancel()
        @unknown default:
            cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let mapped: (any Error)?
        if let error {
            if let urlError = error as? URLError {
                mapped = mapURLError(urlError)
            } else if error is CancellationError {
                mapped = CancellationError()
            } else {
                mapped = AIError(kind: .transport, message: "The HTTP stream failed.")
            }
        } else {
            mapped = nil
        }
        finishHead(throwing: mapped ?? AIError(kind: .malformedProtocol, message: "The HTTP stream ended before receiving response headers."))
        finishBody(throwing: mapped, cancelTask: false)
        lock.lock()
        self.session = nil
        self.task = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
    }

    private func finishHead(throwing error: any Error) {
        lock.lock()
        let pending = headContinuation
        headContinuation = nil
        if pending == nil && deliveredHead == nil && headError == nil {
            headError = error
        }
        lock.unlock()
        pending?.resume(throwing: error)
    }

    private func finishBody(throwing error: (any Error)?, cancelTask: Bool) {
        lock.lock()
        if bodyFinished {
            lock.unlock()
            return
        }
        bodyFinished = true
        let currentTask = task
        let currentSession = session
        if cancelTask {
            task = nil
            session = nil
        }
        lock.unlock()
        if cancelTask {
            currentTask?.cancel()
            currentSession?.invalidateAndCancel()
        }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}

private final class URLSessionBufferedDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let originalURL: URL
    private let maxBytes: Int
    private var continuation: CheckedContinuation<HTTPResponse, any Error>?
    private var outcome: Result<HTTPResponse, any Error>?
    private var pendingError: (any Error)?
    private var statusCode: Int?
    private var headers: HTTPHeaders?
    private var body = Data()
    private var task: URLSessionTask?
    private var session: URLSession?
    private var finished = false

    init(originalURL: URL, maxBytes: Int) {
        self.originalURL = originalURL
        self.maxBytes = maxBytes
        super.init()
    }

    func attach(task: URLSessionTask, session: URLSession) {
        lock.lock()
        self.task = task
        self.session = session
        lock.unlock()
    }

    func waitForResponse() async throws -> HTTPResponse {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(with: outcome)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func cancel() {
        complete(.failure(CancellationError()), cancelTask: true)
    }

    private func complete(_ result: Result<HTTPResponse, any Error>, cancelTask: Bool) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        outcome = result
        let waiter = continuation
        continuation = nil
        let currentTask = task
        let currentSession = session
        task = nil
        session = nil
        lock.unlock()
        if cancelTask {
            currentTask?.cancel()
        }
        waiter?.resume(with: result)
        if cancelTask {
            currentSession?.invalidateAndCancel()
        } else {
            currentSession?.finishTasksAndInvalidate()
        }
    }

    private func recordFailure(_ error: any Error) {
        lock.lock()
        if pendingError == nil {
            pendingError = error
        }
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let error = HTTPRedirectPolicy.rejectionError(originalURL: originalURL, redirectURL: request.url) {
            recordFailure(error)
            completionHandler(nil)
            complete(.failure(error), cancelTask: true)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let failed = finished || pendingError != nil
        lock.unlock()
        if failed {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            let error = AIError(kind: .malformedProtocol, message: "HTTP transport received a non-HTTP response.")
            recordFailure(error)
            completionHandler(.cancel)
            complete(.failure(error), cancelTask: true)
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            let error = AIError(kind: .streamCapacity, message: "HTTP response body exceeded the maximum size of \(maxBytes) bytes.")
            recordFailure(error)
            completionHandler(.cancel)
            complete(.failure(error), cancelTask: true)
            return
        }
        lock.lock()
        if finished || pendingError != nil {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        statusCode = http.statusCode
        headers = makeHTTPHeaders(from: http)
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var overflow: AIError?
        lock.lock()
        if !finished, pendingError == nil {
            if data.count > maxBytes - body.count {
                overflow = AIError(kind: .streamCapacity, message: "HTTP response body exceeded the maximum size of \(maxBytes) bytes.")
                pendingError = overflow
            } else {
                body.append(data)
            }
        }
        lock.unlock()
        if let overflow {
            complete(.failure(overflow), cancelTask: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        let recordedError = pendingError
        let status = statusCode
        let responseHeaders = headers ?? HTTPHeaders()
        let responseBody = body
        lock.unlock()
        if let recordedError {
            complete(.failure(recordedError), cancelTask: false)
            return
        }
        if let error {
            let mapped: any Error
            if let urlError = error as? URLError {
                mapped = mapURLError(urlError)
            } else if error is CancellationError {
                mapped = CancellationError()
            } else {
                mapped = AIError(kind: .transport, message: "The HTTP request failed.")
            }
            complete(.failure(mapped), cancelTask: false)
            return
        }
        guard let status else {
            complete(.failure(AIError(kind: .malformedProtocol, message: "HTTP transport received no response.")), cancelTask: false)
            return
        }
        complete(.success(HTTPResponse(statusCode: status, headers: responseHeaders, body: responseBody)), cancelTask: false)
    }
}
