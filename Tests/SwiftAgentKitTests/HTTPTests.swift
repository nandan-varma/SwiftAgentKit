import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SwiftAgentKit

final class HangingURLProtocol: URLProtocol, @unchecked Sendable {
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
}