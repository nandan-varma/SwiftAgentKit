import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SwiftAgentKit

final class HangingURLProtocol: URLProtocol {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var started: Signal?
        private var stopped: Signal?
        private var sendHead = false

        func configure(sendHead: Bool) -> (started: Signal, stopped: Signal) {
            lock.lock()
            let started = Signal()
            let stopped = Signal()
            self.started = started
            self.stopped = stopped
            self.sendHead = sendHead
            lock.unlock()
            return (started, stopped)
        }

        var signals: (started: Signal?, stopped: Signal?, sendHead: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (started, stopped, sendHead)
        }
    }

    private static let state = State()

    static func install(sendHead: Bool = false) -> (started: Signal, stopped: Signal) {
        state.configure(sendHead: sendHead)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let signals = Self.state.signals
        signals.started?.trigger()
        if signals.sendHead, let url = request.url,
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"]) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
    }

    override func stopLoading() {
        Self.state.signals.stopped?.trigger()
    }
}

func hangingURLSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [HangingURLProtocol.self]
    return URLSession(configuration: configuration)
}


/// A URLProtocol that issues an HTTP redirect to another URL and records every request it sees.
final class RedirectURLProtocol: URLProtocol {
    struct Configuration: Sendable {
        let statusCode: Int
        let redirectURL: URL
        let finalBody: Data
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var configuration: Configuration?
        private var recorded: [URLRequest] = []

        func install(_ configuration: Configuration) {
            lock.lock()
            self.configuration = configuration
            recorded = []
            lock.unlock()
        }

        func record(_ request: URLRequest) -> Configuration? {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(request)
            return configuration
        }

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    private static let state = State()

    static func install(statusCode: Int, redirectURL: URL, finalBody: Data = Data("ok".utf8)) {
        state.install(Configuration(statusCode: statusCode, redirectURL: redirectURL, finalBody: finalBody))
    }

    static var recordedRequests: [URLRequest] {
        state.requests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let configuration = Self.state.record(request), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if url == configuration.redirectURL {
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Content-Length": "\(configuration.finalBody.count)"]
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: configuration.finalBody)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var redirected = request
        redirected.url = configuration.redirectURL
        guard let redirectResponse = HTTPURLResponse(
            url: url,
            statusCode: configuration.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": configuration.redirectURL.absoluteString]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: redirectResponse)
    }

    override func stopLoading() {}
}

/// A URLProtocol that sends an oversized chunk and keeps the response open until cancelled.
final class SlowOverflowURLProtocol: URLProtocol {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var started = Signal()
        private var stopped = Signal()
        private var chunk = Data()

        func install(chunk: Data) -> (started: Signal, stopped: Signal) {
            lock.lock()
            let newStarted = Signal()
            let newStopped = Signal()
            started = newStarted
            stopped = newStopped
            self.chunk = chunk
            lock.unlock()
            return (newStarted, newStopped)
        }

        var signals: (started: Signal, stopped: Signal, chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            return (started, stopped, chunk)
        }
    }

    private static let state = State()

    static func install(chunk: Data) -> (started: Signal, stopped: Signal) {
        state.install(chunk: chunk)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let signals = Self.state.signals
        signals.started.trigger()
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: signals.chunk)
    }

    override func stopLoading() {
        Self.state.signals.stopped.trigger()
    }
}

private final class RedirectCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var called = false
    private var request: URLRequest?

    func record(_ request: URLRequest?) {
        lock.lock()
        called = true
        self.request = request
        lock.unlock()
    }

    var snapshot: (called: Bool, request: URLRequest?) {
        lock.lock()
        defer { lock.unlock() }
        return (called, request)
    }
}

func redirectURLSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RedirectURLProtocol.self]
    return URLSession(configuration: configuration)
}

@Suite("HTTP transport", .serialized)
struct HTTPTests {
    @Test func headersAreCaseInsensitive() {
        var headers: HTTPHeaders = ["Content-Type": "application/json", "X-Test": "one"]
        #expect(headers["content-type"] == "application/json")
        #expect(headers["CONTENT-TYPE"] == "application/json")
        #expect(headers["x-test"] == "one")
        headers["x-test"] = "two"
        #expect(headers["X-Test"] == "two")
        #expect(headers.names == ["content-type", "x-test"])
        #expect(!headers.isEmpty)
        #expect(HTTPHeaders().isEmpty)
    }

    @Test func sendReturnsStatusHeadersAndBody() async throws {
        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(
                statusCode: 201,
                headers: ["Content-Type": "application/json", "X-Request-ID": "req_123"],
                chunks: [Data("hel".utf8), Data("lo".utf8)]
            )
        }
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let url = try #require(URL(string: "https://example.test/v1/things"))
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: ["Authorization": "Bearer test", "Content-Type": "application/json"],
            body: Data("{\"x\":1}".utf8)
        )
        let response = try await transport.send(request)
        #expect(response.statusCode == 201)
        #expect(response.headers["content-type"] == "application/json")
        #expect(response.headers["x-request-id"] == "req_123")
        #expect(response.body == Data("hello".utf8))
        let recorded = try #require(StubURLProtocol.recordedRequests.first)
        #expect(recorded.httpMethod == "POST")
        #expect(recorded.url == url)
        #expect(recorded.value(forHTTPHeaderField: "Authorization") == "Bearer test")
    }

    @Test func sendMapsTransportErrorsAndTimeouts() async throws {
        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(error: URLError(.timedOut))
        }
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let url = try #require(URL(string: "https://example.test/timeout"))
        let timeout = await expectThrown { try await transport.send(HTTPRequest(url: url)) }
        expectAIError(timeout, kind: .timeout(.transport))

        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(error: URLError(.cannotConnectToHost))
        }
        let failed = await expectThrown { try await transport.send(HTTPRequest(url: url)) }
        expectAIError(failed, kind: .transport)
    }

    @Test func streamDeliversHeadAndChunksThroughDelegateBridge() async throws {
        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("data: one\n\n".utf8), Data("data: two\n\n".utf8)]
            )
        }
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let url = try #require(URL(string: "https://example.test/stream"))
        let response = try await transport.stream(HTTPRequest(url: url))
        #expect(response.statusCode == 200)
        #expect(response.headers["content-type"] == "text/event-stream")
        let data = try await response.body.collect()
        #expect(String(decoding: data, as: UTF8.self) == "data: one\n\ndata: two\n\n")
    }

    @Test func streamParsesSSEThroughHelper() async throws {
        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("data: {\"a\":".utf8), Data("1}\n\ndata: [DONE]\n\n".utf8)]
            )
        }
        let transport = URLSessionHTTPTransport(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            return configuration
        }())
        let url = try #require(URL(string: "https://example.test/sse"))
        let response = try await transport.stream(HTTPRequest(url: url))
        var events: [SSEEvent] = []
        for try await event in response.body.sseEvents() {
            events.append(event)
        }
        #expect(events.map(\.data) == [#"{"a":1}"#, "[DONE]"])
    }

    @Test func streamMapsErrorsBeforeHeaders() async throws {
        StubURLProtocol.install { _ in
            StubURLProtocol.Stub(error: URLError(.cannotFindHost))
        }
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let url = try #require(URL(string: "https://example.test/missing"))
        let error = await expectThrown { try await transport.stream(HTTPRequest(url: url)) }
        expectAIError(error, kind: .transport)
    }

    @Test func streamCancellationBeforeHeadersStopsRequest() async throws {
        let signals = HangingURLProtocol.install(sendHead: false)
        let transport = URLSessionHTTPTransport(session: hangingURLSession())
        let url = try #require(URL(string: "https://example.test/hang"))
        let task = Task { try await transport.stream(HTTPRequest(url: url)) }
        await signals.started.wait()
        task.cancel()
        let error = await expectThrown { try await task.value }
        expectCancellation(error)
        await signals.stopped.wait()
    }

    @Test func streamConsumerCancellationStopsRequest() async throws {
        let signals = HangingURLProtocol.install(sendHead: true)
        let transport = URLSessionHTTPTransport(session: hangingURLSession())
        let url = try #require(URL(string: "https://example.test/hang-body"))
        let response = try await transport.stream(HTTPRequest(url: url))
        let consumer = Task {
            for try await _ in response.body {}
        }
        consumer.cancel()
        _ = try? await consumer.value
        await signals.stopped.wait()
    }

    @Test func invalidRequestCancellationThrowsCancellation() async throws {
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let url = try #require(URL(string: "https://example.test/cancel"))
        let task = Task { () -> (any Error)? in
            await expectThrown { try await transport.send(HTTPRequest(url: url)) }
        }
        task.cancel()
        let error = await task.value
        expectCancellation(error)
    }
    @Test func sendRejectsCrossOriginRedirectsWithoutForwardingCredentials() async throws {
#if canImport(FoundationNetworking)
        // swift-corelibs-foundation URLProtocol cannot synthesize redirects; the delegate test below
        // exercises the same production redirect guard on Linux.
#else
        for statusCode in [307, 308] {
            let target = try #require(URL(string: "https://other.example/collect"))
            RedirectURLProtocol.install(statusCode: statusCode, redirectURL: target, finalBody: Data("leaked".utf8))
            let transport = URLSessionHTTPTransport(session: redirectURLSession())
            let original = try #require(URL(string: "https://api.example/v1/chat"))
            let request = HTTPRequest(
                method: "POST",
                url: original,
                headers: ["Authorization": "Bearer sk-redirect-sentinel", "Content-Type": "application/json"],
                body: Data("{\"prompt\":\"secret prompt\"}".utf8)
            )
            let error = await expectThrown { try await transport.send(request) }
            expectAIError(error, kind: .transport)
            let recorded = RedirectURLProtocol.recordedRequests
            #expect(recorded.count == 1)
            #expect(recorded.allSatisfy { $0.url?.host == "api.example" })
            #expect(!recorded.contains { $0.url?.host == "other.example" })
            #expect(!recorded.contains { ($0.value(forHTTPHeaderField: "Authorization") ?? "").contains("sk-redirect-sentinel") && $0.url?.host == "other.example" })
        }
#endif
    }

    @Test func streamRejectsCrossOriginRedirectsWithoutForwardingCredentials() async throws {
#if canImport(FoundationNetworking)
        // Covered by the direct delegate test below on Linux.
#else
        for statusCode in [307, 308] {
            let target = try #require(URL(string: "https://other.example/collect"))
            RedirectURLProtocol.install(statusCode: statusCode, redirectURL: target, finalBody: Data("data: leaked\n\n".utf8))
            let transport = URLSessionHTTPTransport(session: redirectURLSession())
            let original = try #require(URL(string: "https://api.example/v1/stream"))
            let request = HTTPRequest(
                method: "POST",
                url: original,
                headers: ["Authorization": "Bearer sk-stream-sentinel", "Content-Type": "application/json"],
                body: Data("{\"prompt\":\"secret prompt\"}".utf8)
            )
            let error = await expectThrown { try await transport.stream(request) }
            expectAIError(error, kind: .transport)
            let recorded = RedirectURLProtocol.recordedRequests
            #expect(recorded.count == 1)
            #expect(recorded.allSatisfy { $0.url?.host == "api.example" })
            #expect(!recorded.contains { $0.url?.host == "other.example" })
        }
#endif
    }

    @Test func sendFollowsSameOriginRedirects() async throws {
#if canImport(FoundationNetworking)
        // Covered by the direct delegate test below on Linux.
#else
        let target = try #require(URL(string: "https://api.example/v2/final"))
        RedirectURLProtocol.install(statusCode: 308, redirectURL: target, finalBody: Data("{\"ok\":true}".utf8))
        let transport = URLSessionHTTPTransport(session: redirectURLSession())
        let original = try #require(URL(string: "https://api.example/v2/start"))
        let request = HTTPRequest(
            method: "POST",
            url: original,
            headers: ["Authorization": "Bearer same-origin-sentinel", "Content-Type": "application/json"],
            body: Data("{}".utf8)
        )
        let response = try await transport.send(request)
        #expect(response.statusCode == 200)
        #expect(response.body == Data("{\"ok\":true}".utf8))
        let recorded = RedirectURLProtocol.recordedRequests
        #expect(recorded.map { $0.url?.absoluteString } == [original.absoluteString, target.absoluteString])
#endif
    }

    @Test func redirectPolicyAndDelegatesRejectCrossOriginAndAllowSameOrigin() async throws {
        let original = try #require(URL(string: "https://api.example:8443/v1/chat"))
        let sameOrigin = try #require(URL(string: "https://api.example:8443/v2/chat"))
        let hostChange = try #require(URL(string: "https://other.example:8443/v2/chat"))
        let schemeChange = try #require(URL(string: "http://api.example:8443/v2/chat"))
        let portChange = try #require(URL(string: "https://api.example:9443/v2/chat"))
        let defaultPortSame = try #require(URL(string: "https://api.example/v2/chat"))

        #expect(HTTPRedirectPolicy.rejectionError(originalURL: original, redirectURL: sameOrigin) == nil)
        #expect(HTTPRedirectPolicy.rejectionError(originalURL: defaultPortSame, redirectURL: URL(string: "https://api.example:443/v2")) == nil)
        for target in [hostChange, schemeChange, portChange] {
            let error = try #require(HTTPRedirectPolicy.rejectionError(originalURL: original, redirectURL: target))
            #expect(error.kind == .transport)
        }

        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: original)
        for statusCode in [307, 308] {
            let response = try #require(HTTPURLResponse(
                url: original,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": hostChange.absoluteString]
            ))
            var redirected = URLRequest(url: hostChange)
            redirected.setValue("Bearer sk-delegate-sentinel", forHTTPHeaderField: "Authorization")

            let buffered = URLSessionBufferedDelegate(originalURL: original, maxBytes: 1024)
            let bufferedCompletion = RedirectCompletion()
            buffered.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirected) {
                bufferedCompletion.record($0)
            }
            #expect(bufferedCompletion.snapshot.called)
            #expect(bufferedCompletion.snapshot.request == nil)
            let bufferedError = await expectThrown { try await buffered.waitForResponse() }
            expectAIError(bufferedError, kind: .transport)

            let (bytes, byteContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
            _ = bytes
            let streamDelegate = URLSessionStreamDelegate(continuation: byteContinuation, originalURL: original)
            let streamCompletion = RedirectCompletion()
            streamDelegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirected) {
                streamCompletion.record($0)
            }
            byteContinuation.finish()
            #expect(streamCompletion.snapshot.called)
            #expect(streamCompletion.snapshot.request == nil)
            let streamError = await expectThrown { try await streamDelegate.waitForHead() }
            expectAIError(streamError, kind: .transport)

            // Same-origin redirects are allowed through to URLSession.
            let bufferedAllowed = URLSessionBufferedDelegate(originalURL: original, maxBytes: 1024)
            let allowedCompletion = RedirectCompletion()
            var sameRequest = URLRequest(url: sameOrigin)
            sameRequest.setValue("Bearer sk-delegate-sentinel", forHTTPHeaderField: "Authorization")
            let allowedResponse = try #require(HTTPURLResponse(
                url: original,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": sameOrigin.absoluteString]
            ))
            bufferedAllowed.urlSession(session, task: task, willPerformHTTPRedirection: allowedResponse, newRequest: sameRequest) {
                allowedCompletion.record($0)
            }
            #expect(allowedCompletion.snapshot.called)
            #expect(allowedCompletion.snapshot.request == sameRequest)

            let (allowedBytes, allowedContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
            _ = allowedBytes
            let allowedStream = URLSessionStreamDelegate(continuation: allowedContinuation, originalURL: original)
            let allowedStreamCompletion = RedirectCompletion()
            allowedStream.urlSession(session, task: task, willPerformHTTPRedirection: allowedResponse, newRequest: sameRequest) {
                allowedStreamCompletion.record($0)
            }
            allowedContinuation.finish()
            #expect(allowedStreamCompletion.snapshot.called)
            #expect(allowedStreamCompletion.snapshot.request == sameRequest)
        }
    }

    @Test func sendCapsBufferedResponseBytesAndCancelsWhileReading() async throws {
        let signals = SlowOverflowURLProtocol.install(chunk: Data(repeating: 0x61, count: 64))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowOverflowURLProtocol.self]
        let transport = URLSessionHTTPTransport(configuration: configuration, maxResponseBytes: 16)
        let url = try #require(URL(string: "https://example.test/huge"))
        let error = await expectThrown { try await transport.send(HTTPRequest(url: url)) }
        expectAIError(error, kind: .streamCapacity)
        await signals.stopped.wait()
    }

    @Test func sendRejectsNonPositiveResponseByteCap() async throws {
        let transport = URLSessionHTTPTransport(session: stubURLSession(), maxResponseBytes: 0)
        let url = try #require(URL(string: "https://example.test/things"))
        let error = await expectThrown { try await transport.send(HTTPRequest(url: url)) }
        expectAIError(error, kind: .configuration)
    }

}